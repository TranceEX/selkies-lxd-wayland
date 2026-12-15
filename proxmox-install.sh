#!/usr/bin/env bash
set -Eeuo pipefail

# Interactive Proxmox VE host installer for selkies-lxd-wayland.
# Creates a Debian 13 LXC, maps the selected host GPU, then runs setup.sh.

REPO_URL="${REPO_URL:-https://github.com/TranceEX/selkies-lxd-wayland.git}"
REPO_DIR="${REPO_DIR:-selkies-lxd-wayland}"

log() { printf '[proxmox] %s\n' "$*"; }
die() { printf '[ERROR] %s\n' "$*" >&2; exit 1; }
ask() { local prompt="$1" def="$2" value; read -r -p "$prompt [$def]: " value || true; printf '%s' "${value:-$def}"; }
select_item() {
  local prompt="$1" default="$2"; shift 2
  local -a options=("$@")
  local i answer
  for i in "${!options[@]}"; do printf '  %d) %s\n' "$((i+1))" "${options[$i]}" >&2; done
  while :; do
    read -r -p "$prompt [$default]: " answer || answer="$default"
    answer="${answer:-$default}"
    [[ "$answer" =~ ^[0-9]+$ ]] && (( answer >= 1 && answer <= ${#options[@]} )) && { printf '%s' "${options[$((answer-1))]}"; return; }
    printf 'Choose a number from 1 to %d.\n' "${#options[@]}" >&2
  done
}
ask_number() {
  local prompt="$1" def="$2" min="$3" max="$4" value
  while :; do
    value="$(ask "$prompt" "$def")"
    [[ "$value" =~ ^[0-9]+$ ]] && (( value >= min && value <= max )) && { printf '%s' "$value"; return; }
    printf 'Enter a number from %s to %s.\n' "$min" "$max" >&2
  done
}

[[ $EUID -eq 0 ]] || die 'Run this script as root on the Proxmox host.'
command -v pct >/dev/null 2>&1 || die 'pct was not found. This does not appear to be a Proxmox VE host.'
command -v pveam >/dev/null 2>&1 || die 'pveam was not found.'
[[ "$REPO_DIR" =~ ^[A-Za-z0-9._-]+$ ]] || die 'REPO_DIR may contain only letters, numbers, dots, underscores, and hyphens.'

printf '\nSelkies LXC for Proxmox VE\n===========================\n'
NEXT_ID="$(pvesh get /cluster/nextid 2>/dev/null || true)"
[[ "$NEXT_ID" =~ ^[0-9]+$ ]] || NEXT_ID=200
while :; do
  CTID="$(ask 'New container ID' "$NEXT_ID")"
  [[ "$CTID" =~ ^[0-9]+$ ]] || { echo 'The ID must be numeric.' >&2; continue; }
  pct config "$CTID" >/dev/null 2>&1 && { echo "ID $CTID is already in use." >&2; continue; }
  break
done
HOSTNAME="$(ask 'Container hostname' 'selkies')"
[[ "$HOSTNAME" =~ ^[a-zA-Z0-9][a-zA-Z0-9.-]{0,62}$ ]] || die 'Invalid hostname.'
CT_USER="$(ask 'Installer username inside the container' 'piotrek')"
[[ "$CT_USER" =~ ^[a-z_][a-z0-9_-]*\$?$ ]] || die 'Invalid username.'
DESKTOP_CHOICE="$(select_item 'Desktop environment' 1 KDE XFCE Sway 'Pelorus (Selkies Desktop, full window geometry)')"
case "$DESKTOP_CHOICE" in
  KDE|XFCE|Sway) DESKTOP="${DESKTOP_CHOICE,,}" ;;
  'Pelorus (Selkies Desktop, full window geometry)') DESKTOP=pelorus ;;
esac
case "$DESKTOP" in
  pelorus) DESKTOP_LABEL='Selkies Desktop / Pelorus (full window geometry)' ;;
  *) DESKTOP_LABEL="$DESKTOP" ;;
esac

CPU_COUNT="$(nproc 2>/dev/null || echo 4)"
(( CPU_COUNT > 4 )) && CPU_COUNT=4
RAM_TOTAL_MB="$(awk '/MemTotal/ {printf "%d", $2/1024}' /proc/meminfo)"
RAM_DEFAULT=$((RAM_TOTAL_MB / 2)); (( RAM_DEFAULT > 8192 )) && RAM_DEFAULT=8192; (( RAM_DEFAULT < 2048 )) && RAM_DEFAULT=2048
VCPU="$(ask_number 'Liczba vCPU' "$CPU_COUNT" 1 "$(nproc 2>/dev/null || echo 64)")"
RAM_MB="$(ask_number 'Memory in MiB' "$RAM_DEFAULT" 1024 "$((RAM_TOTAL_MB > 1024 ? RAM_TOTAL_MB : 1024))")"
DISK_GB="$(ask_number 'Disk size in GiB' 32 8 4096)"

mapfile -t BRIDGES < <(ip -o link show | awk -F': ' '$2 ~ /^vmbr[0-9]+$/ {sub(/@.*/,"",$2); print $2}')
((${#BRIDGES[@]})) || die 'No vmbr* bridges were found. Configure a bridge in Proxmox VE and run this script again.'
BRIDGE="$(select_item 'Proxmox network bridge' 1 "${BRIDGES[@]}")"
IP_MODE="$(select_item 'IP address: 1) DHCP  2) Static' 1 DHCP Static)"
if [[ "$IP_MODE" == 'Static' ]]; then
  IP_CIDR="$(ask 'IPv4 address/CIDR (for example 192.168.1.50/24)' '')"
  GATEWAY="$(ask 'IPv4 gateway' '')"
  [[ "$IP_CIDR" =~ ^[0-9.]+/[0-9]+$ && "$GATEWAY" =~ ^[0-9.]+$ ]] || die 'Invalid IP address or gateway.'
  NET0="name=eth0,bridge=$BRIDGE,ip=$IP_CIDR,gw=$GATEWAY,ip6=auto,firewall=1"
else
  NET0="name=eth0,bridge=$BRIDGE,ip=dhcp,ip6=auto,firewall=1"
fi

TEMPLATE_STATUS="$(pvesm status --content vztmpl 2>&1)" \
  || die "Could not query storage with template (vztmpl) support: $TEMPLATE_STATUS"
ROOTDIR_STATUS="$(pvesm status --content rootdir 2>&1)" \
  || die "Could not query storage with container (rootdir) support: $ROOTDIR_STATUS"
IMAGE_STATUS="$(pvesm status --content images 2>&1)" \
  || die "Could not query storage with image (images) support: $IMAGE_STATUS"
mapfile -t TEMPLATE_STORES < <(awk 'NR > 1 && NF {print $1}' <<< "$TEMPLATE_STATUS")
mapfile -t ROOTDIR_STORES < <(awk 'NR > 1 && NF {print $1}' <<< "$ROOTDIR_STATUS")
mapfile -t IMAGE_STORES < <(awk 'NR > 1 && NF {print $1}' <<< "$IMAGE_STATUS")
mapfile -t ROOT_STORES < <(printf '%s\n' "${ROOTDIR_STORES[@]}" "${IMAGE_STORES[@]}" | awk 'NF && !seen[$0]++')
((${#TEMPLATE_STORES[@]})) || die 'No storage with template (vztmpl) support was found.'
((${#ROOT_STORES[@]})) || die 'No storage with rootdir/images support was found.'
TEMPLATE_STORE="$(select_item 'Template storage' 1 "${TEMPLATE_STORES[@]}")"
ROOT_STORE="$(select_item 'Container disk storage' 1 "${ROOT_STORES[@]}")"

HOST_ARCH="$(dpkg --print-architecture 2>/dev/null)" \
  || die 'Could not determine the Proxmox host architecture with dpkg.'
mapfile -t TEMPLATES < <(pveam available --section system 2>/dev/null \
  | awk -v arch="$HOST_ARCH" '$2 ~ /^debian-13-standard_/ && $2 ~ ("_" arch "\\.tar\\.") {print $2}' \
  | sort -V)
((${#TEMPLATES[@]})) || die "Could not find a Debian 13 template for host architecture '$HOST_ARCH'. Check the host Internet connection and available templates."
TEMPLATE="${TEMPLATES[-1]}"
TEMPLATE_PATH="$(pvesm path "$TEMPLATE_STORE:vztmpl/$TEMPLATE" 2>/dev/null || true)"
if [[ -z "$TEMPLATE_PATH" || ! -f "$TEMPLATE_PATH" ]]; then
  log "Downloading template $TEMPLATE to storage $TEMPLATE_STORE..."
  pveam download "$TEMPLATE_STORE" "$TEMPLATE"
fi

GPU="$(select_item 'GPU: 1) bez GPU  2) Intel  3) NVIDIA' 1 none Intel NVIDIA)"
declare -a GPU_NODES=()
VIDEO_GID=44
RENDER_GID=104
if [[ "$GPU" == Intel || "$GPU" == NVIDIA ]]; then
  [[ "$GPU" != Intel || -d /dev/dri ]] || die 'Intel was selected, but /dev/dri is missing. Install the host driver and expose the GPU on the host.'
  if [[ "$GPU" == Intel ]]; then VENDOR=0x8086; else VENDOR=0x10de; fi
  for node in /dev/dri/card* /dev/dri/renderD*; do
    [[ -c "$node" ]] || continue
    sys="/sys/class/drm/$(basename "$node")/device/vendor"
    [[ -r "$sys" ]] && [[ "$(cat "$sys")" == "$VENDOR" ]] && GPU_NODES+=("$node")
  done
  [[ "$GPU" != NVIDIA ]] || for node in /dev/nvidia*; do [[ -c "$node" ]] && GPU_NODES+=("$node"); done
  ((${#GPU_NODES[@]})) || die "No $GPU GPU devices were found."
fi

printf '\nSummary: CT %s (%s), desktop %s, %s vCPU, %s MiB RAM, %s GiB disk, network %s, GPU %s\n' "$CTID" "$HOSTNAME" "$DESKTOP_LABEL" "$VCPU" "$RAM_MB" "$DISK_GB" "$BRIDGE" "$GPU"
CONFIRM=''
read -r -p 'Create the container and start the installation? [y/N] ' CONFIRM || true
[[ "$CONFIRM" =~ ^[yY]$ ]] || die 'Cancelled.'

log "Creating container $CTID..."
pct create "$CTID" "$TEMPLATE_STORE:vztmpl/$TEMPLATE" \
  --arch "$HOST_ARCH" --hostname "$HOSTNAME" --ostype debian --unprivileged 1 \
  --features nesting=1,keyctl=1 --cores "$VCPU" --memory "$RAM_MB" --swap 1024 \
  --rootfs "$ROOT_STORE:$DISK_GB" --net0 "$NET0" --onboot 1

if ((${#GPU_NODES[@]})); then
  pct start "$CTID"
  for _ in {1..60}; do pct exec "$CTID" -- true >/dev/null 2>&1 && break; sleep 1; done
  pct exec "$CTID" -- groupadd -f --system video
  pct exec "$CTID" -- groupadd -f --system render
  VIDEO_GID="$(pct exec "$CTID" -- getent group video | cut -d: -f3)"
  RENDER_GID="$(pct exec "$CTID" -- getent group render | cut -d: -f3)"
  n=0
  for node in "${GPU_NODES[@]}"; do
    case "$node" in
      */renderD*) gid="$RENDER_GID" ;;
      */card*|/dev/nvidia*) gid="$VIDEO_GID" ;;
      *) gid=0 ;;
    esac
    pct set "$CTID" "--dev$n" "$node,gid=$gid,mode=0660"
    n=$((n+1))
  done
  pct stop "$CTID"
fi

log 'Starting the container and preparing the user...'
pct start "$CTID"
for _ in {1..90}; do
  pct exec "$CTID" -- systemctl is-system-running >/dev/null 2>&1 && break
  sleep 1
done
pct exec "$CTID" -- apt-get update -qq
pct exec "$CTID" -- env DEBIAN_FRONTEND=noninteractive apt-get install -yq sudo git dbus-user-session systemd-container tmux
pct exec "$CTID" -- groupadd -f audio
pct exec "$CTID" -- groupadd -f video
pct exec "$CTID" -- groupadd -f render
USER_PASSWORD=''
pct exec "$CTID" -- useradd -m -s /bin/bash -G sudo,audio,video,render "$CT_USER"
read -r -s -p "Password for user $CT_USER: " USER_PASSWORD || true
printf '\n' >&2
[[ -n "$USER_PASSWORD" ]] || die 'The password cannot be empty.'
printf '%s:%s\n' "$CT_USER" "$USER_PASSWORD" | pct exec "$CTID" -- chpasswd
unset USER_PASSWORD
pct exec "$CTID" -- loginctl enable-linger "$CT_USER"
UID_CT="$(pct exec "$CTID" -- id -u "$CT_USER")"
pct exec "$CTID" -- systemctl start "user@${UID_CT}.service" || true
CLONE_CMD="git clone $(printf '%q' "$REPO_URL") \"\$HOME/$REPO_DIR\""
pct exec "$CTID" -- runuser -l "$CT_USER" -c "$CLONE_CMD"

log 'Starting the Selkies installer in tmux inside the container.'
INSTALL_CMD="cd \"\$HOME/$REPO_DIR\"; export DESKTOP_ENV=$DESKTOP INSTALL_CHROME=no KEEP_SELKIES_IMAGE=1; bash setup.sh $DESKTOP --no-chrome; status=\$?; echo; echo \"Installer exited with status \$status\"; read -r -p 'Press Enter to close this session'; exit \$status"
pct exec "$CTID" -- runuser -l "$CT_USER" -c "tmux kill-session -t selkies-install 2>/dev/null || true; tmux new-session -d -s selkies-install bash -lc $(printf '%q' "$INSTALL_CMD")"

printf '\nInstallation started in CT %s.\n' "$CTID"
printf 'Console: pct enter %s\n' "$CTID"
printf 'GPU configuration: pct config %s\n' "$CTID"
printf 'Selkies UI: https://<container-IP>:3001/\n'
printf '\nAttaching to the installer session in CT %s...\n' "$CTID"
pct exec "$CTID" -- runuser -l "$CT_USER" -c "tmux attach -t selkies-install"
