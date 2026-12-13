#!/usr/bin/env bash
set -euo pipefail
export DEBIAN_FRONTEND=noninteractive

# 1. Instalación de MariaDB y Galera
apt-get update -qq
apt-get install -y -qq mariadb-server galera-4 rsync netcat-openbsd

# 2. Configuración del clúster Galera (sobrescritura idempotente)
cat <<EOF > /etc/mysql/mariadb.conf.d/60-galera.cnf
[mysqld]
binlog_format=ROW
default-storage-engine=innodb
innodb_autoinc_lock_mode=2
bind-address=${NODE_IP}

# Configuración del proveedor Galera
wsrep_on=ON
wsrep_provider=/usr/lib/galera/libgalera_smm.so
wsrep_cluster_name="${CLUSTER_NAME}"
wsrep_cluster_address="gcomm://${DB1_IP},${DB2_IP},${DB3_IP}"

# Identificación del nodo actual
wsrep_node_address="${NODE_IP}"
wsrep_node_name="${NODE_NAME}"
wsrep_sst_method=rsync
EOF

# 3. Arranque e inicialización controlada
if [ "${NODE_ID}" == "1" ]; then
    # Comprobar si Galera ya está inicializado y en estado Primary (idempotencia)
    CLUSTER_STATUS=$(mariadb -u root -Nse "SHOW STATUS LIKE 'wsrep_cluster_status';" 2>/dev/null | awk '{print $2}' || true)
    if [ "${CLUSTER_STATUS}" != "Primary" ]; then
        systemctl stop mariadb || true
        galera_new_cluster
    else
        systemctl restart mariadb
    fi

    # Esperar disponibilidad de MariaDB
    until mysqladmin ping --silent; do sleep 2; done

    # Configurar contraseña root, base de datos y usuarios (idempotente)
    mariadb -u root <<SQL
ALTER USER 'root'@'localhost' IDENTIFIED VIA mysql_native_password USING PASSWORD('${DB_ROOT_PASS}');
DELETE FROM mysql.user WHERE User='';
DELETE FROM mysql.user WHERE User='root' AND Host NOT IN ('localhost', '127.0.0.1', '::1');
DROP DATABASE IF EXISTS test;
DELETE FROM mysql.db WHERE Db='test' OR Db='test\\_%';

CREATE DATABASE IF NOT EXISTS \`${DB_NAME}\` CHARACTER SET utf8mb4 COLLATE utf8mb4_unicode_ci;

-- Usuario de WordPress: SOLO permitido desde la IP de HAProxy
CREATE USER IF NOT EXISTS '${DB_USER}'@'${HAPROXY_IP}' IDENTIFIED BY '${DB_PASS}';
ALTER USER '${DB_USER}'@'${HAPROXY_IP}' IDENTIFIED BY '${DB_PASS}';
GRANT ALL PRIVILEGES ON \`${DB_NAME}\`.* TO '${DB_USER}'@'${HAPROXY_IP}';

-- Usuario de comprobación de estado para HAProxy (sin contraseña)
CREATE USER IF NOT EXISTS 'haproxy'@'${HAPROXY_IP}';
GRANT PROCESS ON *.* TO 'haproxy'@'${HAPROXY_IP}';

FLUSH PRIVILEGES;
SQL
else
    # Nodos 2 y 3: esperar a que el nodo 1 escuche en el puerto 4567 (Galera)
    until nc -z "${DB1_IP}" 4567; do
        echo "Esperando a que ${DB1_IP}:4567 esté listo..."
        sleep 3
    done
    systemctl restart mariadb
fi

systemctl enable mariadb

