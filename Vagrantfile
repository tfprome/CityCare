# CityCare DEV VM (WBS 2.2.1 and 2.2.3): one VM that hosts the DEV environment and Jenkins.
#
#   vagrant up          build the VM: Docker, k3s and Jenkins, fully configured (about 10 to 15 min)
#   vagrant provision   run the setup again (safe to repeat)
#   vagrant destroy -f  delete the VM; `vagrant up` rebuilds it from this file
#
# Settings and secrets come from vagrant/.env (copy vagrant/.env.example and fill it in; git ignores
# it). Every variable there is described in the example. A variable set in your shell ($env:NAME)
# overrides the file. Secrets become Jenkins credentials (skipped when empty):
#   GITHUB_USER / GITHUB_TOKEN                                    -> credential "github"
#   CITYCARE_SMOKE_USER / CITYCARE_SMOKE_PASSWORD                 -> credential "citycare-dev-smoke-user"
#   CITYCARE_AWS_ACCESS_KEY_ID / CITYCARE_AWS_SECRET_ACCESS_KEY   -> credential "aws-citycare"
#   CITYCARE_REDMINE_API_KEY                                      -> credential "redmine-api-key"
#   CITYCARE_REDMINE_URL / CITYCARE_REDMINE_RELEASE_ISSUE         -> Jenkins env vars (the release log)
# Jenkins re-applies its configuration on every start (each `vagrant up`), and that removes any
# credential added in the UI. To add or change one on a running VM, edit vagrant/.env, then:
#   vagrant provision --provision-with jenkins
# A value given once is kept in the VM, so later `vagrant up` runs keep it.
# Jenkins is installed with no job, so nothing builds after `vagrant up`.
#
# Sizing: 8 GB / 4 CPUs (Jenkins + Docker builds + k3s with 3 data stores and 7 services).
# Override with CITYCARE_VM_MEMORY (MB) and CITYCARE_VM_CPUS.

# Load vagrant/.env (KEY=VALUE lines, # comments, optional quotes). Vagrant has no .env support of
# its own. "bom|utf-8" and strip cope with files saved by Notepad (BOM, CRLF).
env_file = File.join(__dir__, "vagrant", ".env")
if File.exist?(env_file)
  File.foreach(env_file, encoding: "bom|utf-8") do |line|
    line = line.strip
    next if line.empty? || line.start_with?("#")
    key, value = line.split("=", 2)
    key = key.to_s.strip
    next unless value && key =~ /\A[A-Z_][A-Z0-9_]*\z/
    value = value.strip.sub(/\A(['"])(.*)\1\z/, '\2')
    ENV[key] = value if ENV[key].to_s.empty?   # a variable set in the shell wins
  end
end

VM_IP = "192.168.56.50"

Vagrant.configure("2") do |config|
  config.vm.box = "ubuntu/jammy64"
  config.vm.box_version = "20241002.0.0"
  config.vm.box_check_update = false
  config.vm.hostname = "citycare-dev"
  config.vm.boot_timeout = 600

  # Windows reaches the VM directly: http://192.168.56.50 (CityCare), :8080 (Jenkins).
  config.vm.network "private_network", ip: VM_IP

  config.vm.provider "virtualbox" do |vb|
    vb.name   = "citycare-dev"
    vb.memory = (ENV["CITYCARE_VM_MEMORY"] || 8192).to_i
    vb.cpus   = (ENV["CITYCARE_VM_CPUS"] || 4).to_i
    vb.gui    = false
    # Resolve DNS through the Windows host instead of VirtualBox's NAT DNS proxy, which drops
    # lookups under load (image pulls failed with "lookup ...: Try again").
    vb.customize ["modifyvm", :id, "--natdnshostresolver1", "on"]
  end

  provision = "vagrant/provision"
  config.vm.provision "base",      type: "shell", path: "#{provision}/10-base.sh"
  config.vm.provision "docker",    type: "shell", path: "#{provision}/20-docker.sh"
  config.vm.provision "k3s",       type: "shell", path: "#{provision}/30-k3s.sh", env: { "VM_IP" => VM_IP }
  config.vm.provision "ci-tools",  type: "shell", path: "#{provision}/40-ci-tools.sh"
  config.vm.provision "jenkins",   type: "shell", path: "#{provision}/50-jenkins.sh", env: {
    "VM_IP"                   => VM_IP,
    "JENKINS_ADMIN_PASSWORD"  => ENV["JENKINS_ADMIN_PASSWORD"].to_s,
    "GITHUB_USER"             => ENV["GITHUB_USER"].to_s,
    "GITHUB_TOKEN"            => ENV["GITHUB_TOKEN"].to_s,
    "CITYCARE_SMOKE_USER"     => ENV["CITYCARE_SMOKE_USER"] || "admin@hcm.local",
    "CITYCARE_SMOKE_PASSWORD" => ENV["CITYCARE_SMOKE_PASSWORD"].to_s,
    "CITYCARE_AWS_ACCESS_KEY_ID"     => ENV["CITYCARE_AWS_ACCESS_KEY_ID"].to_s,
    "CITYCARE_AWS_SECRET_ACCESS_KEY" => ENV["CITYCARE_AWS_SECRET_ACCESS_KEY"].to_s,
    "CITYCARE_REDMINE_URL"           => ENV["CITYCARE_REDMINE_URL"].to_s,
    "CITYCARE_REDMINE_RELEASE_ISSUE" => ENV["CITYCARE_REDMINE_RELEASE_ISSUE"].to_s,
    "CITYCARE_REDMINE_API_KEY"       => ENV["CITYCARE_REDMINE_API_KEY"].to_s,
  }

  config.vm.post_up_message = <<~MSG
    CityCare DEV VM is up at #{VM_IP}
      Jenkins:   http://#{VM_IP}:8080   (user admin, no job yet)
                 generated password, if you did not set one:
                 vagrant ssh -c "sudo cat /var/lib/jenkins/casc-secrets/admin-password"
      CityCare:  http://#{VM_IP}        (after a deploy: bash /vagrant/k3s/dev/deploy.sh, or a Jenkins pipeline later)
      kubectl:   vagrant ssh -c "kubectl -n citycare-dev get pods"
  MSG
end
