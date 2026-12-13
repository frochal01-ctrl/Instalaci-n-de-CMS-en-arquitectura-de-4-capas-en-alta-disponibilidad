# Despliegue de WordPress en Alta Disponibilidad (4 Capas)

Este documento describe la infraestructura automatizada con Vagrant y VirtualBox sobre Debian 12 (`debian/bookworm64`) para ejecutar WordPress sobre una pila LEMP repartida en cuatro capas. El despliegue se realiza mediante scripts de Bash idempotentes y variables definidas en `.env` (con plantilla `.env.example` sin claves reales).

## Índice

1. [Introducción y arquitectura](#1-introducción-y-arquitectura)
2. [Esquema y direccionamiento IP](#2-esquema-y-direccionamiento-ip)
3. [Instalaciones y configuraciones paso a paso](#3-instalaciones-y-configuraciones-paso-a-paso)
4. [Arranque del clúster Galera tras apagado total](#4-arranque-del-clúster-galera-tras-apagado-total)
5. [Problemas encontrados y soluciones](#5-problemas-encontrados-y-soluciones)
6. [Bibliografía y uso de IA](#6-bibliografía-y-uso-de-ia)
7. [Screencast de verificación](#7-screencast-de-verificación)

## 1. Introducción y arquitectura

El objetivo es publicar el blog **Blog de Francisco Rocha** (tema `astra` y entrada propia) sin pasos manuales tras ejecutar `vagrant up`. Las capas internas se conectan a la red privada aislada `red_interna_ha` (`192.168.56.0/24`), inaccesible desde el anfitrión; únicamente el balanceador publica el puerto HTTP `80` en `localhost:8080`.

- **Capa 1 — Balanceo HTTP:** `balanceadorFrancisco` (`512 MB`) recibe el tráfico con Nginx, reparte peticiones entre los frontales web, descarta el nodo caído y anota el destino en el registro de accesos.
- **Capa 2 — Frontales web:** `serverweb1Francisco` y `serverweb2Francisco` (`512 MB` cada uno) montan WordPress por NFS al iniciar, devuelven una cabecera con su nombre de equipo y conservan la IP real del visitante.
- **Capa 2 — Almacenamiento y PHP:** `serverNFSFrancisco` (`512 MB`) guarda WordPress, lo exporta por NFS solo a los dos frontales con `root_squash` y ejecuta PHP-FPM en un socket TCP limitado a esas dos IP.
- **Capa 3 — Balanceo SQL:** `proxyBBDDFrancisco` (`512 MB`) distribuye conexiones TCP con HAProxy en el puerto `3306` y vigila el estado de cada nodo de datos.
- **Capa 4 — Datos:** `serverdatosFrancisco`, `serverdatos2Francisco` y `serverdatos3Francisco` (`1024 MB` cada uno) forman un clúster MariaDB Galera sincronizado que escucha solo en la red interna y admite al usuario de WordPress únicamente desde HAProxy.

## 2. Esquema y direccionamiento IP

```text
Anfitrión (http://localhost:8080)
          │
          ▼  [Puerto mapeado 8080 -> 80]
┌─────────────────────────┐
│  balanceadorFrancisco   │  192.168.56.10  (Capa 1 - Nginx)
└────────────┬────────────┘
             │  red_interna_ha (192.168.56.0/24)
     ┌───────┴───────┐
     ▼               ▼
serverweb1Francisco  serverweb2Francisco   (Capa 2 - Nginx)
  192.168.56.11        192.168.56.12
     └───────┬───────┘
             │  NFS + PHP-FPM (TCP 9000)
             ▼
┌─────────────────────────┐
│   serverNFSFrancisco    │  192.168.56.13  (Capa 2 - NFS + PHP-FPM)
└────────────┬────────────┘
             │  TCP 3306
             ▼
┌─────────────────────────┐
│   proxyBBDDFrancisco    │  192.168.56.20  (Capa 3 - HAProxy)
└────────────┬────────────┘
             │  TCP 3306
  ┌──────────┼──────────┐
  ▼          ▼          ▼
.31        .32        .33   serverdatos{,2,3}Francisco (Capa 4 - Galera)
```

El `Vagrantfile` levanta las máquinas en orden de dependencia: primero los tres nodos Galera (`192.168.56.31` a `192.168.56.33`), después HAProxy (`192.168.56.20`), luego `serverNFSFrancisco` (`192.168.56.13`), a continuación ambos frontales (`192.168.56.11` y `192.168.56.12`) y al final `balanceadorFrancisco` (`192.168.56.10`).

## 3. Instalaciones y configuraciones paso a paso

Para desplegar la infraestructura en local, se clona el repositorio, se crea el fichero `.env` a partir de `.env.example` con las contraseñas deseadas y se ejecuta `vagrant up`. El `Vagrantfile` lee las variables de entorno y las inyecta en cada máquina durante el aprovisionamiento.

### 3.1. Clúster MariaDB Galera (`scripts/provision_db.sh`)

En los tres nodos de datos (`serverdatosFrancisco`, `serverdatos2Francisco` y `serverdatos3Francisco`) se instalan los paquetes `mariadb-server`, `galera-4`, `rsync` y `netcat-openbsd`.

- **Configuración de red y clúster (`/etc/mysql/mariadb.conf.d/60-galera.cnf`):** Se establece `bind-address=${NODE_IP}` para que MariaDB escuche únicamente en la red interna `192.168.56.0/24`, se define `wsrep_cluster_address="gcomm://192.168.56.31,192.168.56.32,192.168.56.33"` y se usa `rsync` como método de transferencia de estado (`wsrep_sst_method`).
- **Inicialización y seguridad:** El nodo 1 comprueba si el clúster ya está en estado `Primary`; si no lo está, detiene MariaDB e inicia el clúster con `galera_new_cluster`. Después crea la base de datos `wordpress_db`, restringe el usuario `wp_user` exclusivamente a la IP de HAProxy (`'wp_user'@'192.168.56.20'`) y crea el usuario sin contraseña `haproxy` con permiso `PROCESS` para los chequeos de salud. Los nodos 2 y 3 esperan mediante `nc -z` a que el puerto `4567` del nodo 1 esté abierto antes de arrancar.

```bash
#!/usr/bin/env bash
set -euo pipefail
export DEBIAN_FRONTEND=noninteractive

# Instala MariaDB, el proveedor Galera 4 y utilidades de sincronización y red
apt-get update -qq
apt-get install -y -qq mariadb-server galera-4 rsync netcat-openbsd

# Sobrescribe la configuración de Galera de forma idempotente
cat <<EOF > /etc/mysql/mariadb.conf.d/60-galera.cnf
[mysqld]
binlog_format=ROW
default-storage-engine=innodb
innodb_autoinc_lock_mode=2
bind-address=${NODE_IP}

wsrep_on=ON
wsrep_provider=/usr/lib/galera/libgalera_smm.so
wsrep_cluster_name="${CLUSTER_NAME}"
wsrep_cluster_address="gcomm://${DB1_IP},${DB2_IP},${DB3_IP}"

wsrep_node_address="${NODE_IP}"
wsrep_node_name="${NODE_NAME}"
wsrep_sst_method=rsync
EOF

if [ "${NODE_ID}" == "1" ]; then
    # Solo inicializa el clúster si aún no se encuentra activo en estado Primary
    CLUSTER_STATUS=$(mariadb -u root -Nse "SHOW STATUS LIKE 'wsrep_cluster_status';" 2>/dev/null | awk '{print $2}' || true)
    if [ "${CLUSTER_STATUS}" != "Primary" ]; then
        systemctl stop mariadb || true
        galera_new_cluster
    else
        systemctl restart mariadb
    fi

    until mysqladmin ping --silent; do sleep 2; done

    # Asegura la instalación y restringe el acceso de WordPress únicamente desde HAProxy
    mariadb -u root <<SQL
ALTER USER 'root'@'localhost' IDENTIFIED VIA mysql_native_password USING PASSWORD('${DB_ROOT_PASS}');
DELETE FROM mysql.user WHERE User='';
DELETE FROM mysql.user WHERE User='root' AND Host NOT IN ('localhost', '127.0.0.1', '::1');
DROP DATABASE IF EXISTS test;
DELETE FROM mysql.db WHERE Db='test' OR Db='test\\_%';

CREATE DATABASE IF NOT EXISTS \`${DB_NAME}\` CHARACTER SET utf8mb4 COLLATE utf8mb4_unicode_ci;

CREATE USER IF NOT EXISTS '${DB_USER}'@'${HAPROXY_IP}' IDENTIFIED BY '${DB_PASS}';
ALTER USER '${DB_USER}'@'${HAPROXY_IP}' IDENTIFIED BY '${DB_PASS}';
GRANT ALL PRIVILEGES ON \`${DB_NAME}\`.* TO '${DB_USER}'@'${HAPROXY_IP}';

CREATE USER IF NOT EXISTS 'haproxy'@'${HAPROXY_IP}';
GRANT PROCESS ON *.* TO 'haproxy'@'${HAPROXY_IP}';

FLUSH PRIVILEGES;
SQL
else
    # Espera a que el puerto de comunicación Galera (4567) del nodo 1 responda
    until nc -z "${DB1_IP}" 4567; do
        sleep 3
    done
    systemctl restart mariadb
fi

systemctl enable mariadb
```

### 3.2. Balanceador de base de datos HAProxy (`scripts/provision_haproxy.sh`)

En `proxyBBDDFrancisco` se instala `haproxy` en modo TCP (`mode tcp`) escuchando en `192.168.56.20:3306`. Reparte las consultas entre los tres nodos mediante `balance roundrobin` y comprueba cada 2 segundos el estado real de MariaDB con `option mysql-check user haproxy`, retirando automáticamente del reparto cualquier nodo que deje de responder.

```bash
#!/usr/bin/env bash
set -euo pipefail
export DEBIAN_FRONTEND=noninteractive

apt-get update -qq
apt-get install -y -qq haproxy

# Configura HAProxy en modo TCP para repartir tráfico SQL y vigilar la salud de Galera
cat <<EOF > /etc/haproxy/haproxy.cfg
global
    log /dev/log local0
    log /dev/log local1 notice
    chroot /var/lib/haproxy
    stats socket /run/haproxy/admin.sock mode 660 level admin expose-fd listeners
    stats timeout 30s
    user haproxy
    group haproxy
    daemon

defaults
    log     global
    mode    tcp
    option  tcplog
    option  dontlognull
    timeout connect 5s
    timeout client  60s
    timeout server  60s

listen galera_cluster
    bind ${HAPROXY_IP}:3306
    mode tcp
    option tcpka
    option mysql-check user haproxy
    balance roundrobin
    server serverdatosFrancisco  ${DB1_IP}:3306 check inter 2000 rise 2 fall 3
    server serverdatos2Francisco ${DB2_IP}:3306 check inter 2000 rise 2 fall 3
    server serverdatos3Francisco ${DB3_IP}:3306 check inter 2000 rise 2 fall 3
EOF

haproxy -c -f /etc/haproxy/haproxy.cfg
systemctl restart haproxy
systemctl enable haproxy
```
### 3.3. Servidor NFS y motor PHP-FPM (`scripts/provision_nfs_php.sh`)

En `serverNFSFrancisco` se centraliza el almacenamiento de WordPress y el intérprete PHP:

- **PHP-FPM por socket TCP:** En `/etc/php/8.2/fpm/pool.d/www.conf` se configura `listen = 192.168.56.13:9000` y se limita el origen de las peticiones con `listen.allowed_clients = 192.168.56.11,192.168.56.12`. También se fija `cgi.fix_pathinfo=0` en `php.ini`.
- **Exportación NFS (`/etc/exports`):** Se comparte `/var/www/wordpress` únicamente con `192.168.56.11` y `192.168.56.12` aplicando `root_squash`. Como los procesos web y PHP corren con el usuario `www-data` (UID `33` idéntico en Debian), la escritura en `wp-content/uploads` funciona sin elevar privilegios de `root`.
- **Despliegue de WordPress con WP-CLI:** Se descarga WordPress, se genera `wp-config.php` apuntando a `192.168.56.20:3306` con soporte para cabeceras `X-Forwarded-Proto` y `X-Forwarded-Host`, se instala el sitio (`http://localhost:8080`), se activa el tema `astra` y se crea una entrada inicial.

```bash
#!/usr/bin/env bash
set -euo pipefail
export DEBIAN_FRONTEND=noninteractive

apt-get update -qq
apt-get install -y -qq nfs-kernel-server php-fpm php-mysql php-curl php-gd php-mbstring php-xml php-xmlrpc php-soap php-intl php-zip curl unzip mariadb-client

PHP_VER=$(php -r 'echo PHP_MAJOR_VERSION.".".PHP_MINOR_VERSION;')

# Configura PHP-FPM en socket TCP restringido a los dos servidores web
POOL_CONF="/etc/php/${PHP_VER}/fpm/pool.d/www.conf"
sed -i "s|^listen = .*|listen = ${NFS_IP}:9000|" "${POOL_CONF}"
if grep -q "^;*listen.allowed_clients" "${POOL_CONF}"; then
    sed -i "s|^;*listen.allowed_clients = .*|listen.allowed_clients = ${WEB1_IP},${WEB2_IP}|" "${POOL_CONF}"
else
    echo "listen.allowed_clients = ${WEB1_IP},${WEB2_IP}" >> "${POOL_CONF}"
fi

sed -i "s|^;*cgi.fix_pathinfo=.*|cgi.fix_pathinfo=0|" "/etc/php/${PHP_VER}/fpm/php.ini"
sed -i "s|^upload_max_filesize = .*|upload_max_filesize = 64M|" "/etc/php/${PHP_VER}/fpm/php.ini"
sed -i "s|^post_max_size = .*|post_max_size = 64M|" "/etc/php/${PHP_VER}/fpm/php.ini"


sed -i "s|^;*cgi.fix_pathinfo=.*|cgi.fix_pathinfo=0|" "/etc/php/${PHP_VER}/fpm/php.ini"
systemctl restart "php${PHP_VER}-fpm"
systemctl enable "php${PHP_VER}-fpm"

# Exporta la carpeta de WordPress por NFS solo a los frontales web con root_squash
mkdir -p /var/www/wordpress
cat <<EOF > /etc/exports
/var/www/wordpress ${WEB1_IP}(rw,sync,root_squash,no_subtree_check) ${WEB2_IP}(rw,sync,root_squash,no_subtree_check)
EOF

exportfs -ra
systemctl restart nfs-kernel-server
systemctl enable nfs-kernel-server

# Instala WP-CLI si no está presente
if [ ! -f /usr/local/bin/wp ]; then
    DOMINIO="github.com"
    RUTA="wp-cli/wp-cli/releases/download/v3.0.1/wp-cli-3.0.1.phar"
    curl -fsSL "https://${DOMINIO}/${RUTA}" -o wp-cli.phar
    chmod +x wp-cli.phar
    mv wp-cli.phar /usr/local/bin/wp
fi

# Descarga y configura WordPress conectado a HAProxy y adaptado a proxy inverso
if [ ! -f /var/www/wordpress/wp-config.php ]; then
    wp core download --path=/var/www/wordpress --allow-root

    wp config create \
        --path=/var/www/wordpress \
        --dbname="${DB_NAME}" \
        --dbuser="${DB_USER}" \
        --dbpass="${DB_PASS}" \
        --dbhost="${HAPROXY_IP}:3306" \
        --dbcharset="utf8mb4" \
        --allow-root

    wp config set FORCE_SSL_ADMIN false --raw --type=constant --path=/var/www/wordpress --allow-root
    cat <<'PHP' >> /var/www/wordpress/wp-config.php

if (isset($_SERVER['HTTP_X_FORWARDED_PROTO']) && $_SERVER['HTTP_X_FORWARDED_PROTO'] === 'https') {
    $_SERVER['HTTPS'] = 'on';
}
if (isset($_SERVER['HTTP_X_FORWARDED_HOST'])) {
    $_SERVER['HTTP_HOST'] = $_SERVER['HTTP_X_FORWARDED_HOST'];
}
define('FS_METHOD', 'direct');
PHP
fi

# Instala WordPress, activa el tema Astra y publica una entrada personalizada
if ! wp core is-installed --path=/var/www/wordpress --allow-root 2>/dev/null; then
    wp core install \
        --path=/var/www/wordpress \
        --url="http://localhost:${HOST_PORT}" \
        --title="${WP_TITLE}" \
        --admin_user="${WP_ADMIN_USER}" \
        --admin_password="${WP_ADMIN_PASS}" \
        --admin_email="${WP_ADMIN_EMAIL}" \
        --skip-email \
        --allow-root

    wp theme install "${WP_THEME}" --activate --path=/var/www/wordpress --allow-root

    wp post create \
        --path=/var/www/wordpress \
        --post_type=post \
        --post_title="Despliegue en Alta Disponibilidad - Francisco Rocha" \
        --post_content="Esta entrada verifica el correcto funcionamiento de la arquitectura LEMP en 4 capas con Nginx, NFS, PHP-FPM remoto, HAProxy y clúster MariaDB Galera." \
        --post_status=publish \
        --allow-root
fi

chown -R www-data:www-data /var/www/wordpress
find /var/www/wordpress -type d -exec chmod 755 {} \;
find /var/www/wordpress -type f -exec chmod 644 {} \;

```

### 3.4. Servidores web Nginx (`scripts/provision_web.sh`)

En `serverweb1Francisco` y `serverweb2Francisco` se instala `nginx` y `nfs-common`. Se añade una entrada persistente en `/etc/fstab` con `_netdev` y `nofail` para montar `/var/www/wordpress` al arrancar. En Nginx se incluye `add_header X-Served-By $hostname always;` para identificar qué frontal atiende cada petición, se reenvían los `.php` a `fastcgi_pass 192.168.56.13:9000;` y se configura `real_ip_header X-Forwarded-For;` junto con `set_real_ip_from 192.168.56.10;` para registrar en los logs la IP real del visitante.

```bash
#!/usr/bin/env bash
set -euo pipefail
export DEBIAN_FRONTEND=noninteractive

apt-get update -qq
apt-get install -y -qq nginx nfs-common

# Añade el montaje NFS en /etc/fstab sin duplicar líneas si se reejecuta
mkdir -p /var/www/wordpress
FSTAB_ENTRY="${NFS_IP}:/var/www/wordpress /var/www/wordpress nfs defaults,_netdev,nofail 0 0"

if ! grep -qF "${NFS_IP}:/var/www/wordpress" /etc/fstab; then
    echo "${FSTAB_ENTRY}" >> /etc/fstab
fi

mount -a

# Configura Nginx para servir estáticos desde NFS y delegar PHP por TCP
cat <<EOF > /etc/nginx/sites-available/wordpress
server {
    listen 80 default_server;
    server_name _;
    client_max_body_size 64M;

    root /var/www/wordpress;
    index index.php index.html index.htm;

    add_header X-Served-By \$hostname always;

    set_real_ip_from ${LB_IP};
    real_ip_header X-Forwarded-For;
    real_ip_recursive on;

    access_log /var/log/nginx/access.log;
    error_log /var/log/nginx/error.log;

    location / {
        try_files \$uri \$uri/ /index.php?\$args;
    }

    location ~ \.php\$ {
        include snippets/fastcgi-php.conf;
        fastcgi_pass ${NFS_IP}:9000;
        fastcgi_param SCRIPT_FILENAME \$document_root\$fastcgi_script_name;
    }

    location ~ /\.ht {
        deny all;
    }
}
EOF

ln -sf /etc/nginx/sites-available/wordpress /etc/nginx/sites-enabled/default
nginx -t
systemctl restart nginx
systemctl enable nginx

```

### 3.5. Balanceador de carga Nginx (`scripts/provision_lb.sh`)

En `balanceadorFrancisco` se configura Nginx como proxy inverso frente a `192.168.56.11` y `192.168.56.12` con `max_fails=2 fail_timeout=5s` y `proxy_next_upstream` para conmutar inmediatamente si un frontal cae. Se define el formato de registro `lb_log` que añade `-> upstream: $upstream_addr` al final de cada línea de `/var/log/nginx/access.log` y se reenvían las cabeceras `Host` (`$http_host`) y `X-Forwarded-For`.

```bash
#!/usr/bin/env bash
set -euo pipefail
export DEBIAN_FRONTEND=noninteractive

apt-get update -qq
apt-get install -y -qq nginx

cat <<EOF > /etc/nginx/conf.d/loadbalancer.conf
log_format lb_log '\$remote_addr - \$remote_user [\$time_local] "\$request" '
                  '\$status \$body_bytes_sent "\$http_referer" '
                  '"\$http_user_agent" -> upstream: \$upstream_addr';

upstream backend_web {
    server ${WEB1_IP}:80 max_fails=2 fail_timeout=5s;
    server ${WEB2_IP}:80 max_fails=2 fail_timeout=5s;
}

server {
    listen 80 default_server;
    server_name _;

    access_log /var/log/nginx/access.log lb_log;
    error_log /var/log/nginx/error.log;

    client_max_body_size 64M;

    location / {
        proxy_pass http://backend_web;
        proxy_http_version 1.1;

        proxy_set_header Host \$http_host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto \$scheme;
        proxy_set_header X-Forwarded-Host \$http_host;

        proxy_next_upstream error timeout http_502 http_503 http_504;
    }
}
EOF

rm -f /etc/nginx/sites-enabled/default

nginx -t
systemctl restart nginx
systemctl enable nginx

```

### 3.6. Verificación visual del despliegue

- **Estado del clúster Galera y HAProxy:**
  ![Estado del clúster Galera](image/galera_estado.png)
- **Montaje NFS y socket TCP de PHP-FPM:**
  ![NFS y PHP-FPM](image/nfs_phpfpm.png)
- **Reparto de peticiones en el balanceador:**
  ![Balanceo entre frontales web](image/balanceo_web.png)
- **WordPress en ejecución:**
  ![WordPress funcionando](image/wordpress_funcionando.png)

## 4. Arranque del clúster Galera tras apagado total

Cuando se detienen las ocho máquinas virtuales a la vez (`vagrant halt`), los nodos de MariaDB Galera pierden el quórum entre sí. Al encenderlos de nuevo, ninguno arranca de forma automática porque desconocen qué nodo conserva el estado más reciente de los datos. Para recuperar el clúster sin pérdida de información se siguen estos pasos:

1. **Encender las máquinas virtuales:** Se ejecuta `vagrant up` para arrancar los nodos sin volver a lanzar el aprovisionamiento.
2. **Localizar el nodo más actualizado:** En cada nodo de datos se consulta el fichero `/var/lib/mysql/grastate.dat` para revisar los campos `seqno` (número de secuencia de la última transacción) y `safe_to_bootstrap`:

   ```bash
   vagrant ssh serverdatosFrancisco -c "sudo cat /var/lib/mysql/grastate.dat"
   vagrant ssh serverdatos2Francisco -c "sudo cat /var/lib/mysql/grastate.dat"
   vagrant ssh serverdatos3Francisco -c "sudo cat /var/lib/mysql/grastate.dat"
   ```

3. **Inicializar el clúster desde el nodo primario:** En el nodo que tenga `safe_to_bootstrap: 1` (o, en su defecto, el `seqno` más alto tras poner `safe_to_bootstrap: 1` en su `grastate.dat`), se ejecuta `galera_new_cluster`:

   ```bash
   vagrant ssh serverdatosFrancisco -c "sudo galera_new_cluster"
   ```

4. **Unir el resto de nodos:** Una vez activo el primer nodo, se inicia el servicio MariaDB de forma normal en los otros dos nodos para que sincronicen sus datos:

   ```bash
   vagrant ssh serverdatos2Francisco -c "sudo systemctl start mariadb"
   vagrant ssh serverdatos3Francisco -c "sudo systemctl start mariadb"
   ```

5. **Comprobar el estado:** Se verifica que `wsrep_cluster_size` vale `3` y que los tres nodos figuran como `Primary` y `Synced`.

## 5. Problemas encontrados y soluciones

Durante la construcción y puesta en marcha de la infraestructura surgieron los siguientes inconvenientes técnicos:

- **Fallo al reiniciar MariaDB tras instalar el paquete en el nodo 1:** En Debian 12, `apt-get install mariadb-server` arranca el demonio automáticamente antes de escribir `/etc/mysql/mariadb.conf.d/60-galera.cnf`. Al comprobar únicamente si el proceso respondía, el script ejecutaba `systemctl restart mariadb` en lugar de `galera_new_cluster`, provocando el fallo del servicio. **Solución:** Se modificó `scripts/provision_db.sh` para consultar la variable `wsrep_cluster_status`; si su valor es distinto de `Primary`, detiene el servicio e inicializa el clúster con `galera_new_cluster`.
- **Error de paquete de idioma en WP-CLI (`locale es_ES not found`):** Al descargar WordPress 7.2 mediante `wp core download --locale=es_ES`, WP-CLI devolvió un error porque la traducción aún no estaba publicada para esa compilación exacta. **Solución:** Se eliminó el parámetro `--locale=es_ES` de la descarga inicial en `scripts/provision_nfs_php.sh` para instalar el núcleo base sin interrupciones.
- **Permisos de escritura sobre NFS con `root_squash`:** Al exportar `/var/www/wordpress` con `root_squash`, el usuario `root` de los frontales web pierde privilegios de escritura sobre el montaje para evitar escaladas de privilegios. **Solución:** Se asignó la propiedad del directorio al usuario `www-data` (UID `33` idéntico en los tres nodos Debian) y se definió `FS_METHOD` como `direct` en `wp-config.php`, permitiendo subir imágenes desde WordPress sin usar `root`.
- **Redirección de WordPress al puerto 80 por defecto:** Al acceder desde el equipo anfitrión mediante el puerto mapeado `8080`, WordPress intentaba redirigir al puerto estándar `80`. **Solución:** Se configuró `proxy_set_header Host $http_host;` en el balanceador Nginx y se estableció `--url="http://localhost:8080"` en la instalación con WP-CLI.

## 6. Bibliografía y uso de IA

### Documentación y apuntes de referencia

- **Apuntes de clase (IAW):** *LEMP Stack* y *Personalización de WordPress*, José Juan Sánchez Hernández (IES Celia Viñas).
- **Apuntes de clase (IAW):** *Práctica 1.11 — Implantación de WordPress utilizando una arquitectura de tres niveles*, Curso 2024/2025.
- **Documentación técnica de clase:** *Balanceador Galera HAProxy*, guía de configuración de HAProxy en modo TCP con `mysql-check`.
- **Pledin (José Domingo Muñoz):** [Construyendo un cluster de bases de datos con Galera MariaDB](https://www.josedomingo.org/pledin/2022/02/galera-mariadb/).
- **DigitalOcean Community:** [How to Set Up an NFS Mount on Ubuntu](https://www.digitalocean.com/community/tutorials/how-to-set-up-an-nfs-mount-on-ubuntu-20-04).
- **WP-CLI:** [Repositorio oficial y lanzamientos de WP-CLI](https://github.com/wp-cli/wp-cli/releases).

### Declaración de uso de herramientas de Inteligencia Artificial

- **Herramienta utilizada:** Gemini (Google).
- **Fecha de uso:** 13 de diciembre de 2026.
- **Finalidad:** Asistencia en la estructuración del `Vagrantfile` con orden de arranque secuencial, revisión de idempotencia de los scripts de aprovisionamiento en Bash, depuración de los errores de inicialización de Galera y WP-CLI, y ayuda para hacer el esquema.

## 7. Screencast de verificación



- **Vídeo demostrativo de la infraestructura y pruebas de alta disponibilidad:** 
