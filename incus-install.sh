#!/usr/bin/env bash
set -Eeuo pipefail

# Interactive Incus host installer for selkies-lxd-wayland.
# Creates a Debian 13 system container, adds the selected GPU, then runs setup.sh.

REPO_URL="${REPO_URL:-https://github.com/TranceEX/selkies-lxd-wayland.git}"
REPO_DIR="${REPO_DIR:-selkies-lxd-wayland}"

log() { printf '[incus] %s\n' "$*"; }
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
wait_for_system_bus() {
  local attempt
  log "Waiting for the system D-Bus in instance $INSTANCE..."
  for attempt in {1..90}; do
    if incus exec "$INSTANCE" -- loginctl list-users --no-legend >/dev/null 2>&1; then
      log "The system D-Bus is ready in instance $INSTANCE."
      return 0
    fi
    sleep 1
  done
  die "Timed out waiting for the system D-Bus in instance '$INSTANCE'. Check systemd, dbus, and systemd-logind inside the instance."
}

[[ $EUID -eq 0 ]] || die 'Run this script as root or as a user with administrative access to Incus.'
command -v incus >/dev/null 2>&1 || die 'The incus client was not found. Install and initialize Incus on the host first.'
incus info >/dev/null 2>&1 || die 'Cannot access the Incus server. Run as root or add the user to the incus-admin group.'
[[ "$REPO_DIR" =~ ^[A-Za-z0-9._-]+$ ]] || die 'REPO_DIR may contain only letters, numbers, dots, underscores, and hyphens.'

printf '\nSelkies system container for Incus\n===================================\n'
DEFAULT_NAME='selkies'
while :; do
  INSTANCE="$(ask 'Incus instance name' "$DEFAULT_NAME")"
  [[ "$INSTANCE" =~ ^[a-zA-Z0-9][a-zA-Z0-9.-]{0,62}$ ]] || { echo 'Invalid instance name.' >&2; continue; }
  incus info "$INSTANCE" >/dev/null 2>&1 && { echo "Instance $INSTANCE already exists." >&2; continue; }
  break
done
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

CPU_COUNT="$(nproc 2>/dev/null || echo 4)"; (( CPU_COUNT > 4 )) && CPU_COUNT=4
RAM_TOTAL_MB="$(awk '/MemTotal/ {printf "%d", $2/1024}' /proc/meminfo)"
RAM_DEFAULT=$((RAM_TOTAL_MB / 2)); (( RAM_DEFAULT > 8192 )) && RAM_DEFAULT=8192; (( RAM_DEFAULT < 2048 )) && RAM_DEFAULT=2048
VCPU="$(ask_number 'Liczba vCPU' "$CPU_COUNT" 1 "$(nproc 2>/dev/null || echo 64)")"
RAM_MB="$(ask_number 'Memory in MiB' "$RAM_DEFAULT" 1024 "$((RAM_TOTAL_MB > 1024 ? RAM_TOTAL_MB : 1024))")"
DISK_GB="$(ask_number 'Disk size in GiB' 32 8 4096)"

# Incus managed bridges and Linux bridges are both valid parents for a bridged NIC.
declare -A NETWORK_KIND=()
while IFS=',' read -r net type _; do
  net="${net//\"/}"; type="${type//\"/}"
  [[ -n "$net" && "$type" == bridge ]] && NETWORK_KIND["$net"]=managed
done < <(incus network list --format csv,noheader -c nt 2>/dev/null || true)
while IFS= read -r net; do [[ -n "$net" ]] && NETWORK_KIND["$net"]=host; done < <(ip -o link show | awk -F': ' '$2 ~ /^(br|vmbr)[0-9]*$/ {sub(/@.*/,"",$2); print $2}')
mapfile -t NETWORKS < <(printf '%s\n' "${!NETWORK_KIND[@]}" | sed '/^$/d' | sort)
((${#NETWORKS[@]})) || die 'No Incus or host bridge networks were found. Configure a bridge and run this script again.'
NETWORK="$(select_item 'Container bridge network' 1 "${NETWORKS[@]}")"

GPU="$(select_item 'GPU: 1) bez GPU  2) Intel  3) NVIDIA' 1 none Intel NVIDIA)"
if [[ "$GPU" == Intel || "$GPU" == NVIDIA ]]; then
  [[ "$GPU" != Intel || -d /dev/dri ]] || die 'Intel was selected, but /dev/dri is missing. Install the host driver and expose the GPU on the host.'
  [[ "$GPU" == Intel ]] && VENDOR=0x8086 || VENDOR=0x10de
  FOUND_GPU=0
  for node in /dev/dri/card* /dev/dri/renderD*; do
    [[ -c "$node" ]] || continue
    sys="/sys/class/drm/$(basename "$node")/device/vendor"
    [[ -r "$sys" && "$(cat "$sys")" == "$VENDOR" ]] && FOUND_GPU=1
  done
  if [[ "$GPU" == NVIDIA ]]; then for node in /dev/nvidia*; do [[ -c "$node" ]] && FOUND_GPU=1; done; fi
  [[ "$FOUND_GPU" == 1 ]] || die "No $GPU GPU devices were found on the host."
fi

printf '\nSummary: instance %s, desktop %s, %s vCPU, %s MiB RAM, %s GiB disk, network %s, GPU %s\n' "$INSTANCE" "$DESKTOP_LABEL" "$VCPU" "$RAM_MB" "$DISK_GB" "$NETWORK" "$GPU"
CONFIRM=''
read -r -p 'Create the instance and start the installation? [y/N] ' CONFIRM || true
[[ "$CONFIRM" =~ ^[yY]$ ]] || die 'Cancelled.'

log 'Launching Debian 13...'
incus launch images:debian/13 "$INSTANCE" \
  --config "limits.cpu=$VCPU" \
  --config "limits.memory=${RAM_MB}MiB" \
  --config security.nesting=true \
  --config boot.autostart=true
wait_for_system_bus

incus exec "$INSTANCE" -- apt-get update -qq
incus exec "$INSTANCE" -- env DEBIAN_FRONTEND=noninteractive apt-get install -yq sudo git dbus-user-session systemd-container tmux

incus config device override "$INSTANCE" root || die 'The Incus default profile must provide a root disk device.'
incus config device set "$INSTANCE" root size "${DISK_GB}GiB"

incus config device override "$INSTANCE" eth0 || die 'The Incus default profile must provide an eth0 network device.'
if [[ "${NETWORK_KIND[$NETWORK]}" == managed ]]; then
  incus config device unset "$INSTANCE" eth0 parent 2>/dev/null || true
  incus config device unset "$INSTANCE" eth0 nictype 2>/dev/null || true
  incus config device set "$INSTANCE" eth0 network "$NETWORK"
else
  incus config device unset "$INSTANCE" eth0 network 2>/dev/null || true
  incus config device set "$INSTANCE" eth0 nictype bridged
  incus config device set "$INSTANCE" eth0 parent "$NETWORK"
fi

incus exec "$INSTANCE" -- groupadd -r -f audio
incus exec "$INSTANCE" -- groupadd -r -f video
incus exec "$INSTANCE" -- groupadd -r -f render
USER_PASSWORD=''
incus exec "$INSTANCE" -- useradd -m -s /bin/bash -G sudo,audio,video,render "$CT_USER"
read -r -s -p "Password for user $CT_USER: " USER_PASSWORD || true
printf '\n' >&2
[[ -n "$USER_PASSWORD" ]] || die 'The password cannot be empty.'
printf '%s:%s\n' "$CT_USER" "$USER_PASSWORD" | incus exec "$INSTANCE" -- chpasswd
unset USER_PASSWORD

VIDEO_GID="$(incus exec "$INSTANCE" -- getent group video | cut -d: -f3)"
RENDER_GID="$(incus exec "$INSTANCE" -- getent group render | cut -d: -f3)"
if [[ "$GPU" == Intel || "$GPU" == NVIDIA ]]; then
  incus stop "$INSTANCE"
  case "$GPU" in
    Intel) incus config device add "$INSTANCE" gpu-intel gpu vendorid=8086 gid="$RENDER_GID" mode=0660 ;;
    NVIDIA)
      incus config device add "$INSTANCE" gpu-nvidia gpu vendorid=10de gid="$RENDER_GID" mode=0660
      incus config set "$INSTANCE" nvidia.runtime=true
      incus config set "$INSTANCE" nvidia.driver.capabilities=all
      ;;
  esac
  incus start "$INSTANCE"
  wait_for_system_bus
fi

log 'Preparing the systemd user session...'
incus exec "$INSTANCE" -- loginctl enable-linger "$CT_USER"
UID_CT="$(incus exec "$INSTANCE" -- id -u "$CT_USER")"
incus exec "$INSTANCE" -- systemctl start "user@${UID_CT}.service" || true
CLONE_CMD="git clone $(printf '%q' "$REPO_URL") \"\$HOME/$REPO_DIR\""
incus exec "$INSTANCE" -- runuser -l "$CT_USER" -c "$CLONE_CMD"

log 'Starting the Selkies installer in tmux inside the instance.'
INSTALL_CMD="cd \"\$HOME/$REPO_DIR\"; export DESKTOP_ENV=$DESKTOP INSTALL_CHROME=no KEEP_SELKIES_IMAGE=1; bash setup.sh $DESKTOP --no-chrome; status=\$?; echo; echo \"Installer exited with status \$status\"; read -r -p 'Press Enter to close this session'; exit \$status"
incus exec "$INSTANCE" -- runuser -l "$CT_USER" -c "tmux kill-session -t selkies-install 2>/dev/null || true; tmux new-session -d -s selkies-install bash -lc $(printf '%q' "$INSTALL_CMD")"

printf '\nAttaching to the installer session in instance %s...\n' "$INSTANCE"
incus exec "$INSTANCE" -- runuser -l "$CT_USER" -c 'tmux attach -t selkies-install'
printf '\nInstallation session closed for instance %s.\n' "$INSTANCE"
printf 'Console: incus console %s\n' "$INSTANCE"
printf 'Instance details: incus list %s\n' "$INSTANCE"
printf 'Selkies UI: https://<container-IP>:3001/\n'
