#!/usr/bin/env bash
# Jenkins LTS, installed and configured as code (JCasC): no setup wizard; the admin user, plugins and
# credentials come from /var/lib/jenkins/casc.yaml, written here. No job is created: pipelines are
# added later, so nothing builds on its own after `vagrant up`.
# JCasC re-applies casc.yaml on EVERY Jenkins start (each `vagrant up`, not only a provision): the
# credential store is replaced by the list below and the admin password is reset. Credentials or
# security changes made in the UI are therefore lost; declare them here instead.
#
# Secrets come from the env (set by the Vagrantfile from your shell) and are stored only in
# /var/lib/jenkins/casc-secrets (jenkins, mode 600). They are never printed. A secret not given on a
# later `vagrant provision` keeps its earlier value.
set -euo pipefail
export DEBIAN_FRONTEND=noninteractive
: "${VM_IP:?VM_IP is not set}"
PLUGIN_MANAGER_VERSION=2.17.0
# Plugin IDs from plugins.jenkins.io; the plugin manager adds their dependencies and picks versions
# that fit the installed Jenkins. Add or remove an ID here, then run `vagrant provision`.
PLUGIN_LIST=(
  # base: configuration as code, pipelines, Git, credentials
  configuration-as-code workflow-aggregator git credentials-binding plain-credentials timestamper
  pipeline-stage-view              # Pipeline Stage View
  junit                            # JUnit (unit test results on the build page)
  docker-plugin                    # Docker
  docker-workflow                  # Docker Pipeline
  generic-webhook-trigger          # Generic Webhook Trigger
  dependency-check-jenkins-plugin  # OWASP Dependency-Check
  sonar                            # SonarQube Scanner
  htmlpublisher                    # HTML Publisher
  build-history-manager            # Build History Manager (discarding build history)
  email-ext                        # Email Extension
  emailext-template                # Email Extension Template
  role-strategy                    # Role-based Authorization Strategy (RBAC)
)
PLUGINS="${PLUGIN_LIST[*]}"

JH=/var/lib/jenkins
SECRETS=$JH/casc-secrets

# ---------------------------------------------------------------- install
if ! command -v jenkins >/dev/null; then
  echo "==> Java 21 and Jenkins LTS"
  apt-get install -y -qq openjdk-21-jre-headless >/dev/null
  install -m 0755 -d /etc/apt/keyrings
  curl -fsSL https://pkg.jenkins.io/debian-stable/jenkins.io-2026.key -o /etc/apt/keyrings/jenkins-keyring.asc
  echo "deb [signed-by=/etc/apt/keyrings/jenkins-keyring.asc] https://pkg.jenkins.io/debian-stable binary/" \
    > /etc/apt/sources.list.d/jenkins.list
  apt-get update -qq
  apt-get install -y -qq jenkins >/dev/null
fi

mkdir -p /etc/systemd/system/jenkins.service.d
cat > /etc/systemd/system/jenkins.service.d/citycare.conf <<EOF
[Service]
Environment="JAVA_OPTS=-Djava.awt.headless=true -Djenkins.install.runSetupWizard=false -Xmx1g"
Environment="CASC_JENKINS_CONFIG=$JH/casc.yaml"
TimeoutStartSec=600
EOF
systemctl daemon-reload

# ---------------------------------------------------------------- plugins
if [[ $(cat "$JH/plugins/.citycare-plugins" 2>/dev/null) != "$PLUGINS" ]]; then
  echo "==> plugins: $PLUGINS"
  jar=/opt/jenkins-plugin-manager-$PLUGIN_MANAGER_VERSION.jar
  [[ -f $jar ]] || curl -fsSL -o "$jar" \
    "https://github.com/jenkinsci/plugin-installation-manager-tool/releases/download/$PLUGIN_MANAGER_VERSION/jenkins-plugin-manager-$PLUGIN_MANAGER_VERSION.jar"
  mkdir -p "$JH/plugins"
  # shellcheck disable=SC2086  # PLUGINS is a word list on purpose
  java -jar "$jar" --war /usr/share/java/jenkins.war --plugin-download-directory "$JH/plugins" \
    --plugins $PLUGINS >/dev/null
  echo "$PLUGINS" > "$JH/plugins/.citycare-plugins"
fi

# ---------------------------------------------------------------- wiring for ci/Jenkinsfile
# Build images with Docker; copy them into k3s with exactly one root command (k3s/dev/deploy.sh).
usermod -aG docker jenkins
echo 'jenkins ALL=(root) NOPASSWD: /usr/local/bin/k3s ctr images import -' > /tmp/jenkins-k3s
visudo -cqf /tmp/jenkins-k3s
install -m 0440 /tmp/jenkins-k3s /etc/sudoers.d/jenkins-k3s
rm -f /tmp/jenkins-k3s

# ---------------------------------------------------------------- secrets
install -d -o jenkins -g jenkins -m 700 "$SECRETS"
put() { umask 077; printf '%s' "$2" > "$SECRETS/$1"; chown jenkins:jenkins "$SECRETS/$1"; chmod 600 "$SECRETS/$1"; }

install -o jenkins -g jenkins -m 600 /etc/rancher/k3s/k3s.yaml "$SECRETS/k3s-dev.yaml"
if [[ -n ${JENKINS_ADMIN_PASSWORD:-} ]]; then put admin-password "$JENKINS_ADMIN_PASSWORD"
elif [[ ! -s $SECRETS/admin-password ]]; then put admin-password "$(openssl rand -hex 16)"; GENERATED=1
fi
[[ -n ${GITHUB_USER:-} ]]  && put github-user "$GITHUB_USER"
[[ -n ${GITHUB_TOKEN:-} ]] && put github-token "$GITHUB_TOKEN"
[[ -n ${CITYCARE_SMOKE_PASSWORD:-} ]] && { put smoke-user "${CITYCARE_SMOKE_USER:-admin@hcm.local}"; put smoke-password "$CITYCARE_SMOKE_PASSWORD"; }
[[ -n ${CITYCARE_AWS_ACCESS_KEY_ID:-} ]]     && put aws-key-id "$CITYCARE_AWS_ACCESS_KEY_ID"
[[ -n ${CITYCARE_AWS_SECRET_ACCESS_KEY:-} ]] && put aws-secret-key "$CITYCARE_AWS_SECRET_ACCESS_KEY"
# Redmine release log (ci/scripts/release-note.sh): the API key is a secret; the URL and the issue number
# are not, but are kept the same way so a later provision without them keeps them. They go into the
# YAML below, so only plain values are accepted.
if [[ -n ${CITYCARE_REDMINE_URL:-} ]]; then
  url_re='^https?://[A-Za-z0-9._~:/?#@!$()*+,;=%-]+$'   # no spaces, quotes, | or &: it goes into YAML through sed
  [[ $CITYCARE_REDMINE_URL =~ $url_re ]] \
    || { echo "ERROR: CITYCARE_REDMINE_URL must be a plain http(s) URL" >&2; exit 1; }
  put redmine-url "${CITYCARE_REDMINE_URL%/}"
fi
if [[ -n ${CITYCARE_REDMINE_RELEASE_ISSUE:-} ]]; then
  [[ $CITYCARE_REDMINE_RELEASE_ISSUE =~ ^[0-9]+$ ]] \
    || { echo "ERROR: CITYCARE_REDMINE_RELEASE_ISSUE must be an issue number" >&2; exit 1; }
  put redmine-release-issue "$CITYCARE_REDMINE_RELEASE_ISSUE"
fi
[[ -n ${CITYCARE_REDMINE_API_KEY:-} ]] && put redmine-api-key "$CITYCARE_REDMINE_API_KEY"
unset JENKINS_ADMIN_PASSWORD GITHUB_TOKEN CITYCARE_SMOKE_PASSWORD CITYCARE_AWS_ACCESS_KEY_ID CITYCARE_AWS_SECRET_ACCESS_KEY CITYCARE_REDMINE_API_KEY

HAS_GITHUB=false; [[ -s $SECRETS/github-user && -s $SECRETS/github-token ]] && HAS_GITHUB=true
HAS_SMOKE=false;  [[ -s $SECRETS/smoke-user && -s $SECRETS/smoke-password ]] && HAS_SMOKE=true
HAS_AWS=false;    [[ -s $SECRETS/aws-key-id && -s $SECRETS/aws-secret-key ]] && HAS_AWS=true
$HAS_AWS || echo "NOTE: no AWS key set; credential aws-citycare is not created (ECR/PROD stages need it)."
HAS_REDMINE=false; [[ -s $SECRETS/redmine-api-key ]] && HAS_REDMINE=true
REDMINE_URL=$(cat "$SECRETS/redmine-url" 2>/dev/null || true)
REDMINE_RELEASE_ISSUE=$(cat "$SECRETS/redmine-release-issue" 2>/dev/null || true)
[[ $HAS_REDMINE == true && -n $REDMINE_URL && -n $REDMINE_RELEASE_ISSUE ]] \
  || echo "NOTE: Redmine release log not fully set (CITYCARE_REDMINE_URL, _RELEASE_ISSUE, _API_KEY); release notes are only archived, not posted."

# ---------------------------------------------------------------- casc.yaml
# Quoted heredocs: ${readFile:...} is JCasC syntax and must reach the file unexpanded.
# __PLACEHOLDERS__ are filled in by sed afterwards (none of them is a secret).
{
cat <<'YAML'
# Generated by vagrant/provision/50-jenkins.sh. Do not edit: the next provision overwrites it.
jenkins:
  systemMessage: "CityCare DEV Jenkins, configured as code (vagrant/provision/50-jenkins.sh). Credentials and security changes made here are lost on the next restart; set them through vagrant provision."
  numExecutors: 1
  mode: NORMAL
  securityRealm:
    local:
      allowsSignup: false
      users:
        - id: admin
          name: Administrator
          password: "${readFile:__SECRETS__/admin-password}"
  authorizationStrategy:
    loggedInUsersCanDoAnything:
      allowAnonymousRead: false
  # Read by ci/scripts/release-note.sh (empty = the release note is not posted).
  globalNodeProperties:
    - envVars:
        env:
          - key: REDMINE_URL
            value: "__REDMINE_URL__"
          - key: REDMINE_RELEASE_ISSUE
            value: "__REDMINE_RELEASE_ISSUE__"

unclassified:
  location:
    url: "http://__VM_IP__:8080/"

credentials:
  system:
    domainCredentials:
      - credentials:
          - file:
              scope: GLOBAL
              id: k3s-dev-kubeconfig
              description: "kubeconfig of the DEV k3s in this VM"
              fileName: k3s-dev.yaml
              secretBytes: "${readFileBase64:__SECRETS__/k3s-dev.yaml}"
YAML
if $HAS_GITHUB; then cat <<'YAML'
          - usernamePassword:
              scope: GLOBAL
              id: github
              description: "GitHub read access to the CityCare repo"
              username: "${readFile:__SECRETS__/github-user}"
              password: "${readFile:__SECRETS__/github-token}"
YAML
fi
if $HAS_SMOKE; then cat <<'YAML'
          - usernamePassword:
              scope: GLOBAL
              id: citycare-dev-smoke-user
              description: "DEV login used by the smoke test"
              username: "${readFile:__SECRETS__/smoke-user}"
              password: "${readFile:__SECRETS__/smoke-password}"
YAML
fi
if $HAS_REDMINE; then cat <<'YAML'
          - string:
              scope: GLOBAL
              id: redmine-api-key
              description: "Redmine API key: posts each PROD release to the release log issue"
              secret: "${readFile:__SECRETS__/redmine-api-key}"
YAML
fi
if $HAS_AWS; then cat <<'YAML'
          - usernamePassword:
              scope: GLOBAL
              id: aws-citycare
              description: "AWS IAM access key for ECR push and PROD deploy"
              username: "${readFile:__SECRETS__/aws-key-id}"
              password: "${readFile:__SECRETS__/aws-secret-key}"
YAML
fi
} > "$JH/casc.yaml.new"

sed -i -e "s|__SECRETS__|$SECRETS|g" -e "s|__VM_IP__|$VM_IP|g" \
       -e "s|__REDMINE_URL__|${REDMINE_URL//&/\\&}|g" -e "s|__REDMINE_RELEASE_ISSUE__|$REDMINE_RELEASE_ISSUE|g" "$JH/casc.yaml.new"
install -o jenkins -g jenkins -m 600 "$JH/casc.yaml.new" "$JH/casc.yaml"
rm -f "$JH/casc.yaml.new"
chown -R jenkins:jenkins "$JH/plugins"

# ---------------------------------------------------------------- start and check
echo "==> starting Jenkins (the first start takes a few minutes)"
systemctl enable -q jenkins
systemctl restart jenkins
for _ in $(seq 1 120); do
  [[ $(curl -s -o /dev/null -w '%{http_code}' http://127.0.0.1:8080/login) == 200 ]] && break
  sleep 5
done
[[ $(curl -s -o /dev/null -w '%{http_code}' http://127.0.0.1:8080/login) == 200 ]] \
  || { echo "ERROR: Jenkins did not come up. Look at: sudo journalctl -u jenkins -n 100" >&2; exit 1; }

# Logging in as admin works only if casc.yaml was applied. The password goes through a netrc on a
# pipe, never on the command line.
me=$(curl -s -o /dev/null -w '%{http_code}' --netrc-file <(printf 'machine 127.0.0.1 login admin password %s\n' "$(cat "$SECRETS/admin-password")") \
  http://127.0.0.1:8080/whoAmI/api/json)
[[ $me == 200 ]] || { echo "ERROR: admin login failed (HTTP $me). JCasC errors: sudo journalctl -u jenkins | grep -i casc" >&2; exit 1; }

echo "Jenkins is up: http://$VM_IP:8080 (user admin). No job yet."
[[ -n ${GENERATED:-} ]] && echo "Admin password was generated: vagrant ssh -c \"sudo cat $SECRETS/admin-password\""
exit 0
