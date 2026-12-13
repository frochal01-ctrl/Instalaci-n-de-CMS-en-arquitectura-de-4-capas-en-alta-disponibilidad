#!/usr/bin/env bash
set -euo pipefail
export DEBIAN_FRONTEND=noninteractive

apt-get update -qq
apt-get install -y -qq nginx

cat <<EOF > /etc/nginx/conf.d/loadbalancer.conf
# Formato de log personalizado que muestra el servidor backend elegido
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

    # Permitir subida de imágenes/medios de tamaño razonable en WordPress
    client_max_body_size 64M;

    location / {
        proxy_pass http://backend_web;
        proxy_http_version 1.1;

        proxy_set_header Host \$http_host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto \$scheme;
        proxy_set_header X-Forwarded-Host \$http_host;

        # Reintentar en el otro servidor si el actual falla o da timeout
        proxy_next_upstream error timeout http_502 http_503 http_504;
    }
}
EOF

# Eliminar configuración por defecto para evitar conflictos en el puerto 80
rm -f /etc/nginx/sites-enabled/default

nginx -t
systemctl restart nginx
systemctl enable nginx

