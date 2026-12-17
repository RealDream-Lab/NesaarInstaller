
#!/usr/bin/env bash
set -Eeuo pipefail

# NesaarApp fresh Docker installation for Ubuntu 24.04 LTS
# Installs: Nesaar, MySQL (private Docker network), phpMyAdmin, Termix
# No schema.sql is mounted: Nesaar initializes its own application tables.

APP_DIR="/opt/NesaarApp"
COMPOSE_FILE="${APP_DIR}/docker-compose.yml"
DOCKER_MIRROR="https://docker.arvancloud.ir"
DNS_SERVERS=("178.22.122.100" "185.51.200.2")

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; BLUE='\033[0;34m'; NC='\033[0m'
log()  { echo -e "${BLUE}[INFO]${NC} $*"; }
ok()   { echo -e "${GREEN}[ OK ]${NC} $*"; }
warn() { echo -e "${YELLOW}[WARN]${NC} $*"; }
die()  { echo -e "${RED}[ERROR]${NC} $*" >&2; exit 1; }

trap 'die "خطا در خط ${LINENO}. نصب متوقف شد؛ خروجی بالا را بررسی کنید."' ERR

[[ "${EUID}" -eq 0 ]] || die "این اسکریپت باید با root یا sudo اجرا شود."

# Ensure an interactive terminal is available.
[[ -r /dev/tty ]] || die "ترمینال تعاملی در دسترس نیست. اسکریپت را از یک نشست ترمینال اجرا کنید."

if [[ ! -r /etc/os-release ]]; then
  die "تشخیص سیستم‌عامل ممکن نیست."
fi

. /etc/os-release

[[ "${ID:-}" == "ubuntu" && "${VERSION_ID:-}" == "24.04" ]] || \
  die "این اسکریپت فقط برای Ubuntu 24.04 طراحی شده است."

if [[ -d /var/lib/docker/containers && -n "$(find /var/lib/docker/containers -mindepth 1 -maxdepth 1 -type d -print -quit 2>/dev/null)" ]]; then
  die "در Docker فعلی کانتینر وجود دارد. برای جلوگیری از آسیب به نصب یا داده‌های قبلی، اسکریپت ادامه نمی‌دهد."
fi

if [[ -d "${APP_DIR}" && -n "$(find "${APP_DIR}" -mindepth 1 -maxdepth 1 -print -quit 2>/dev/null)" ]]; then
  die "مسیر ${APP_DIR} از قبل وجود دارد و خالی نیست. ابتدا وضعیت آن را بررسی کنید."
fi

cat <<'BANNER'
============================================================
        NesaarApp - Docker Installation (Ubuntu 24.04)
============================================================
این نصب شامل موارد زیر است:
  - Nesaar Web       : TCP/80
  - phpMyAdmin       : TCP/8080
  - Termix           : TCP/8443
  - MySQL            : فقط شبکه داخلی Docker، بدون انتشار پورت 3306

توجه امنیتی:
  - UFW بازنشانی می‌شود و فقط پورت‌های 80، 443، 8080 و 8443
    برای ورودی مجاز خواهند بود.
  - پورت SSH شماره 22 از اینترنت مسدود می‌شود و فقط از شبکه خصوصی همین استک مجاز است.
  - پس از نصب، اتصال SSH میزبان از داخل Termix با مقصد
    host.docker.internal و پورت 22 قابل استفاده است.
  - اگر از راه دور و از طریق SSH این اسکریپت را اجرا می‌کنید،
    پس از اعمال فایروال ممکن است نتوانید دوباره SSH بزنید.
BANNER

# Read confirmation from the actual terminal, not the curl pipe.
read -r -p "برای ادامه نصب و بازنشانی قوانین UFW عبارت YES را وارد کنید: " CONFIRM </dev/tty

[[ "${CONFIRM}" == "YES" ]] || die "نصب به درخواست کاربر لغو شد."

# Read passwords directly from the terminal.
# This works even when the script itself is piped into bash.
validate_password() {
  local label="$1"
  local value

  while true; do
    IFS= read -r -s -p \
      "رمز عبور ${label} (حداقل ۱۲ کاراکتر؛ حروف، اعداد و . _ @ % + = : -): " \
      value </dev/tty || die "دریافت رمز عبور ناموفق بود."

    printf '\n' >/dev/tty

    [[ ${#value} -ge 12 ]] || {
      warn "رمز باید حداقل ۱۲ کاراکتر باشد."
      continue
    }

    [[ "$value" =~ ^[A-Za-z0-9._@%+=:-]+$ ]] || {
      warn "رمز شامل کاراکتر غیرمجاز است."
      continue
    }

    printf '%s' "$value"
    return 0
  done
}

while true; do
  PNU_DB_PASSWORD="$(validate_password 'کاربر دیتابیس pnu_user')"
  PNU_DB_PASSWORD_CONFIRM="$(validate_password 'کاربر دیتابیس pnu_user (تکرار)')"

  [[ "$PNU_DB_PASSWORD" == "$PNU_DB_PASSWORD_CONFIRM" ]] && break

  warn "دو رمز یکسان نیستند؛ دوباره تلاش کنید."
done

while true; do
  MYSQL_ROOT_PASSWORD="$(validate_password 'مدیر دیتابیس MySQL root')"
  MYSQL_ROOT_PASSWORD_CONFIRM="$(validate_password 'مدیر دیتابیس MySQL root (تکرار)')"

  [[ "$MYSQL_ROOT_PASSWORD" == "$MYSQL_ROOT_PASSWORD_CONFIRM" ]] && break

  warn "دو رمز یکسان نیستند؛ دوباره تلاش کنید."
done

[[ "$PNU_DB_PASSWORD" != "$MYSQL_ROOT_PASSWORD" ]] || \
  die "رمز root و pnu_user باید متفاوت باشند."

log "به‌روزرسانی فهرست بسته‌ها و ارتقای Ubuntu..."
export DEBIAN_FRONTEND=noninteractive
apt-get update
apt-get full-upgrade -y

log "نصب ابزارهای پایه و سرویس SSH..."
apt-get install -y \
  mc unzip zip curl wget htop git net-tools tree ncdu tmux rsync jq ufw fail2ban \
  ca-certificates gnupg lsb-release apt-transport-https software-properties-common \
  python3 openssh-server systemd-resolved

log "تنظیم DNS سیستم..."
mkdir -p /etc/systemd/resolved.conf.d

cat > /etc/systemd/resolved.conf.d/nesaar-dns.conf <<EOF
[Resolve]
DNS=${DNS_SERVERS[0]} ${DNS_SERVERS[1]}
FallbackDNS=1.1.1.1 8.8.8.8
EOF

systemctl enable --now systemd-resolved
systemctl restart systemd-resolved

log "افزودن مخزن رسمی Docker CE..."
install -m 0755 -d /etc/apt/keyrings
curl -fsSL https://download.docker.com/linux/ubuntu/gpg -o /etc/apt/keyrings/docker.asc
chmod a+r /etc/apt/keyrings/docker.asc

. /etc/os-release

echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/ubuntu ${VERSION_CODENAME} stable" > /etc/apt/sources.list.d/docker.list

apt-get update

apt-get install -y \
  docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin

log "تنظیم Docker daemon و آینه دریافت ایمیج‌ها..."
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

log "ساخت ساختار پوشه‌های NesaarApp..."
install -d -m 0750 "${APP_DIR}" "${APP_DIR}/db_data" "${APP_DIR}/termix/data"

log "ایجاد Docker Compose..."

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

log "اعتبارسنجی Compose..."
cd "${APP_DIR}"
docker compose config -q

log "فعال‌سازی SSH میزبان (پورت 22 فقط برای ارتباط داخلی Docker)..."
systemctl enable --now ssh
systemctl enable --now fail2ban

log "تنظیم UFW؛ فقط پورت‌های 80، 443، 8080 و 8443 باز می‌مانند..."

ufw --force reset
ufw default deny incoming
ufw default allow outgoing

ufw allow 80/tcp
ufw allow 443/tcp
ufw allow 8080/tcp
ufw allow 8443/tcp

# Permit SSH only from this stack's private Docker subnet.
ufw allow from 172.30.250.0/24 to any port 22 proto tcp

ufw logging low
ufw --force enable

log "دریافت ایمیج‌ها و راه‌اندازی سرویس‌ها..."
docker compose pull
docker compose up -d

log "وضعیت سرویس‌ها:"
docker compose ps

SERVER_IP="$(hostname -I | awk '{print $1}')"

cat <<EOF

============================================================
                 نصب NesaarApp تکمیل شد
============================================================
مسیر نصب       : ${APP_DIR}
فایل Compose   : ${COMPOSE_FILE}

نشانی سرویس‌ها:
  Nesaar        : http://${SERVER_IP}/
  phpMyAdmin    : http://${SERVER_IP}:8080/
  Termix        : http://${SERVER_IP}:8443/

اتصال SSH میزبان از داخل Termix:
  Host          : host.docker.internal
  Port          : 22
  Username      : نام کاربری لینوکس سرور
  Authentication: رمز یا کلید SSH همان کاربر

پایگاه داده:
  Host داخلی    : db
  Port داخلی    : 3306
  Database      : PnuExamsSeatNumber
  Username      : pnu_user
  Public port   : منتشر نشده (ایمن‌تر)

فایروال UFW ورودی عمومی TCP پورت‌های 80، 443، 8080 و 8443 را مجاز می‌کند؛ SSH فقط از شبکه داخلی Docker این استک پذیرفته می‌شود.
پورت 443 باز است اما تا زمان نصب Reverse Proxy/SSL سرویسی روی آن منتشر نشده است.

برای مشاهده لاگ‌ها:
  cd ${APP_DIR} && docker compose logs -f

برای مدیریت از Portainer، استک را از مسیر زیر معرفی کنید:
  ${COMPOSE_FILE}
============================================================
EOF

ok "NesaarApp با موفقیت راه‌اندازی شد."
