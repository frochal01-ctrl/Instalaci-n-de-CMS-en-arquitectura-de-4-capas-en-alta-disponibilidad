#!/usr/bin/env bash
set -euo pipefail
export DEBIAN_FRONTEND=noninteractive

apt-get update -qq
apt-get install -y -qq nginx nfs-common

# 1. Crear punto de montaje y configurar /etc/fstab de forma idempotente
mkdir -p /var/www/wordpress
FSTAB_ENTRY="${NFS_IP}:/var/www/wordpress /var/www/wordpress nfs defaults,_netdev,nofail 0 0"

if ! grep -qF "${NFS_IP}:/var/www/wordpress" /etc/fstab; then
    echo "${FSTAB_ENTRY}" >> /etc/fstab
fi

mount -a

# 2. Configurar Nginx como frontal web conectado al PHP-FPM remoto
cat <<EOF > /etc/nginx/sites-available/wordpress
server {
    listen 80 default_server;
    server_name _;

    root /var/www/wordpress;
    index index.php index.html index.htm;

    # Cabecera identificativa del servidor web que responde
    add_header X-Served-By \$hostname always;

    # Recuperar la IP real del visitante enviada por el balanceador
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

