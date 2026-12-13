# -*- mode: ruby -*-
# vi: set ft=ruby :

# Cargar variables desde .env (o .env.example como respaldo si no existe .env)
env_file = File.exist?('.env') ? '.env' : '.env.example'
ENV_VARS = {}
File.foreach(env_file) do |line|
  line = line.strip
  next if line.empty? || line.start_with?('#')
  key, value = line.split('=', 2)
  ENV_VARS[key] = value.gsub(/\A['"]|['"]\z/, '') if key && value
end

Vagrant.configure("2") do |config|
  config.vm.box = "debian/bookworm64"
  config.vm.box_check_update = false

  # CAPA 4: CLÚSTER MARIADB GALERA (3 nodos - 1024 MB RAM cada uno)
  db_nodes = [
    { name: "serverdatosFrancisco",  ip: ENV_VARS['DB1_IP'], id: "1" },
    { name: "serverdatos2Francisco", ip: ENV_VARS['DB2_IP'], id: "2" },
    { name: "serverdatos3Francisco", ip: ENV_VARS['DB3_IP'], id: "3" }
  ]

  db_nodes.each do |node|
    config.vm.define node[:name] do |db|
      db.vm.hostname = node[:name]
      db.vm.network "private_network", ip: node[:ip], virtualbox__intnet: "red_interna_ha"
      db.vm.provider "virtualbox" do |vb|
        vb.name = node[:name]
        vb.memory = 1024
        vb.cpus = 1
      end
      db.vm.provision "shell",
        path: "scripts/provision_db.sh",
        env: ENV_VARS.merge({ "NODE_ID" => node[:id], "NODE_IP" => node[:ip], "NODE_NAME" => node[:name] })
    end
  end

  # CAPA 3: BALANCEADOR DE BASE DE DATOS HAPROXY (512 MB RAM)
  config.vm.define "proxyBBDDFrancisco" do |hap|
    hap.vm.hostname = "proxyBBDDFrancisco"
    hap.vm.network "private_network", ip: ENV_VARS['HAPROXY_IP'], virtualbox__intnet: "red_interna_ha"
    hap.vm.provider "virtualbox" do |vb|
      vb.name = "proxyBBDDFrancisco"
      vb.memory = 512
      vb.cpus = 1
    end
    hap.vm.provision "shell",
      path: "scripts/provision_haproxy.sh",
      env: ENV_VARS
  end

  # CAPA 2 (Almacenamiento y Ejecución): SERVIDOR NFS + PHP-FPM (512 MB RAM)
  config.vm.define "serverNFSFrancisco" do |nfs|
    nfs.vm.hostname = "serverNFSFrancisco"
    nfs.vm.network "private_network", ip: ENV_VARS['NFS_IP'], virtualbox__intnet: "red_interna_ha"
    nfs.vm.provider "virtualbox" do |vb|
      vb.name = "serverNFSFrancisco"
      vb.memory = 512
      vb.cpus = 1
    end
    nfs.vm.provision "shell",
      path: "scripts/provision_nfs_php.sh",
      env: ENV_VARS
  end

  # CAPA 2 (Frontal Web): SERVIDORES WEB NGINX (2 nodos - 512 MB RAM)
  web_nodes = [
    { name: "serverweb1Francisco", ip: ENV_VARS['WEB1_IP'] },
    { name: "serverweb2Francisco", ip: ENV_VARS['WEB2_IP'] }
  ]

  web_nodes.each do |web|
    config.vm.define web[:name] do |w|
      w.vm.hostname = web[:name]
      w.vm.network "private_network", ip: web[:ip], virtualbox__intnet: "red_interna_ha"
      w.vm.provider "virtualbox" do |vb|
        vb.name = web[:name]
        vb.memory = 512
        vb.cpus = 1
      end
      w.vm.provision "shell",
        path: "scripts/provision_web.sh",
        env: ENV_VARS
    end
  end

  # CAPA 1: BALANCEADOR DE CARGA NGINX (Expuesto al anfitrión - 512 MB RAM)
  config.vm.define "balanceadorFrancisco" do |lb|
    lb.vm.hostname = "balanceadorFrancisco"
    lb.vm.network "private_network", ip: ENV_VARS['LB_IP'], virtualbox__intnet: "red_interna_ha"
    lb.vm.network "forwarded_port", guest: 80, host: ENV_VARS['HOST_PORT'].to_i, id: "http"
    lb.vm.provider "virtualbox" do |vb|
      vb.name = "balanceadorFrancisco"
      vb.memory = 512
      vb.cpus = 1
    end
    lb.vm.provision "shell",
      path: "scripts/provision_lb.sh",
      env: ENV_VARS
  end
end

