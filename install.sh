
#!/usr/bin/env bash
set -Eeuo pipefail

# NesaarApp fresh Docker installation for Ubuntu 24.04 LTS
# Installs: Nesaar, MySQL (private Docker network), phpMyAdmin, Termix
# No schema.sql is mounted: Nesaar initializes its own application tables.

APP_DIR="/opt/NesaarApp"
COMPOSE_FILE="${APP_DIR}/docker-compose.yml"
DOCKER_MIRROR="https://docker.arvancloud.ir"
DNS_SERVERS=("178.22.122.100" "185.51.200.2")

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
NC='\033[0m'

log()  { echo -e "${BLUE}[INFO]${NC} $*"; }
ok()   { echo -e "${GREEN}[ OK ]${NC} $*"; }
warn() { echo -e "${YELLOW}[WARN]${NC} $*" >&2; }
die()  { echo -e "${RED}[ERROR]${NC} $*" >&2; exit 1; }

trap 'die "Installation failed at line ${LINENO}. Review the output above."' ERR

# -------------------------------------------------------------------
# Initial checks
# -------------------------------------------------------------------

[[ "${EUID}" -eq 0 ]] || die "This script must be run as root or with sudo."
[[ -r /dev/tty ]] || die "An interactive terminal is required."

if [[ ! -r /etc/os-release ]]; then
    die "Unable to detect the operating system."
fi

. /etc/os-release

[[ "${ID:-}" == "ubuntu" && "${VERSION_ID:-}" == "24.04" ]] \
    || die "This installer supports Ubuntu 24.04 LTS only."

if [[ -d /var/lib/docker/containers ]] \
    && [[ -n "$(find /var/lib/docker/containers -mindepth 1 -maxdepth 1 -type d -print -quit 2>/dev/null)" ]]; then
    die "Existing Docker containers were detected. Installation has been stopped to protect existing services and data."
fi

if [[ -d "${APP_DIR}" ]] \
    && [[ -n "$(find "${APP_DIR}" -mindepth 1 -maxdepth 1 -print -quit 2>/dev/null)" ]]; then
    die "The directory ${APP_DIR} already exists and is not empty. Check its contents before continuing."
fi

# -------------------------------------------------------------------
# Installation banner
# -------------------------------------------------------------------

cat <<'BANNER'
============================================================
        NesaarApp - Docker Installation (Ubuntu 24.04)
============================================================

This installation includes:

  - Nesaar Web       : TCP/80
  - phpMyAdmin       : TCP/8080
  - Termix           : TCP/8443
  - MySQL            : Private Docker network only
                       Port 3306 is not publicly exposed.

SECURITY NOTICE:

  - UFW firewall rules will be reset.
  - Only inbound TCP ports 80, 443, 8080 and 8443
    will be allowed publicly.
  - SSH port 22 will be blocked from public networks
    and allowed only from this stack's private Docker subnet.
  - After installation, the host SSH service can be accessed
    from Termix using host.docker.internal on port 22.
  - If you are running this installer over SSH, you may lose
    your remote SSH access after the firewall is enabled.

BANNER

read -r -p "Type YES to continue and reset UFW firewall rules: " CONFIRM </dev/tty
[[ "${CONFIRM}" == "YES" ]] || die "Installation cancelled by user."

# -------------------------------------------------------------------
# License public key validation
# -------------------------------------------------------------------

validate_license_public_key() {
    local value canonical

    while true; do
        printf "Enter the license issuer's public key (Base64): " >/dev/tty
        IFS= read -r value </dev/tty \
            || die "Failed to read the license public key from terminal."

        if [[ "$value" =~ ^[A-Za-z0-9+/]{43}=$ ]] \
            && canonical="$(printf '%s' "$value" | base64 --decode 2>/dev/null | base64 | tr -d '\n')" \
            && [[ "$canonical" == "$value" ]]; then

            printf '%s' "$value"
            return 0
        fi

        warn "Invalid public key. Enter a canonical Base64-encoded 32-byte public key."
    done
}

LICENSE_PUBLIC_KEY_B64="$(validate_license_public_key)"

# -------------------------------------------------------------------
# Database password validation
# -------------------------------------------------------------------

validate_password() {
    local label="$1"
    local value

    while true; do
        printf "Enter password for %s (minimum 12 characters; allowed: letters, numbers, . _ @ %% + = : -): " "$label" >/dev/tty

        IFS= read -r -s value </dev/tty \
            || die "Failed to read password from terminal."

        printf '\n' >/dev/tty

        [[ ${#value} -ge 12 ]] || {
            warn "Password must contain at least 12 characters."
            continue
        }

        [[ "$value" =~ ^[A-Za-z0-9._@%+=:-]+$ ]] || {
            warn "Password contains unsupported characters."
            continue
        }

        printf '%s' "$value"
        return 0
    done
}

while true; do
    PNU_DB_PASSWORD="$(validate_password 'MySQL user pnu_user')"
    PNU_DB_PASSWORD_CONFIRM="$(validate_password 'MySQL user pnu_user (confirmation)')"

    [[ "$PNU_DB_PASSWORD" == "$PNU_DB_PASSWORD_CONFIRM" ]] && break

    warn "Passwords do not match. Please try again."
done

while true; do
    MYSQL_ROOT_PASSWORD="$(validate_password 'MySQL root administrator')"
    MYSQL_ROOT_PASSWORD_CONFIRM="$(validate_password 'MySQL root administrator (confirmation)')"

    [[ "$MYSQL_ROOT_PASSWORD" == "$MYSQL_ROOT_PASSWORD_CONFIRM" ]] && break

    warn "Passwords do not match. Please try again."
done

[[ "$PNU_DB_PASSWORD" != "$MYSQL_ROOT_PASSWORD" ]] \
    || die "The MySQL root password and pnu_user password must be different."

# -------------------------------------------------------------------
# System update and basic packages
# -------------------------------------------------------------------

log "Updating package lists and upgrading Ubuntu..."

export DEBIAN_FRONTEND=noninteractive

apt-get update
apt-get full-upgrade -y

log "Installing essential tools and SSH server..."

apt-get install -y \
    mc unzip zip curl wget htop git net-tools tree ncdu tmux rsync jq ufw fail2ban \
    ca-certificates gnupg lsb-release apt-transport-https software-properties-common \
    python3 openssh-server systemd-resolved

# -------------------------------------------------------------------
# DNS configuration
# -------------------------------------------------------------------

log "Configuring system DNS..."

mkdir -p /etc/systemd/resolved.conf.d

cat > /etc/systemd/resolved.conf.d/nesaar-dns.conf <<EOF
[Resolve]
DNS=${DNS_SERVERS[0]} ${DNS_SERVERS[1]}
FallbackDNS=1.1.1.1 8.8.8.8
EOF

systemctl enable --now systemd-resolved
systemctl restart systemd-resolved

# -------------------------------------------------------------------
# Docker CE installation
# -------------------------------------------------------------------

log "Adding the official Docker CE repository..."

install -m 0755 -d /etc/apt/keyrings

curl -fsSL https://download.docker.com/linux/ubuntu/gpg \
    -o /etc/apt/keyrings/docker.asc

chmod a+r /etc/apt/keyrings/docker.asc

. /etc/os-release

echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/ubuntu ${VERSION_CODENAME} stable" \
    > /etc/apt/sources.list.d/docker.list

apt-get update

apt-get install -y \
    docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin

# -------------------------------------------------------------------
# Docker daemon configuration
# -------------------------------------------------------------------

log "Configuring Docker daemon and registry mirror..."

mkdir -p /etc/docker

cat > /etc/docker/daemon.json <<EOF
{
  "registry-mirrors": ["${DOCKER_MIRROR}"],
  "log-driver": "json-file",
  "log-opts": {
    "max-size": "10m",
    "max-file": "3"
  }
}
EOF

systemctl enable --now docker
systemctl restart docker

docker version >/dev/null
docker compose version >/dev/null

# -------------------------------------------------------------------
# Application directories
# -------------------------------------------------------------------

log "Creating NesaarApp directory structure..."

install -d -m 0750 \
    "${APP_DIR}" \
    "${APP_DIR}/db_data" \
    "${APP_DIR}/termix/data"

# -------------------------------------------------------------------
# Docker Compose configuration
# -------------------------------------------------------------------

log "Creating Docker Compose configuration..."

cat > "${COMPOSE_FILE}" <<EOF
services:
  web:
    image: ghcr.io/realdream-lab/nesaar:latest
    container_name: NesaarWeb
    restart: unless-stopped
    ports:
      - "80:80"
    environment:
      DB_HOST: db
      DB_NAME: PnuExamsSeatNumber
      DB_USER: pnu_user
      DB_PASS: "${PNU_DB_PASSWORD}"
      LICENSE_PUBLIC_KEY_B64: "${LICENSE_PUBLIC_KEY_B64}"
      TZ: Asia/Tehran
      SESSION_COOKIE_ALLOW_INSECURE: "1"
    depends_on:
      db:
        condition: service_healthy
    networks:
      - Nesaar_Network

  db:
    image: ghcr.io/realdream-lab/nesaardata:latest
    container_name: NesaarDB
    restart: unless-stopped
    environment:
      MYSQL_ROOT_PASSWORD: "${MYSQL_ROOT_PASSWORD}"
      MYSQL_DATABASE: PnuExamsSeatNumber
      MYSQL_USER: pnu_user
      MYSQL_PASSWORD: "${PNU_DB_PASSWORD}"
      TZ: Asia/Tehran
    command:
      - --default-authentication-plugin=mysql_native_password
      - --character-set-server=utf8mb4
      - --collation-server=utf8mb4_general_ci
      - --default-time-zone=+03:30
    volumes:
      - ${APP_DIR}/db_data:/var/lib/mysql
    networks:
      - Nesaar_Network
    healthcheck:
      test: ["CMD", "mysqladmin", "ping", "-h", "127.0.0.1", "-uroot", "-p${MYSQL_ROOT_PASSWORD}"]
      interval: 10s
      timeout: 5s
      retries: 15
      start_period: 30s

  Admin:
    image: ghcr.io/realdream-lab/nesaaradmin:latest
    container_name: NesaarAdmin
    restart: unless-stopped
    ports:
      - "8080:80"
    environment:
      PMA_HOST: db
      PMA_PORT: 3306
      TZ: Asia/Tehran
    depends_on:
      db:
        condition: service_healthy
    networks:
      - Nesaar_Network

  termix:
    image: ghcr.io/termix-ssh/termix:latest
    container_name: NesaarTermix
    restart: unless-stopped
    ports:
      - "8443:8080"
    environment:
      PORT: "8080"
      TZ: Asia/Tehran
    volumes:
      - ${APP_DIR}/termix/data:/app/data
    extra_hosts:
      - "host.docker.internal:host-gateway"
    networks:
      - Nesaar_Network

networks:
  Nesaar_Network:
    name: Nesaar_Network
    driver: bridge
    ipam:
      config:
        - subnet: 172.30.250.0/24
EOF

chmod 600 "${COMPOSE_FILE}"

# -------------------------------------------------------------------
# Compose validation
# -------------------------------------------------------------------

log "Validating Docker Compose configuration..."

cd "${APP_DIR}"
docker compose config -q

# -------------------------------------------------------------------
# SSH and Fail2ban
# -------------------------------------------------------------------

log "Enabling host SSH service..."

systemctl enable --now ssh
systemctl enable --now fail2ban

# -------------------------------------------------------------------
# UFW firewall configuration
# -------------------------------------------------------------------

log "Configuring UFW firewall..."

ufw --force reset

ufw default deny incoming
ufw default allow outgoing

ufw allow 80/tcp
ufw allow 443/tcp
ufw allow 8080/tcp
ufw allow 8443/tcp

# Allow SSH only from this stack's private Docker subnet.
ufw allow from 172.30.250.0/24 to any port 22 proto tcp

ufw logging low
ufw --force enable

# -------------------------------------------------------------------
# Pull images and start services
# -------------------------------------------------------------------

log "Pulling Docker images and starting services..."

docker compose pull
docker compose up -d

# -------------------------------------------------------------------
# Installation summary
# -------------------------------------------------------------------

log "Checking service status..."

docker compose ps

SERVER_IP="$(hostname -I | awk '{print $1}')"

cat <<EOF

============================================================
              NesaarApp Installation Completed
============================================================

Installation:
  Application directory : ${APP_DIR}
  Compose file          : ${COMPOSE_FILE}

Service URLs:
  Nesaar                : http://${SERVER_IP}/
  phpMyAdmin            : http://${SERVER_IP}:8080/
  Termix                : http://${SERVER_IP}:8443/

Host SSH access from Termix:
  Host                  : host.docker.internal
  Port                  : 22
  Username              : Your Linux server username
  Authentication        : The same user's password or SSH key

Database connection:
  Internal host         : db
  Internal port         : 3306
  Database              : PnuExamsSeatNumber
  Username              : pnu_user
  Public port           : Not exposed

Firewall:
  Public inbound TCP ports 80, 443, 8080 and 8443 are allowed.
  SSH is accepted only from this stack's private Docker subnet.

  Port 443 is open, but no service is published on it until
  a reverse proxy and SSL configuration are installed.

License:
  The configured public key has been passed to the Nesaar
  container through LICENSE_PUBLIC_KEY_B64.

Logs:
  cd ${APP_DIR} && docker compose logs -f

Portainer:
  You can deploy/manage this Compose stack in Portainer
  using the following file:

  ${COMPOSE_FILE}

============================================================
EOF

ok "NesaarApp has been successfully installed."
