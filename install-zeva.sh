#!/usr/bin/env bash
# ZEVA: one-time setup of a clean Ubuntu 22.04/24.04 VPS (Beget or any other). Run as root:
#   curl -fsSL https://raw.githubusercontent.com/antennashopru-web/zeva-releases/claude/project-thread-3a1wwt/install-zeva.sh -o zeva.sh && bash zeva.sh
# (a public copy of deploy/install.sh: the zeva repo is private, so the server cannot download it from there)
# Installs Docker, connects the private GitHub repo with a read-only deploy key, asks for the domain
# and the kie.ai key, starts the site with automatic HTTPS and auto-updates from main every 5 minutes.
set -euo pipefail
REPO="git@github.com:antennashopru-web/zeva.git"
DIR=/opt/zeva
KEY=/root/.ssh/zeva_deploy
say() { printf '\n\033[1;34m== %s\033[0m\n' "$*"; }

[ "$(id -u)" = 0 ] || { echo "Запустите от root (sudo -i)."; exit 1; }

say "1/6 Пакеты и Docker"
apt-get update -qq
apt-get install -y -qq git curl ca-certificates >/dev/null
command -v docker >/dev/null || curl -fsSL https://get.docker.com | sh
systemctl enable --now docker >/dev/null
# Docker Hub is throttled for servers in Russia: pull through a mirror (ZEVA_DOCKER_MIRROR=none to skip).
MIRROR="${ZEVA_DOCKER_MIRROR:-https://dockerhub.timeweb.cloud}"
if [ "$MIRROR" != none ] && ! grep -q registry-mirrors /etc/docker/daemon.json 2>/dev/null; then
  if curl -s -m 10 -o /dev/null -w '%{http_code}' "$MIRROR/v2/" | grep -qE '^(200|401)$'; then
    [ -s /etc/docker/daemon.json ] && cp /etc/docker/daemon.json /etc/docker/daemon.json.bak
    echo "{\"registry-mirrors\": [\"$MIRROR\"]}" > /etc/docker/daemon.json
    systemctl restart docker
    echo "Docker: зеркало $MIRROR"
  fi
fi

say "2/6 Файл подкачки (сборка сайта на 2 ГБ RAM)"
if ! swapon --show | grep -q .; then
  fallocate -l 2G /swapfile && chmod 600 /swapfile && mkswap /swapfile >/dev/null && swapon /swapfile
  grep -q /swapfile /etc/fstab || echo '/swapfile none swap sw 0 0' >> /etc/fstab
fi

say "3/6 Ключ доступа к GitHub (только чтение)"
mkdir -p /root/.ssh && chmod 700 /root/.ssh
[ -f "$KEY" ] || ssh-keygen -q -t ed25519 -N "" -C "zeva-server" -f "$KEY"
cat > /root/.ssh/config.zeva <<CFG
Host github.com
  IdentityFile $KEY
  IdentitiesOnly yes
  StrictHostKeyChecking accept-new
CFG
# Include must come first; sed '1i' does nothing on an empty file, so prepend by rewriting.
if ! grep -q "config.zeva" /root/.ssh/config 2>/dev/null; then
  { echo "Include /root/.ssh/config.zeva"; cat /root/.ssh/config 2>/dev/null || true; } > /root/.ssh/config.new
  mv /root/.ssh/config.new /root/.ssh/config && chmod 600 /root/.ssh/config
fi
until git ls-remote "$REPO" >/dev/null 2>&1; do
  if [ ! -t 0 ] && [ ! -e /dev/tty ] || [ -n "${ZEVA_NONINTERACTIVE:-}" ]; then
    echo "DEPLOY_KEY: $(cat "$KEY.pub")"
    echo "Добавьте этот ключ в GitHub → zeva → Settings → Deploy keys и запустите скрипт снова."
    exit 3
  fi
  echo
  echo "Откройте https://github.com/antennashopru-web/zeva/settings/keys/new"
  echo "Title: zeva-server, Key — вставьте строку ниже, галочку «Allow write access» НЕ ставьте, нажмите Add key:"
  echo
  cat "$KEY.pub"
  echo
  read -rp "Готово? Нажмите Enter, чтобы проверить… " _ </dev/tty
done
echo "GitHub подключён."

say "4/6 Код сайта"
if [ -d "$DIR/.git" ]; then git -C "$DIR" fetch -q origin main && git -C "$DIR" reset -q --hard origin/main
else git clone -q "$REPO" "$DIR"; fi

say "5/6 Настройки"
ENV="$DIR/deploy/.env"
if [ ! -f "$ENV" ]; then
  # Non-interactive: pass ZEVA_DOMAIN (and optionally KIE_API_KEY) in the environment.
  DOMAIN="${ZEVA_DOMAIN:-}"; KIE="${KIE_API_KEY:-}"
  IP=$(curl -fs4 https://api.ipify.org || true)
  [ -n "$DOMAIN" ] || read -rp "Домен сайта (например zeva.argede.ru): " DOMAIN </dev/tty
  # Always also answer on <ip>.sslip.io: a working https address even before the domain's DNS is set.
  [ -n "$IP" ] && DOMAIN="$DOMAIN, ${IP//./-}.sslip.io"
  [ -n "${ZEVA_DOMAIN:-}" ] || read -rsp "Ключ kie.ai для примерки (Enter — пропустить): " KIE </dev/tty; echo
  umask 077
  printf 'ZEVA_DOMAIN=%s\nKIE_API_KEY=%s\n' "$DOMAIN" "$KIE" > "$ENV"
fi
DOMAIN=$(grep '^ZEVA_DOMAIN=' "$ENV" | cut -d= -f2-)

say "6/6 Запуск (первая сборка 3–8 минут)"
cd "$DIR" && docker compose -f deploy/docker-compose.yml up -d --build
cat > /etc/systemd/system/zeva-update.service <<UNIT
[Unit]
Description=ZEVA: update from GitHub main
[Service]
Type=oneshot
ExecStart=$DIR/deploy/update.sh
UNIT
cat > /etc/systemd/system/zeva-update.timer <<UNIT
[Unit]
Description=ZEVA: check GitHub every 5 minutes
[Timer]
OnBootSec=2min
OnUnitActiveSec=5min
[Install]
WantedBy=timers.target
UNIT
systemctl daemon-reload && systemctl enable --now zeva-update.timer >/dev/null
command -v ufw >/dev/null && ufw status | grep -q active && ufw allow 80,443/tcp >/dev/null || true

echo
echo "Готово! Сайт: https://${DOMAIN%%,*}  (сертификат выпускается за 1–2 минуты после первого открытия)"
echo "Адреса: $DOMAIN"
echo "Обновления с GitHub подтягиваются сами каждые 5 минут."
