#!/usr/bin/env bash
# =====================================================================================
#  NetBird Routing-Peer – Einrichtung und Härtung (Systemhaus Cramer)
#
#  Für eine frische Ubuntu Server LTS-VM (26.04 oder 24.04, Minimalinstallation) beim Kunden.
#  Installiert NetBird aus dem offiziellen Repository, verbindet mit dem Setup-Key aus dem
#  Zugriffsportal und härtet das System (orientiert an CIS Level 1):
#    - Firewall: eingehend alles zu, außer über NetBird (dort filtern die NetBird-Policies)
#    - SSH nur per Zertifikat (CA im Zugriffsportal) oder Schlüssel, kein Root, nur über NetBird
#    - automatische Sicherheits- und NetBird-Updates mit nächtlichem Neustart bei Bedarf
#    - Kernel-/Netz-Parameter, unnötige Dienste und Kernel-Module aus, auditd, AppArmor
#
#  Aufruf (der fertige Befehl steht im Zugriffsportal auf der Kundenseite):
#    sudo bash setup-router.sh --setup-key <KEY> --ssh-ca "<CA-PUBKEY>" [--hostname <NAME>]
#
#  Kann gefahrlos erneut ausgeführt werden (z. B. um die Härtung zu aktualisieren); ohne
#  --setup-key bleibt eine bestehende NetBird-Verbindung unverändert.
# =====================================================================================
set -Eeuo pipefail

SCRIPT_VERSION="1.2.0"
MANAGEMENT_URL="https://netbird.systemhaus-cramer.de"
SETUP_KEY=""
NB_HOSTNAME=""
ADMIN_USER="${SUDO_USER:-}"
SSH_KEYS=()
SSH_CA=""
SSH_PRINCIPAL="cramer"
LOG=/var/log/netbird-router-setup.log

usage() {
  cat <<'EOF'
Aufruf: sudo bash setup-router.sh --setup-key <KEY> [Optionen]

  --setup-key KEY         Setup-Key aus dem Zugriffsportal (einmal verwendbar)
  --management-url URL    NetBird-Server (Standard: https://netbird.systemhaus-cramer.de)
  --hostname NAME         Name des Rechners in NetBird und im System, z. B. router-mueller
  --admin-user NAME       Lokaler Admin für SSH (Standard: der Benutzer, der sudo aufruft)
  --ssh-ca "PUBKEY"       Öffentlicher Schlüssel der SSH-CA aus dem Zugriffsportal; Admins melden
                          sich dann mit kurzlebigen Zertifikaten als Benutzer "cramer" an
  --ssh-key "PUBKEY"      Zusätzlich ein fester öffentlicher Schlüssel (Notfall, mehrfach möglich)
  -h, --help              Diese Hilfe
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --setup-key) SETUP_KEY="${2:-}"; shift 2 ;;
    --management-url) MANAGEMENT_URL="${2:-}"; shift 2 ;;
    --hostname) NB_HOSTNAME="${2:-}"; shift 2 ;;
    --admin-user) ADMIN_USER="${2:-}"; shift 2 ;;
    --ssh-key) SSH_KEYS+=("${2:-}"); shift 2 ;;
    --ssh-ca) SSH_CA="${2:-}"; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    *) echo "Unbekannte Option: $1" >&2; usage; exit 2 ;;
  esac
done

step() { printf '\n\033[1;36m==> %s\033[0m\n' "$*"; }
warn() { printf '\033[1;33mWARNUNG: %s\033[0m\n' "$*"; }
die()  { printf '\033[1;31mFEHLER: %s\033[0m\n' "$*" >&2; exit 1; }
trap 'die "Abbruch in Zeile $LINENO (Befehl: $BASH_COMMAND). Details: $LOG"' ERR

# --- Vorprüfungen -------------------------------------------------------------------------
[[ $EUID -eq 0 ]] || die "Bitte mit sudo ausführen."
. /etc/os-release
[[ "${ID:-}" == "ubuntu" ]] || die "Nur für Ubuntu Server gedacht (gefunden: ${PRETTY_NAME:-unbekannt})."
case "${VERSION_ID:-}" in
  26.04|24.04) ;;
  *) die "Getestet für Ubuntu 26.04 und 24.04 LTS (gefunden: $VERSION_ID)." ;;
esac
[[ "$MANAGEMENT_URL" =~ ^https://[A-Za-z0-9.-]+(:[0-9]+)?/?$ ]] || die "Ungültige --management-url."
[[ -z "$SETUP_KEY" || "$SETUP_KEY" =~ ^[A-Za-z0-9-]{20,80}$ ]] || die "Der Setup-Key sieht ungültig aus."
[[ -z "$NB_HOSTNAME" || "$NB_HOSTNAME" =~ ^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$ ]] \
  || die "--hostname: nur Kleinbuchstaben, Ziffern und Bindestriche (max. 63 Zeichen)."
if [[ -z "$ADMIN_USER" || "$ADMIN_USER" == "root" ]]; then
  die "Bitte als normaler Benutzer mit sudo starten oder --admin-user angeben."
fi
id "$ADMIN_USER" >/dev/null 2>&1 || die "Benutzer $ADMIN_USER gibt es nicht."
for k in "${SSH_KEYS[@]}"; do
  [[ "$k" =~ ^(ssh-ed25519|ecdsa-sha2-nistp(256|384|521)|ssh-rsa|sk-ssh-ed25519@openssh\.com)\ [A-Za-z0-9+/=]+(\ .*)?$ ]] \
    || die "Ungültiger SSH-Schlüssel: ${k:0:40}…"
done

if [[ -n "$SSH_CA" && ! "$SSH_CA" =~ ^ssh-ed25519\ [A-Za-z0-9+/=]+(\ [A-Za-z0-9._@-]+)?$ ]]; then
  die "Ungültiger --ssh-ca Schlüssel (erwartet: ssh-ed25519 AAAA… name)."
fi
if [[ -n "$SSH_CA" && "$ADMIN_USER" != "$SSH_PRINCIPAL" ]]; then
  warn "Admins melden sich per Zertifikat als \"$SSH_PRINCIPAL\" an, das Skript läuft aber als \"$ADMIN_USER\"."
  warn "Empfehlung: Bei der Ubuntu-Installation den Benutzer \"$SSH_PRINCIPAL\" anlegen. Zertifikate gelten jetzt für $ADMIN_USER."
fi

exec > >(tee -a "$LOG") 2>&1
echo "---- $(date -Is) setup-router.sh $SCRIPT_VERSION ----"
export DEBIAN_FRONTEND=noninteractive
# needrestart nur auflisten: Dienst-Neustarts (z. B. systemd-networkd) mitten in der Einrichtung können hängen.
# Neue Kernel/Bibliotheken werden mit dem Neustart am Ende aktiv.
export NEEDRESTART_MODE=l
APT="apt-get -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold -y -q"

# --- 1. System aktualisieren, Pakete -------------------------------------------------------
step "System aktualisieren und Pakete installieren"
apt-get update -q
$APT full-upgrade
PKGS=(ca-certificates curl gnupg nftables openssh-server unattended-upgrades apt-listchanges
      auditd apparmor apparmor-utils libpam-pwquality needrestart)
case "$(systemd-detect-virt 2>/dev/null || true)" in
  vmware) PKGS+=(open-vm-tools) ;;
  kvm|qemu) PKGS+=(qemu-guest-agent) ;;
  microsoft) PKGS+=(linux-cloud-tools-virtual) ;;
esac
$APT install "${PKGS[@]}"

# --- 2. Unnötiges entfernen ------------------------------------------------------------------
step "Unnötige Dienste und Pakete entfernen"
for p in snapd apport whoopsie popularity-contest ubuntu-report avahi-daemon cups telnet rsh-client; do
  if dpkg -s "$p" >/dev/null 2>&1; then $APT purge "$p"; fi
done
$APT autoremove --purge
if [[ -f /etc/default/motd-news ]]; then sed -i 's/^ENABLED=.*/ENABLED=0/' /etc/default/motd-news; fi
systemctl disable --now motd-news.timer 2>/dev/null || true

# --- 3. NetBird ------------------------------------------------------------------------------
step "NetBird installieren"
install -d -m 0755 /usr/share/keyrings
curl -fsSL https://pkgs.netbird.io/debian/public.key \
  | gpg --batch --yes --dearmor -o /usr/share/keyrings/netbird-archive-keyring.gpg
echo "deb [signed-by=/usr/share/keyrings/netbird-archive-keyring.gpg] https://pkgs.netbird.io/debian stable main" \
  > /etc/apt/sources.list.d/netbird.list
apt-get update -q
$APT install netbird
netbird service install >/dev/null 2>&1 || true
netbird service start >/dev/null 2>&1 || true
systemctl enable netbird >/dev/null 2>&1 || true

if [[ -n "$NB_HOSTNAME" ]]; then
  hostnamectl set-hostname "$NB_HOSTNAME"
  grep -q "127.0.1.1" /etc/hosts && sed -i "s/^127\.0\.1\.1.*/127.0.1.1 $NB_HOSTNAME/" /etc/hosts \
    || echo "127.0.1.1 $NB_HOSTNAME" >> /etc/hosts
fi

# --- 4. Firewall -----------------------------------------------------------------------------
# Eigene Tabelle, KEIN "flush ruleset": NetBird verwaltet seine Forwarding-/NAT-Regeln selbst.
# Eingehend: alles zu außer Antworten, Loopback, ICMP und NetBird (wt0). Auf wt0 entscheiden
# die NetBird-Policies (z. B. SSH nur für Netbird-Admins). Forwarding wird hier nicht angefasst.
step "Firewall (nftables) einrichten"
cat > /etc/nftables.conf <<'EOF'
#!/usr/sbin/nft -f
# Verwaltet von setup-router.sh (NetBird-Routing-Peer). NetBird legt eigene Tabellen an.
table inet cramer_hardening
delete table inet cramer_hardening
table inet cramer_hardening {
  chain input {
    type filter hook input priority 0; policy drop;
    ct state established,related accept
    ct state invalid drop
    iif "lo" accept
    iifname "wt0" accept
    meta l4proto icmp icmp type { echo-request, destination-unreachable, time-exceeded, parameter-problem } accept
    meta l4proto ipv6-icmp accept
    udp sport 67 udp dport 68 accept
    udp dport 51820 accept
    limit rate 5/minute log prefix "nft-drop-in: " level info
  }
}
EOF
nft -c -f /etc/nftables.conf
systemctl enable nftables >/dev/null
systemctl restart nftables

# --- 5. SSH ----------------------------------------------------------------------------------
step "SSH härten (nur Schlüssel, nur über NetBird)"
ADMIN_HOME="$(getent passwd "$ADMIN_USER" | cut -d: -f6)"
install -d -m 0700 -o "$ADMIN_USER" -g "$ADMIN_USER" "$ADMIN_HOME/.ssh"
touch "$ADMIN_HOME/.ssh/authorized_keys"
for k in "${SSH_KEYS[@]}"; do
  grep -qxF "$k" "$ADMIN_HOME/.ssh/authorized_keys" || echo "$k" >> "$ADMIN_HOME/.ssh/authorized_keys"
done
chown "$ADMIN_USER:$ADMIN_USER" "$ADMIN_HOME/.ssh/authorized_keys"
chmod 0600 "$ADMIN_HOME/.ssh/authorized_keys"
CA_CONF=""
if [[ -n "$SSH_CA" ]]; then
  # Zertifikate der Portal-CA mit dem Principal "cramer" dürfen sich als $ADMIN_USER anmelden.
  echo "$SSH_CA" > /etc/ssh/cramer_user_ca.pub
  chmod 0644 /etc/ssh/cramer_user_ca.pub
  install -d -m 0755 /etc/ssh/auth_principals
  echo "$SSH_PRINCIPAL" > "/etc/ssh/auth_principals/$ADMIN_USER"
  chmod 0644 "/etc/ssh/auth_principals/$ADMIN_USER"
  CA_CONF="TrustedUserCAKeys /etc/ssh/cramer_user_ca.pub
AuthorizedPrincipalsFile /etc/ssh/auth_principals/%u"
elif [[ -f /etc/ssh/cramer_user_ca.pub ]]; then
  # Erneuter Lauf ohne --ssh-ca: bestehendes CA-Vertrauen behalten
  CA_CONF="TrustedUserCAKeys /etc/ssh/cramer_user_ca.pub
AuthorizedPrincipalsFile /etc/ssh/auth_principals/%u"
fi
cat > /etc/ssh/sshd_config.d/10-cramer-hardening.conf <<EOF
# Verwaltet von setup-router.sh
$CA_CONF
PermitRootLogin no
PasswordAuthentication no
KbdInteractiveAuthentication no
PubkeyAuthentication yes
AuthenticationMethods publickey
AllowUsers $ADMIN_USER
MaxAuthTries 3
LoginGraceTime 30
X11Forwarding no
AllowTcpForwarding no
AllowAgentForwarding no
PermitTunnel no
ClientAliveInterval 300
ClientAliveCountMax 2
Banner /etc/issue.net
EOF
cat > /etc/issue.net <<'EOF'
Systemhaus Cramer - NetBird Routing-Peer. Zugriff nur fuer autorisierte Administratoren.
Alle Anmeldungen werden protokolliert.
EOF
cp /etc/issue.net /etc/issue
install -d -m 0755 /run/sshd   # fehlt auf frischen Systemen mit Socket-Aktivierung (Ubuntu 24.04+)
sshd -t
systemctl restart ssh.socket 2>/dev/null || true
systemctl restart ssh 2>/dev/null || systemctl restart sshd 2>/dev/null || true
if [[ ! -s "$ADMIN_HOME/.ssh/authorized_keys" && ! -f /etc/ssh/cramer_user_ca.pub ]]; then
  warn "Weder SSH-CA noch SSH-Schlüssel hinterlegt – SSH-Anmeldung ist damit nicht möglich (nur Konsole)."
fi

# --- 6. Automatische Updates -------------------------------------------------------------------
step "Automatische Updates einrichten"
cat > /etc/apt/apt.conf.d/20auto-upgrades <<'EOF'
APT::Periodic::Update-Package-Lists "1";
APT::Periodic::Download-Upgradeable-Packages "1";
APT::Periodic::Unattended-Upgrade "1";
APT::Periodic::AutocleanInterval "7";
EOF
cat > /etc/apt/apt.conf.d/52cramer-unattended <<'EOF'
// Verwaltet von setup-router.sh
Unattended-Upgrade::Origins-Pattern {
        "origin=${distro_id},archive=${distro_codename}";
        "origin=${distro_id},archive=${distro_codename}-security";
        "origin=${distro_id},archive=${distro_codename}-updates";
        "site=pkgs.netbird.io";
};
Unattended-Upgrade::Remove-Unused-Dependencies "true";
Unattended-Upgrade::Automatic-Reboot "true";
Unattended-Upgrade::Automatic-Reboot-Time "03:30";
EOF
sed -i "s/^#\?\$nrconf{restart}.*/\$nrconf{restart} = 'a';/" /etc/needrestart/needrestart.conf 2>/dev/null || true
systemctl enable --now unattended-upgrades >/dev/null

# --- 7. Kernel und Netz ------------------------------------------------------------------------
step "Kernel- und Netzwerkparameter härten"
cat > /etc/sysctl.d/60-cramer-hardening.conf <<'EOF'
# Verwaltet von setup-router.sh. Forwarding schaltet NetBird selbst ein.
net.ipv4.conf.all.rp_filter = 2
net.ipv4.conf.default.rp_filter = 2
net.ipv4.conf.all.accept_redirects = 0
net.ipv4.conf.default.accept_redirects = 0
net.ipv6.conf.all.accept_redirects = 0
net.ipv6.conf.default.accept_redirects = 0
net.ipv4.conf.all.secure_redirects = 0
net.ipv4.conf.default.secure_redirects = 0
net.ipv4.conf.all.send_redirects = 0
net.ipv4.conf.default.send_redirects = 0
net.ipv4.conf.all.accept_source_route = 0
net.ipv4.conf.default.accept_source_route = 0
net.ipv6.conf.all.accept_source_route = 0
net.ipv6.conf.default.accept_source_route = 0
net.ipv4.conf.all.log_martians = 1
net.ipv4.conf.default.log_martians = 1
net.ipv4.icmp_echo_ignore_broadcasts = 1
net.ipv4.icmp_ignore_bogus_error_responses = 1
net.ipv4.tcp_syncookies = 1
net.ipv6.conf.all.accept_ra = 0
net.ipv6.conf.default.accept_ra = 0
kernel.kptr_restrict = 2
kernel.dmesg_restrict = 1
kernel.unprivileged_bpf_disabled = 1
net.core.bpf_jit_harden = 2
kernel.yama.ptrace_scope = 1
kernel.randomize_va_space = 2
fs.protected_hardlinks = 1
fs.protected_symlinks = 1
fs.protected_fifos = 2
fs.protected_regular = 2
fs.suid_dumpable = 0
EOF
sysctl --system >/dev/null

cat > /etc/modprobe.d/cramer-hardening.conf <<'EOF'
# Verwaltet von setup-router.sh: selten genutzte Dateisysteme/Protokolle und USB-Speicher aus
install cramfs /bin/false
install freevxfs /bin/false
install hfs /bin/false
install hfsplus /bin/false
install jffs2 /bin/false
install udf /bin/false
install usb-storage /bin/false
install dccp /bin/false
install sctp /bin/false
install rds /bin/false
install tipc /bin/false
EOF

# --- 8. Konten, Protokolle, Audit --------------------------------------------------------------
step "Konten, Protokollierung und Audit"
passwd -l root >/dev/null
sed -i 's/^#\?\s*minlen.*/minlen = 14/' /etc/security/pwquality.conf
grep -q '^minclass' /etc/security/pwquality.conf || echo 'minclass = 3' >> /etc/security/pwquality.conf
chmod 0750 "$ADMIN_HOME"
install -d /etc/systemd/journald.conf.d
cat > /etc/systemd/journald.conf.d/60-cramer.conf <<'EOF'
[Journal]
Storage=persistent
SystemMaxUse=300M
EOF
systemctl restart systemd-journald
cat > /etc/audit/rules.d/60-cramer.rules <<'EOF'
# Verwaltet von setup-router.sh
-w /etc/passwd -p wa -k identity
-w /etc/group -p wa -k identity
-w /etc/shadow -p wa -k identity
-w /etc/sudoers -p wa -k sudoers
-w /etc/sudoers.d/ -p wa -k sudoers
-w /etc/ssh/ -p wa -k sshd
-w /etc/nftables.conf -p wa -k firewall
-w /etc/netbird/ -p wa -k netbird
-w /var/log/sudo.log -p wa -k sudo
-a always,exit -F arch=b64 -S init_module,finit_module,delete_module -k modules
-a always,exit -F arch=b64 -S adjtimex,settimeofday,clock_settime -k time-change
EOF
echo 'Defaults logfile=/var/log/sudo.log' > /etc/sudoers.d/60-cramer-log
chmod 0440 /etc/sudoers.d/60-cramer-log
visudo -cq
systemctl enable auditd >/dev/null
augenrules --load >/dev/null 2>&1 || systemctl restart auditd || true
systemctl enable --now apparmor >/dev/null 2>&1 || true

# --- 9. Mit NetBird verbinden ------------------------------------------------------------------
if [[ -n "$SETUP_KEY" ]]; then
  step "Mit NetBird verbinden"
  UP_ARGS=(up --management-url "$MANAGEMENT_URL" --setup-key "$SETUP_KEY")
  [[ -n "$NB_HOSTNAME" ]] && UP_ARGS+=(--hostname "$NB_HOSTNAME")
  netbird "${UP_ARGS[@]}"
else
  step "NetBird-Verbindung unverändert (kein --setup-key angegeben)"
fi

sleep 3
echo
netbird status 2>/dev/null | sed -n '1,12p' || true
echo
if netbird status 2>/dev/null | grep -q "Management: Connected"; then
  printf '\033[1;32mFertig: Der Routing-Peer ist mit NetBird verbunden.\033[0m\n'
  echo "Im Zugriffsportal auf der Kundenseite sollte der Rechner jetzt als online erscheinen."
else
  warn "NetBird meldet noch keine Verbindung. Prüfen: ausgehend TCP 443 und UDP 3478 zu"
  warn "$(echo "$MANAGEMENT_URL" | sed -E 's#https://##; s#/.*##') erlaubt, ohne TLS-Inspection? Log: journalctl -u netbird"
fi
echo "Protokoll dieser Einrichtung: $LOG"
if [[ -f /var/run/reboot-required ]]; then
  printf '\033[1;33mNeustart empfohlen (neuer Kernel bzw. Updates): sudo reboot\033[0m\n'
  echo "NetBird startet danach automatisch. Ohne manuellen Neustart erfolgt er nachts um 03:30."
fi
