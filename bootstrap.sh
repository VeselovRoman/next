#!/usr/bin/env bash
set -euo pipefail

# ======= CONFIG =======
ADMIN_USER="${ADMIN_USER:-roman}"
SSH_PORT="${SSH_PORT:-22}"
DOMAIN="${DOMAIN:-next.dayglimpse.art}"
UPSTREAM="${UPSTREAM:-http://127.0.0.1:57873/}"
SSH_ALLOWLIST="${SSH_ALLOWLIST:-10.128.0.0/24 5.35.114.155 65.109.136.172 37.27.1.109 13.217.36.116}"
SWAP_SIZE="${SWAP_SIZE:-1G}"
SWAPPINESS="${SWAPPINESS:-10}"
HTPASSWD_FILE="${HTPASSWD_FILE:-/etc/nginx/.xui_auth}"

log() { echo -e "\n==> $*\n"; }
append_if_missing() {
  local line="$1" file="$2"
  grep -qxF "$line" "$file" 2>/dev/null || echo "$line" >> "$file"
}

log "Updating system"
apt-get update
apt-get -y upgrade

log "Installing packages"
apt-get install -y nginx ufw wireguard jq unzip htop certbot python3-certbot-nginx curl

log "Creating admin user"
if ! id -u "${ADMIN_USER}" >/dev/null 2>&1; then
  adduser --disabled-password --gecos "" "${ADMIN_USER}"
fi
usermod -aG sudo "${ADMIN_USER}"
echo "${ADMIN_USER} ALL=(ALL) NOPASSWD:ALL" > "/etc/sudoers.d/90-${ADMIN_USER}-nopasswd"
chmod 440 "/etc/sudoers.d/90-${ADMIN_USER}-nopasswd"

log "Copying SSH keys"
if [[ -f /root/.ssh/authorized_keys ]]; then
  install -d -m 700 -o "${ADMIN_USER}" -g "${ADMIN_USER}" "/home/${ADMIN_USER}/.ssh"
  install -m 600 -o "${ADMIN_USER}" -g "${ADMIN_USER}" /root/.ssh/authorized_keys "/home/${ADMIN_USER}/.ssh/authorized_keys"
fi

log "Hardening SSH"
install -d -m 755 /etc/ssh/sshd_config.d
cat > /etc/ssh/sshd_config.d/99-hardening.conf <<EOF
Port ${SSH_PORT}
PermitRootLogin no
PasswordAuthentication no
KbdInteractiveAuthentication no
ChallengeResponseAuthentication no
UsePAM yes
PubkeyAuthentication yes
AllowUsers ${ADMIN_USER}
EOF

systemctl restart ssh

log "Setting up swap"
if ! swapon --show | grep -q '^/swapfile'; then
  fallocate -l "${SWAP_SIZE}" /swapfile
  chmod 600 /swapfile
  mkswap /swapfile
  swapon /swapfile
  append_if_missing "/swapfile none swap sw 0 0" /etc/fstab
fi

append_if_missing "vm.swappiness=${SWAPPINESS}" /etc/sysctl.conf
sysctl -p >/dev/null

log "Configuring UFW"
ufw --force reset
ufw default deny incoming
ufw default allow outgoing
ufw allow 80/tcp
ufw allow 443/tcp
for src in ${SSH_ALLOWLIST}; do
  ufw allow from "${src}" to any port "${SSH_PORT}" proto tcp
done
ufw deny "${SSH_PORT}"/tcp
ufw --force enable

log "Installing 3x-ui"
bash <(curl -Ls https://raw.githubusercontent.com/mhsanaei/3x-ui/master/install.sh)

log "Nginx rate-limit"
cat > /etc/nginx/conf.d/limit_req.conf <<'EOF'
limit_req_zone $binary_remote_addr zone=auth_limit:10m rate=10r/s;
limit_req_status 429;
EOF

log "Creating basic auth"
install -m 640 -o root -g www-data /dev/null "${HTPASSWD_FILE}"
grep -q "^roman:" "${HTPASSWD_FILE}" || echo 'roman:$apr1$INVBjhL1$57wfRpcjZ67H/7Hz1n7aB1' >> "${HTPASSWD_FILE}"

log "Configuring nginx vhost"
cat > "/etc/nginx/sites-available/${DOMAIN}" <<EOF
server {
    server_name ${DOMAIN};

    location / {
        auth_basic "Restricted";
        auth_basic_user_file ${HTPASSWD_FILE};

        proxy_pass ${UPSTREAM};
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto \$scheme;

        proxy_http_version 1.1;
        proxy_set_header Upgrade \$http_upgrade;
        proxy_set_header Connection "upgrade";

        proxy_read_timeout 300s;
        proxy_send_timeout 300s;

        limit_req zone=auth_limit burst=60 nodelay;
    }
}
EOF

ln -sf "/etc/nginx/sites-available/${DOMAIN}" "/etc/nginx/sites-enabled/${DOMAIN}"
rm -f /etc/nginx/sites-enabled/default || true

nginx -t
systemctl reload nginx

SERVER_IP=$(curl -s ifconfig.me || echo "<SERVER_IP>")

cat <<EOF

================= NEXT STEPS =================

1) DNS:
   ${DOMAIN} -> ${SERVER_IP}

2) TLS:
   sudo certbot --nginx -d ${DOMAIN}

3) WG:
   sudo nano /etc/wireguard/wg0.conf
   sudo wg-quick up wg0
   sudo systemctl enable wg-quick@wg0

4) Panel:
   https://${DOMAIN}

=============================================

EOF
