#!/usr/bin/env bash
set -euo pipefail
export DEBIAN_FRONTEND=noninteractive

apt-get update -qq
apt-get install -y -qq nfs-kernel-server php-fpm php-mysql php-curl php-gd php-mbstring php-xml php-xmlrpc php-soap php-intl php-zip curl unzip mariadb-client

# Detectar versión de PHP instalada en Debian Bookworm (8.2)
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

systemctl restart "php${PHP_VER}-fpm"
systemctl enable "php${PHP_VER}-fpm"

# 2. Preparar directorio de WordPress y exportación NFS con root_squash
mkdir -p /var/www/wordpress

cat <<EOF > /etc/exports
/var/www/wordpress ${WEB1_IP}(rw,sync,root_squash,no_subtree_check) ${WEB2_IP}(rw,sync,root_squash,no_subtree_check)
EOF

exportfs -ra
systemctl restart nfs-kernel-server
systemctl enable nfs-kernel-server

# 3. Instalar WP-CLI si no existe (idempotente)
if [ ! -f /usr/local/bin/wp ]; then
    DOMINIO="github.com"
    RUTA="wp-cli/wp-cli/releases/download/v3.0.1/wp-cli-3.0.1.phar"
    curl -fsSL "https://${DOMINIO}/${RUTA}" -o wp-cli.phar
    chmod +x wp-cli.phar
    mv wp-cli.phar /usr/local/bin/wp
fi

# 4. Descargar y configurar WordPress si no está instalado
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

    # Ajustes para trabajar detrás de un balanceador de carga / proxy inverso
    wp config set FORCE_SSL_ADMIN false --raw --type=constant --path=/var/www/wordpress --allow-root
    cat <<'PHP' >> /var/www/wordpress/wp-config.php

/* Soporte para Balanceador de Carga / Proxy Inverso */
if (isset($_SERVER['HTTP_X_FORWARDED_PROTO']) && $_SERVER['HTTP_X_FORWARDED_PROTO'] === 'https') {
    $_SERVER['HTTPS'] = 'on';
}
if (isset($_SERVER['HTTP_X_FORWARDED_HOST'])) {
    $_SERVER['HTTP_HOST'] = $_SERVER['HTTP_X_FORWARDED_HOST'];
}
define('FS_METHOD', 'direct');
PHP
fi

# 5. Ejecutar instalación de WordPress, tema y entrada personalizada (si aún no está instalado)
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

    # Instalar y activar un tema distinto al de defecto
    wp theme install "${WP_THEME}" --activate --path=/var/www/wordpress --allow-root

    # Crear entrada personalizada
    wp post create \
        --path=/var/www/wordpress \
        --post_type=post \
        --post_title="Despliegue en Alta Disponibilidad - Francisco Rocha" \
        --post_content="Esta entrada verifica el correcto funcionamiento de la arquitectura LEMP en 4 capas con Nginx, NFS, PHP-FPM remoto, HAProxy y clúster MariaDB Galera." \
        --post_status=publish \
        --allow-root
fi

# 6. Permisos para www-data (UID 33 estándar en Debian, compatible con root_squash)
chown -R www-data:www-data /var/www/wordpress
find /var/www/wordpress -type d -exec chmod 755 {} \;
find /var/www/wordpress -type f -exec chmod 644 {} \;

