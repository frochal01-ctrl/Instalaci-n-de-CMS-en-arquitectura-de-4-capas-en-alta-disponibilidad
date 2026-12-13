#!/usr/bin/env bash
set -euo pipefail
export DEBIAN_FRONTEND=noninteractive

apt-get update -qq
apt-get install -y -qq haproxy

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

