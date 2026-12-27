#!/bin/bash
set -eo pipefail

# ==============================================================================
# Selkies (Wayland) + Pelorus - installer for LXC/LXD/Proxmox
#
# Supported operating systems:
#   - Debian 13 (Trixie)
#   - Ubuntu 26.04 LTS (Resolute Raccoon)
#
# Usage:
#   bash setup.sh [kde|xfce|sway|pelorus] [--with-chrome|--no-chrome] [--selkies-only] [--packages-only] [--services-only] [--fix-session] [--no-cleanup]
#
#   --with-chrome    installs Google Chrome via install-chrome.sh (x86_64 only)
#   --no-chrome      skips Google Chrome installation without prompting
#   --selkies-only   installs Selkies only, skipping desktop environment packages
#                    (use when KDE, XFCE, or Sway is already installed)
#   --packages-only  installs only system packages and dependencies, then exits
#   --services-only  skips package installation; only configures the
#                    systemd --user services (useful after a failed install)
#   --fix-session    only repairs/checks the systemd user session, then exits
#   --no-cleanup     skips automatic removal of previous Selkies components during update
#
# Variables:
#   DESKTOP_ENV=kde|xfce|sway|pelorus   INSTALL_CHROME=yes|no   SELKIES_ONLY=0|1   PACKAGES_ONLY=0|1
#   SERVICES_ONLY=0|1           SKIP_CLEANUP=0|1        PASSWORD=...       SETUP_USER=<user> (when running as root)
# ==============================================================================

# The script must run from its own directory (it copies files via relative paths)
SCRIPT_DIR="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
cd "$SCRIPT_DIR"
INSTALL_LOG="/tmp/selkies-lxd-wayland-install.log"

log()  { echo "[setup] $*"; }
warn() { echo "[WARN] $*" >&2; }
die()  { echo "[ERROR] $*" >&2; exit 1; }

# ---------- Argument parsing ----------
PACKAGES_ONLY="${PACKAGES_ONLY:-0}"
SERVICES_ONLY="${SERVICES_ONLY:-0}"
SELKIES_ONLY="${SELKIES_ONLY:-0}"
SKIP_CLEANUP="${SKIP_CLEANUP:-0}"
FIX_SESSION_ONLY=0
ORIG_ARGS=("$@")
for arg in "$@"; do
  case "$arg" in
    --packages-only|--package-only) PACKAGES_ONLY=1 ;;
    --services-only) SERVICES_ONLY=1 ;;
    --selkies-only|--no-desktop|--skip-de) SELKIES_ONLY=1 ;;
    --no-cleanup)    SKIP_CLEANUP=1 ;;
    --fix-session)   FIX_SESSION_ONLY=1 ;;
    --with-chrome)   INSTALL_CHROME="yes" ;;
    --no-chrome)     INSTALL_CHROME="no" ;;
    kde|KDE|xfce|XFCE|sway|SWAY|pelorus|PELORUS) DESKTOP_ENV="${arg,,}" ;;
    *) echo "Unknown argument: $arg" >&2; exit 1 ;;
  esac
done

if [ "$PACKAGES_ONLY" = "1" ] && [ "$SERVICES_ONLY" = "1" ]; then
  die "Cannot specify both --packages-only and --services-only."
fi

# ==============================================================================
# OS detection and validation
# Supported: Debian 13 (Trixie)  |  Ubuntu 26.04 LTS (Resolute Raccoon)
# ==============================================================================
detect_os() {
  if [ -f /etc/os-release ]; then
    . /etc/os-release
    OS_ID="${ID:-}"
    OS_VERSION_ID="${VERSION_ID:-}"
    OS_VERSION_CODENAME="${VERSION_CODENAME:-}"
    OS_PRETTY="${PRETTY_NAME:-unknown}"
  else
    die "/etc/os-release not found - cannot detect operating system."
  fi

  case "${OS_ID}" in
    debian)
      if [ "${OS_VERSION_ID}" = "13" ] || [ "${OS_VERSION_CODENAME}" = "trixie" ]; then
        DISTRO="debian"
        DISTRO_LABEL="Debian 13 (Trixie)"
        echo "[OK] Detected supported OS: ${DISTRO_LABEL}"
      else
        die "Unsupported Debian version: ${OS_PRETTY}
Supported versions:
  - Debian 13 (Trixie)
  - Ubuntu 26.04 LTS (Resolute Raccoon)"
      fi
      ;;
    ubuntu)
      if [ "${OS_VERSION_ID}" = "26.04" ] || [ "${OS_VERSION_CODENAME}" = "resolute" ]; then
        DISTRO="ubuntu"
        DISTRO_LABEL="Ubuntu 26.04 LTS (Resolute Raccoon)"
        echo "[OK] Detected supported OS: ${DISTRO_LABEL}"
      else
        die "Unsupported Ubuntu version: ${OS_PRETTY}
Supported versions:
  - Debian 13 (Trixie)
  - Ubuntu 26.04 LTS (Resolute Raccoon)"
      fi
      ;;
    *)
      die "Unsupported operating system: ${OS_PRETTY}
Supported systems:
  - Debian 13 (Trixie)
  - Ubuntu 26.04 LTS (Resolute Raccoon)"
      ;;
  esac

  export DISTRO DISTRO_LABEL
}

detect_os

# ==============================================================================
# systemd user session handling (fixes the pct enter / pct exec / su problem)
# ==============================================================================

# Started as root (e.g. `pct enter`): switch to a regular user via
# `runuser -l` (login shell) so that HOME, USER and $0 are correct.
reexec_as_user_if_root() {
  [ "$(id -u)" -eq 0 ] || return 0

  local target="${SETUP_USER:-}"
  if [ -z "$target" ]; then
    # If the system has exactly one regular user, use that one
    mapfile -t users < <(getent passwd | awk -F: '$3>=1000 && $3<60000 && $7 !~ /nologin|false/ {print $1}')
    if [ "${#users[@]}" -eq 1 ]; then
      target="${users[0]}"
      log "Running as root - using the only regular user: $target"
    else
      die "This script cannot run as root. Run it as a regular user with sudo, or specify:
         SETUP_USER=<username> bash setup.sh
       Available users: ${users[*]:-none (create one: adduser <name> && usermod -aG sudo <name>)}"
    fi
  fi
  id "$target" >/dev/null 2>&1 || die "User '$target' does not exist."

  # The user needs access to the scripts directory and the install log in /tmp
  chmod -R a+rX "$SCRIPT_DIR" 2>/dev/null || true
  if [ -e "$INSTALL_LOG" ]; then
    chown "$target" "$INSTALL_LOG" 2>/dev/null || rm -f "$INSTALL_LOG" 2>/dev/null || true
  fi

  local envs="" v
  for v in DESKTOP_ENV INSTALL_CHROME CHROME_EXTRA_FLAGS PASSWORD CUSTOM_PORT CUSTOM_HTTPS_PORT SUBFOLDER \
           DISABLE_IPV6 SELKIES_FILE_TRANSFERS SELKIES_FILE_DIALOGS SELKIES_VIDEO_LOSSLESS_STILL HARDEN_DESKTOP PELORUS SELKIES_PELORUS SELKIES_IMAGE KEEP_SELKIES_IMAGE SERVICES_ONLY PACKAGES_ONLY SELKIES_ONLY SKIP_CLEANUP \
           SELKIES_PORT SELKIES_HTTPS_PORT SELKIES_HTTPS_CERT SELKIES_HTTPS_KEY SELKIES_SUBFOLDER SELKIES_DEBUG \
           SELKIES_PUBLIC SELKIES_ADDR SELKIES_COMPUTER_USE_BIND SELKIES_COMPUTER_USE_TOKEN SELKIES_COMMAND_ENABLED \
           SELKIES_PELORUS_PROVIDER SELKIES_PELORUS_ENDPOINT SELKIES_PELORUS_MODEL SELKIES_PELORUS_API_KEY \
           TITLE SELKIES_UI_TITLE KWIN_COMPOSE; do
    [ -n "${!v:-}" ] && envs+=" $(printf '%s=%q' "$v" "${!v}")"
  done
  local args=""
  [ "${#ORIG_ARGS[@]}" -gt 0 ] && args="$(printf ' %q' "${ORIG_ARGS[@]}")"

  log "Switching to user '$target' (login shell)..."
  exec runuser -l "$target" -c "cd $(printf '%q' "$SCRIPT_DIR") && env${envs} bash setup.sh${args}"
}

# Is the systemd --user session usable?
user_session_ok() {
  systemctl --user show-environment >/dev/null 2>&1
}

# Repairs the user session: linger + user@UID.service + environment variables.
# $1 = "hard" -> fatal error on failure; "soft" -> warning only.
ensure_user_session() {
  local mode="${1:-hard}" uid
  uid="$(id -u)"

  # systemd must be PID 1
  if [ ! -d /run/systemd/system ]; then
    [ "$mode" = "hard" ] && die "systemd is not the init system (PID 1) in this container - user services will not work."
    warn "systemd is not the init system - skipping session check."
    return 1
  fi

  # Force correct variables (pct enter/su may leave e.g. root's XDG_RUNTIME_DIR)
  export XDG_RUNTIME_DIR="/run/user/${uid}"
  export DBUS_SESSION_BUS_ADDRESS="unix:path=${XDG_RUNTIME_DIR}/bus"

  if user_session_ok; then
    log "systemd --user session is working (XDG_RUNTIME_DIR=$XDG_RUNTIME_DIR)."
    sudo loginctl enable-linger "$USER" 2>/dev/null || true
    return 0
  fi

  log "No systemd --user session (typical for pct enter / pct exec / su). Repairing..."

  # 1. Linger: systemd keeps the user session alive without a login
  sudo loginctl enable-linger "$USER" 2>/dev/null || warn "loginctl enable-linger failed"

  # 2. Start user@UID.service (creates /run/user/UID and the systemd --user manager)
  sudo systemctl start "user@${uid}.service" 2>/dev/null || warn "systemctl start user@${uid}.service failed"

  # 3. Wait for the D-Bus socket
  local i
  for i in $(seq 1 30); do
    [ -S "${XDG_RUNTIME_DIR}/bus" ] && break
    sleep 0.5
  done

  # 4. If user@ started before dbus-user-session was installed, restart it (nothing runs in it yet)
  if [ ! -S "${XDG_RUNTIME_DIR}/bus" ]; then
    log "No D-Bus socket - restarting user@${uid}.service..."
    sudo systemctl restart "user@${uid}.service" 2>/dev/null || true
    for i in $(seq 1 30); do
      [ -S "${XDG_RUNTIME_DIR}/bus" ] && break
      sleep 0.5
    done
  fi

  if user_session_ok; then
    log "systemd --user session repaired."
    return 0
  fi

  cat >&2 <<EOF

[ERROR] Failed to start a systemd --user session for '$USER' (UID $uid).

Diagnostics:
  /run/user/$uid:   $(ls -ld "/run/user/$uid" 2>&1 | head -n1)
  user@$uid.service: $(systemctl is-active "user@${uid}.service" 2>&1)
  dbus-user-session: $(dpkg -s dbus-user-session 2>/dev/null | grep -m1 '^Status' || echo 'NOT INSTALLED')
  virtualization:   $(systemd-detect-virt 2>/dev/null || echo '?')

What to check:
  * On the Proxmox host:   pct set <CTID> --features nesting=1,keyctl=1  (then: pct reboot <CTID>)
  * Log in via SSH as '$USER' and run the script again.
  * Finish without reinstalling packages:   bash setup.sh --services-only
EOF
  [ "$mode" = "hard" ] && exit 1
  return 1
}

# ==============================================================================
# GPU detection helpers (NVIDIA / DRM render nodes)
# ==============================================================================
has_nvidia_drm_node() {
  local dev major_hex minor_hex major minor vendor sysdev
  for dev in /dev/dri/renderD*; do
    [ -e "$dev" ] || continue
    read -r major_hex minor_hex < <(stat -c '%t %T' "$dev" 2>/dev/null) || continue
    major=$((16#$major_hex))
    minor=$((16#$minor_hex))
    sysdev="/sys/dev/char/${major}:${minor}/device"
    vendor="$(cat "${sysdev}/vendor" 2>/dev/null || true)"
    [ "$vendor" = "0x10de" ] && return 0
  done
  return 1
}

has_nvidia_gpu() {
  [ -e /dev/nvidia0 ] || [ -e /dev/nvidiactl ] \
    || command -v nvidia-smi >/dev/null 2>&1 \
    || has_nvidia_drm_node
}

has_nvidia_devices() {
  local dev
  shopt -s nullglob
  for dev in /dev/nvidia*; do
    if [ -e "$dev" ]; then
      shopt -u nullglob
      return 0
    fi
  done
  shopt -u nullglob
  return 1
}

find_ldconfig() {
  local ldconfig_bin="" p
  ldconfig_bin="$(command -v ldconfig 2>/dev/null || true)"
  if [ -z "$ldconfig_bin" ]; then
    for p in /usr/sbin/ldconfig /sbin/ldconfig; do
      if [ -x "$p" ]; then
        ldconfig_bin="$p"
        break
      fi
    done
  fi
  printf '%s\n' "$ldconfig_bin"
}

has_nvidia_userspace() {
  if command -v nvidia-smi >/dev/null 2>&1 && nvidia-smi >/dev/null 2>&1; then
    return 0
  fi
  local ldconfig_bin
  ldconfig_bin="$(find_ldconfig)"
  if [ -n "$ldconfig_bin" ] && "$ldconfig_bin" -p 2>/dev/null | grep -q 'libEGL_nvidia\.so\.0'; then
    return 0
  fi
  return 1
}

nvidia_kernel_version() {
  grep -oE '[0-9]{3}\.[0-9]+(\.[0-9]+)?' /proc/driver/nvidia/version 2>/dev/null | head -n1 || true
}

nvidia_egl_library_path() {
  local ldconfig_bin path
  ldconfig_bin="$(find_ldconfig)"
  [ -n "$ldconfig_bin" ] || return 1
  path="$("$ldconfig_bin" -p 2>/dev/null | awk '/libEGL_nvidia\.so\.0/ {print $NF; exit}')"
  [ -n "$path" ] || return 1
  readlink -f "$path" 2>/dev/null
}

nvidia_egl_library_version() {
  local path name
  path="$(nvidia_egl_library_path)" || return 1
  name="$(basename "$path")"
  [[ "$name" =~ ([0-9]{3}\.[0-9]+(\.[0-9]+)?)$ ]] || return 1
  printf '%s\n' "${BASH_REMATCH[1]}"
}

has_nvidia_egl_userspace() {
  local library kernel_version userspace_version
  library="$(nvidia_egl_library_path)" || return 1
  [ -f "$library" ] || return 1
  [ -f /usr/share/glvnd/egl_vendor.d/10_nvidia.json ] \
    || [ -f /etc/glvnd/egl_vendor.d/10_nvidia.json ] || return 1

  kernel_version="$(nvidia_kernel_version)"
  if [ -n "$kernel_version" ]; then
    userspace_version="$(nvidia_egl_library_version)" || return 1
    [ "$kernel_version" = "$userspace_version" ] || return 1
  fi
  return 0
}

has_usable_render_node() {
  local dev major_hex minor_hex major minor vendor sysdev
  for dev in /dev/dri/renderD*; do
    [ -e "$dev" ] || continue
    read -r major_hex minor_hex < <(stat -c '%t %T' "$dev" 2>/dev/null) || continue
    major=$((16#$major_hex))
    minor=$((16#$minor_hex))
    sysdev="/sys/dev/char/${major}:${minor}/device"
    vendor="$(cat "${sysdev}/vendor" 2>/dev/null || true)"
    if [ "$vendor" = "0x10de" ]; then
      has_nvidia_egl_userspace && return 0
    elif [[ "$vendor" =~ ^0x[[:xdigit:]]+$ ]]; then
      return 0
    fi
  done
  return 1
}

has_working_gpu() {
  (has_nvidia_devices && has_nvidia_egl_userspace) || has_usable_render_node
}

# ==============================================================================
# Main
# ==============================================================================
reexec_as_user_if_root
: "${USER:=$(id -un)}"
export USER

# Make sure sudo works up front (avoids surprises midway through the installation)
command -v sudo >/dev/null 2>&1 || die "'sudo' not found. As root: apt install sudo && usermod -aG sudo $USER"
if ! sudo -v; then
  die "User '$USER' does not have sudo privileges."
fi

# Selkies reads the default snakeoil private key as this user's systemd service.
ensure_ssl_cert_group_membership() {
  sudo groupadd --system --force ssl-cert
  sudo usermod -aG ssl-cert "$USER"
  if id -nG "$USER" | tr ' ' '\n' | grep -Fxq ssl-cert; then
    log "User '$USER' belongs to the ssl-cert group."
  else
    die "Failed to add user '$USER' to the ssl-cert group."
  fi
}

# Set up full installation logging to /tmp/selkies-lxd-wayland-install.log
if [ -e "$INSTALL_LOG" ] && [ ! -w "$INSTALL_LOG" ]; then
  sudo chown "$USER:$(id -gn)" "$INSTALL_LOG" 2>/dev/null || sudo rm -f "$INSTALL_LOG" 2>/dev/null || true
fi
touch "$INSTALL_LOG"
chmod 644 "$INSTALL_LOG" 2>/dev/null || true
export SELKIES_LOGGING_ACTIVE=1
exec > >(tee -a "$INSTALL_LOG") 2>&1

echo "=== Starting Selkies (Wayland) + Pelorus installation on LXC ($(date -Is)) ==="
log "Operating system : $DISTRO_LABEL"
log "Logging full installation output to: $INSTALL_LOG"

# Session-repair-only mode
if [ "$FIX_SESSION_ONLY" = "1" ]; then
  ensure_user_session hard
  echo "OK: the user session is working."
  exit 0
fi

# Soft check at startup (full repair happens after the packages are installed)
if [ "$SERVICES_ONLY" != "1" ] && [ "$PACKAGES_ONLY" != "1" ]; then
  user_session_ok || warn "systemd --user session is not active - it will be repaired automatically during installation."
fi

# 1. Verify supported CPU architecture
ARCH="$(uname -m)"
case "$ARCH" in
  x86_64|aarch64)
    echo "[OK] Supported CPU architecture: $ARCH"
    ;;
  *)
    echo "ERROR: Unsupported CPU architecture '$ARCH'. Only x86_64 and aarch64 are supported." >&2
    exit 1
    ;;
esac

export PATH="$HOME/.local/bin:$PATH"

if [ "$SERVICES_ONLY" = "1" ]; then
  log "--services-only mode: skipping package and component installation."
  ensure_ssl_cert_group_membership
  ensure_user_session hard
else

# Detect whether a desktop environment is already installed on the system
detect_installed_de() {
  if command -v plasmashell >/dev/null 2>&1 || command -v startplasma-wayland >/dev/null 2>&1 || [ -f /usr/bin/plasmashell ]; then
    echo "kde"
  elif command -v xfce4-session >/dev/null 2>&1 || [ -f /usr/bin/xfce4-session ]; then
    echo "xfce"
  elif command -v sway >/dev/null 2>&1 || [ -f /usr/bin/sway ]; then
    echo "sway"
  else
    echo ""
  fi
}

# Check whether Selkies or any of its components are already installed on the system
is_selkies_installed() {
  if [ -d /opt/selkies ] || \
     [ -d /lsiopy ] || \
     [ -d /usr/share/selkies ] || \
     [ -f /usr/lib/selkies_input_interposer.so ] || \
     [ -f /usr/lib/selkies_joystick_interposer.so ] || \
     [ -f /usr/local/bin/selkies ] || \
     [ -f /usr/local/bin/pelorus ] || \
     [ -f /usr/local/bin/selkies-startwm-wayland.sh ] || \
     [ -f /usr/local/bin/kwin-xwayland.py ] || \
     [ -f /usr/local/bin/selkies-proot ] || \
     [ -e /usr/bin/selkies ] || \
     [ -f /usr/bin/selkies-desktop ] || \
     [ -f "$HOME/.config/systemd/user/selkies.service" ] || \
     [ -f "$HOME/.config/systemd/user/desktop.service" ] || \
     systemctl --user is-active --quiet selkies 2>/dev/null || \
     systemctl --user is-enabled --quiet selkies 2>/dev/null; then
    return 0
  else
    return 1
  fi
}

# Remove all existing Selkies components prior to reinstallation (clean update)
LEGACY_NGINX_HTPASSWD=0
remove_existing_selkies() {
  log "Existing Selkies installation detected - removing previous components for clean update..."

  # 1. Stop and disable systemd user services
  log "Stopping and disabling Selkies user services..."
  systemctl --user stop desktop.service selkies.service 2>/dev/null || true
  systemctl --user disable desktop.service selkies.service 2>/dev/null || true
  rm -f "$HOME/.config/systemd/user/selkies.service" "$HOME/.config/systemd/user/desktop.service"
  systemctl --user daemon-reload 2>/dev/null || true

  # Stop legacy Nginx before Selkies takes over its public ports.
  sudo systemctl disable --now nginx 2>/dev/null || true
  if [ -f /etc/nginx/.htpasswd ]; then
    LEGACY_NGINX_HTPASSWD=1
  fi
  sudo rm -f /etc/nginx/sites-enabled/default /etc/nginx/sites-available/default /etc/nginx/.htpasswd
  sudo apt-get purge -y nginx nginx-common nginx-full nginx-light libnginx-mod-http-fancyindex 2>/dev/null || true

  # 2. Terminate any running Selkies, Pelorus, or session processes
  log "Terminating running Selkies and Pelorus processes..."
  pkill -9 -f '/lsiopy/bin/selkies' 2>/dev/null || true
  pkill -9 -f '/opt/selkies/bin/selkies' 2>/dev/null || true
  pkill -9 -f '/lsiopy/bin/pelorus' 2>/dev/null || true
  pkill -9 -f 'selkies-startwm-wayland' 2>/dev/null || true
  pkill -9 -f 'kwin-xwayland.py' 2>/dev/null || true

  # 3. Remove installed binaries and session scripts
  log "Removing installed Selkies binaries and scripts..."
  sudo rm -f /usr/local/bin/selkies \
             /usr/local/bin/pelorus \
             /usr/local/bin/selkies-startwm-wayland.sh \
             /usr/local/bin/kwin-xwayland.py \
             /usr/local/bin/selkies-proot \
             /usr/bin/selkies \
             /usr/bin/selkies-desktop

  # 4. Remove Selkies interposer libraries and fake libudev
  log "Removing Selkies libraries..."
  sudo rm -f /usr/lib/selkies_input_interposer.so \
             /usr/lib/selkies_joystick_interposer.so \
             /usr/lib/selkies_v4l2_interposer.so \
             /opt/lib/libudev.so.1.0.0-fake

  # 5. Remove Selkies virtual environment, web assets, and proot-apps
  log "Removing old Selkies bundle, Python environment, web assets, and proot-apps..."
  sudo rm -rf /opt/selkies /lsiopy /usr/share/selkies /proot-apps
  rm -f "$HOME/.local/bin/proot" "$HOME/.local/bin/proot-apps" "$HOME/.local/bin/bwrap" "$HOME/.local/bin/jq" "$HOME/.local/bin/pa-install" 2>/dev/null || true

  # 6. Remove PulseAudio custom configuration
  sudo rm -f /etc/pulse/default.pa.d/selkies.pa

  # 7. Remove temporary udocker containers
  if command -v udocker >/dev/null 2>&1; then
    udocker rm -f selkies_tmp 2>/dev/null || true
  fi

  # 8. Clean up runtime logs and temporary sockets
  rm -f /tmp/pelorus.log
  sudo rm -f /tmp/.X11-unix/X* 2>/dev/null || true

  # 9. Backup existing environment configuration if present
  if [ -f "$HOME/.config/selkies/selkies.env" ]; then
    cp -f "$HOME/.config/selkies/selkies.env" "$HOME/.config/selkies/selkies.env.bak"
    rm -f "$HOME/.config/selkies/selkies.env"
    log "Backed up existing selkies.env to ~/.config/selkies/selkies.env.bak"
  fi

  echo "[OK] Previous Selkies components removed successfully."
}

# 2. Select Desktop Environment (KDE, XFCE, Sway, or Selkies Desktop) and installation mode
detected_de="$(detect_installed_de)"

DESKTOP_ENV="${DESKTOP_ENV:-}"
if [ -z "$DESKTOP_ENV" ] && [ -f ~/.config/selkies/selkies.env ]; then
  saved_de=$(grep "^DESKTOP_ENVIRONMENT=" ~/.config/selkies/selkies.env 2>/dev/null | cut -d= -f2- | tr -d ' "\r' || true)
  [ -n "$saved_de" ] && DESKTOP_ENV="$saved_de"
fi

if [ -z "$DESKTOP_ENV" ]; then
  if [ "$SELKIES_ONLY" = "1" ]; then
    # In Selkies-only mode without explicit DE: use detected DE if available, or ask
    if [ -n "$detected_de" ]; then
      DESKTOP_ENV="$detected_de"
      log "Auto-detected existing desktop environment for Selkies: $DESKTOP_ENV"
    elif [ -t 0 ]; then
      echo "--------------------------------------------------"
      echo "Select existing Desktop Environment to integrate with Selkies:"
      echo "  1) KDE Plasma (Wayland) [default]"
      echo "  2) XFCE (Wayland + Labwc)"
      echo "  3) Sway (Wayland tiling compositor)"
      echo "--------------------------------------------------"
      read -rp "Enter choice [1-3, default 1]: " de_choice || de_choice=""
      case "$de_choice" in
        2|xfce|XFCE) DESKTOP_ENV="xfce" ;;
        3|sway|SWAY) DESKTOP_ENV="sway" ;;
        *)           DESKTOP_ENV="kde" ;;
      esac
    else
      DESKTOP_ENV="kde"
    fi
  elif [ -t 0 ]; then
    echo "--------------------------------------------------"
    if [ -n "$detected_de" ]; then
      case "$detected_de" in
        kde)  echo "Detected installed desktop: KDE Plasma (plasmashell)" ;;
        xfce) echo "Detected installed desktop: XFCE (xfce4-session)" ;;
        sway) echo "Detected installed desktop: Sway (sway)" ;;
        *)    echo "Detected installed desktop: $detected_de" ;;
      esac
    fi
    echo "Select Desktop Environment / Installation Mode:"
    echo "  1) Install KDE Plasma (Wayland) [default]"
    echo "  2) Install XFCE (Wayland + Labwc)"
    echo "  3) Install Sway (Wayland tiling compositor)"
    echo "  4) Install Selkies Desktop with full Pelorus window geometry"
    echo "  5) Selkies only with existing KDE Plasma (skip desktop packages)"
    echo "  6) Selkies only with existing XFCE (skip desktop packages)"
    echo "  7) Selkies only with existing Sway (skip desktop packages)"
    echo "--------------------------------------------------"
    read -rp "Enter choice [1-7, default 1]: " de_choice || de_choice=""
    case "$de_choice" in
      2|xfce|XFCE)
        DESKTOP_ENV="xfce"
        SELKIES_ONLY=0
        ;;
      3|sway|SWAY)
        DESKTOP_ENV="sway"
        SELKIES_ONLY=0
        ;;
      4|pelorus|PELORUS)
        DESKTOP_ENV="pelorus"
        SELKIES_ONLY=0
        ;;
      5)
        DESKTOP_ENV="kde"
        SELKIES_ONLY=1
        ;;
      6)
        DESKTOP_ENV="xfce"
        SELKIES_ONLY=1
        ;;
      7)
        DESKTOP_ENV="sway"
        SELKIES_ONLY=1
        ;;
      *)
        DESKTOP_ENV="kde"
        SELKIES_ONLY=0
        ;;
    esac
  else
    DESKTOP_ENV="kde"
  fi
fi

case "${DESKTOP_ENV,,}" in
  xfce)
    DESKTOP_ENV="xfce"
    ;;
  sway)
    DESKTOP_ENV="sway"
    ;;
  pelorus)
    DESKTOP_ENV="pelorus"
    ;;
  *)
    DESKTOP_ENV="kde"
    ;;
esac
if [ "$SELKIES_ONLY" = "1" ]; then
  echo "[OK] Selected Mode: Selkies only (using existing $DESKTOP_ENV desktop)"
else
  if [ "$DESKTOP_ENV" = "pelorus" ]; then
    echo "[OK] Selected Desktop Environment: Selkies Desktop (Pelorus geometry mode)"
  else
    echo "[OK] Selected Desktop Environment: $DESKTOP_ENV (full install)"
  fi
fi

# 2b. Ask whether to install Google Chrome (x86_64 only)
INSTALL_CHROME="${INSTALL_CHROME:-}"
if [ "$ARCH" = "x86_64" ]; then
  if [ -z "$INSTALL_CHROME" ]; then
    if [ -t 0 ]; then
      echo "--------------------------------------------------"
      echo "Do you want to install Google Chrome (Wayland + VA-API GPU support)?"
      echo "--------------------------------------------------"
      read -rp "Install Google Chrome? [y/N]: " chrome_choice || chrome_choice=""
      case "${chrome_choice,,}" in
        y|yes|1|true)
          INSTALL_CHROME="yes"
          ;;
        *)
          INSTALL_CHROME="no"
          ;;
      esac
    else
      INSTALL_CHROME="no"
    fi
  fi
  case "${INSTALL_CHROME,,}" in
    y|yes|1|true)
      INSTALL_CHROME="yes"
      ;;
    *)
      INSTALL_CHROME="no"
      ;;
  esac
  echo "[OK] Install Google Chrome: $INSTALL_CHROME"
else
  if [[ "${INSTALL_CHROME,,}" =~ ^(y|yes|1|true)$ ]]; then
    warn "Google Chrome is only available for x86_64 (current: $ARCH) - skipping."
  fi
  INSTALL_CHROME="no"
fi

# 3. Set variables
echo "[OK] Variables Set"

# 3b. Clean up previous Selkies installation if present (clean update mode)
if [ "$SERVICES_ONLY" != "1" ] && [ "$PACKAGES_ONLY" != "1" ] && [ "${SKIP_CLEANUP:-0}" != "1" ]; then
  if is_selkies_installed; then
    remove_existing_selkies
  fi
fi

# 4. Create required directories
mkdir -p ~/.config/rclone ~/.config/selkies ~/.config/systemd/user "$HOME/Desktop"
sudo mkdir -p /root/.config/rclone
touch ~/.config/rclone/rclone.conf
sudo touch /root/.config/rclone/rclone.conf

# 5. Install system packages
if [ "$DISTRO" = "debian" ]; then
  if [ "$ARCH" = "x86_64" ]; then
    echo "--- Enabling APT non-free component for x86_64 GPU drivers (Debian) ---"
    if [ -f /etc/apt/sources.list.d/debian.sources ]; then
      sudo sed -i -E '/^Components:/ { /(^|[[:space:]])non-free([[:space:]]|$)/! s/$/ non-free/ }' /etc/apt/sources.list.d/debian.sources
    fi
    if [ -f /etc/apt/sources.list ]; then
      sudo sed -i -E '/^[[:space:]]*deb(-src)?[[:space:]]+.*debian/ { /(^|[[:space:]])non-free([[:space:]]|$)/! s/$/ non-free/ }' /etc/apt/sources.list
    fi
  fi
elif [ "$DISTRO" = "ubuntu" ]; then
  echo "--- Enabling Ubuntu universe and restricted repositories for GPU drivers ---"
  sudo add-apt-repository -y universe 2>/dev/null || true
  sudo add-apt-repository -y restricted 2>/dev/null || true
  # Add Mozilla Team PPA to get a proper .deb Firefox instead of the Snap redirect (skip in Selkies-only mode)
  if { [ "$DESKTOP_ENV" = "xfce" ] || [ "$DESKTOP_ENV" = "sway" ]; } && [ "$SELKIES_ONLY" != "1" ]; then
    echo "--- Adding Mozilla Team PPA for Firefox .deb package (Ubuntu) ---"
    sudo add-apt-repository -y ppa:mozillateam/ppa 2>/dev/null || warn "Failed to add Mozilla PPA; Firefox snap may be used instead."
    # Prioritize the .deb over the snap redirect
    sudo tee /etc/apt/preferences.d/mozilla-firefox > /dev/null <<'APT_PREF'
Package: firefox*
Pin: release o=LP-PPA-mozillateam
Pin-Priority: 1001
APT_PREF
  fi
fi

if [ "$SELKIES_ONLY" = "1" ]; then
  echo "--- Updating repositories and installing Selkies packages for existing $DESKTOP_ENV on $DISTRO_LABEL ---"
else
  echo "--- Updating repositories and installing system packages for $DESKTOP_ENV on $DISTRO_LABEL ---"
fi

# Repair Google APT permissions before apt drops privileges to verify signatures.
google_chrome_keyring=/usr/share/keyrings/google-chrome.gpg
google_chrome_source=/etc/apt/sources.list.d/google-chrome.list
if sudo test -e "$google_chrome_keyring"; then
  sudo chmod 0755 /usr/share/keyrings
  sudo chmod 0644 "$google_chrome_keyring"
fi
if sudo test -e "$google_chrome_source"; then
  sudo chmod 0644 "$google_chrome_source"
fi

sudo apt update

COMMON_PACKAGES=(
  acl curl git libepoxy0 locales locales-all logrotate pipx pulseaudio pulseaudio-utils ssl-cert unzip
  x11-xkb-utils xcvt xdotool xclip xsel xwayland
  at-spi2-core dbus-user-session wl-clipboard python3 python3-pip
  python3-gi python3-gi-cairo gir1.2-atspi-2.0 gir1.2-gtk-3.0 foot
)

# EGL/GBM/DRI/GLES userspace required by the Selkies Wayland capture compositor.
WAYLAND_GPU_PACKAGES=(
  libegl1 libegl-mesa0 libgles2 libgl1-mesa-dri libgbm1
)

ARCH_PACKAGES=()
if [ "$ARCH" = "x86_64" ]; then
  if [ "$DISTRO" = "debian" ]; then
    # Full Intel VA-API driver with hardware encoding and video processing support (e.g. HD Graphics 530 / Gen8+)
    ARCH_PACKAGES=(
      vainfo libva2 libva-drm2 libva-wayland2 mesa-va-drivers intel-media-va-driver-non-free
    )
  elif [ "$DISTRO" = "ubuntu" ]; then
    # Ubuntu ships intel-media-va-driver in the restricted repo (no -non-free suffix)
    ARCH_PACKAGES=(
      vainfo libva2 libva-drm2 libva-wayland2 mesa-va-drivers intel-media-va-driver
    )
  fi

  if has_nvidia_gpu; then
    # Install only EGL/GBM/Wayland userspace glue; never install full apt NVIDIA driver packages
    # (nvidia-driver, libnvidia-encode1, nvidia-vulkan-icd, etc.) to avoid host driver version mismatches.
    log "NVIDIA GPU detected on x86_64 - adding EGL/Wayland userspace packages."
    ARCH_PACKAGES+=(libnvidia-egl-wayland1)
    if apt-cache show libnvidia-egl-gbm1 >/dev/null 2>&1; then
      ARCH_PACKAGES+=(libnvidia-egl-gbm1)
    else
      warn "Package 'libnvidia-egl-gbm1' is not available in configured APT repositories."
      warn "Enable the 'contrib' component (e.g. on Debian) and install 'libnvidia-egl-gbm1' for full Wayland Zero-copy support."
    fi
  fi
fi

KDE_PORTAL_PACKAGES=(
  xdg-desktop-portal xdg-desktop-portal-kde kdialog plasma-integration
  breeze-gtk-theme kde-config-gtk-style adwaita-icon-theme
)

if [ "$SELKIES_ONLY" = "1" ]; then
  if [ "$DESKTOP_ENV" = "pelorus" ]; then
    echo "--- Selkies-only mode: using the built-in Selkies Desktop (no separate desktop packages required) ---"
  else
    echo "--- Selkies-only mode: skipping desktop environment packages (using existing $DESKTOP_ENV) ---"
  fi
  if [ "$DESKTOP_ENV" = "pelorus" ]; then
    DE_PACKAGES=()
  elif [ "$DESKTOP_ENV" = "xfce" ]; then
    DE_PACKAGES=(labwc)
  elif [ "$DESKTOP_ENV" = "sway" ]; then
    DE_PACKAGES=(sway waybar xdg-desktop-portal xdg-desktop-portal-gtk)
  else
    DE_PACKAGES=(kwin-wayland qt6-wayland "${KDE_PORTAL_PACKAGES[@]}")
  fi
else
  if [ "$DESKTOP_ENV" = "pelorus" ]; then
    # Selkies Desktop and its window manager are included in the Selkies bundle.
    DE_PACKAGES=()
  elif [ "$DESKTOP_ENV" = "xfce" ]; then
    if [ "$DISTRO" = "ubuntu" ]; then
      DE_PACKAGES=(
        xfce4 xfce4-terminal xfce4-goodies firefox labwc mate-polkit adwaita-icon-theme
      )
    else
      DE_PACKAGES=(
        xfce4 xfce4-terminal xfce4-goodies firefox-esr labwc mate-polkit adwaita-icon-theme
      )
    fi
  elif [ "$DESKTOP_ENV" = "sway" ]; then
    if [ "$DISTRO" = "ubuntu" ]; then
      DE_PACKAGES=(
        sway swaybg swayidle swaylock waybar wofi mako-notifier xdg-desktop-portal xdg-desktop-portal-gtk mate-polkit adwaita-icon-theme firefox
      )
    else
      DE_PACKAGES=(
        sway swaybg swayidle swaylock waybar wofi mako-notifier xdg-desktop-portal xdg-desktop-portal-gtk mate-polkit adwaita-icon-theme firefox-esr
      )
    fi
  else
    if [ "$DISTRO" = "ubuntu" ]; then
      # Ubuntu: plasma-welcome does not exist as a separate package; skip exclusion marker
      DE_PACKAGES=(
        kde-plasma-desktop kwin-wayland qt6-wayland polkit-kde-agent-1 libkf6config-bin libkf6service-bin
        "${KDE_PORTAL_PACKAGES[@]}" plasma-nm-
      )
    else
      # Exclude plasma-nm and plasma-welcome (marked with trailing '-') from kde-plasma-desktop recommendations
      DE_PACKAGES=(
        kde-plasma-desktop kwin-wayland qt6-wayland polkit-kde-agent-1 libkf6config-bin libkf6service-bin
        "${KDE_PORTAL_PACKAGES[@]}" plasma-nm- plasma-welcome-
      )
    fi
  fi
fi

sudo DEBIAN_FRONTEND=noninteractive apt install -yq \
  "${COMMON_PACKAGES[@]}" "${WAYLAND_GPU_PACKAGES[@]}" "${ARCH_PACKAGES[@]}" "${DE_PACKAGES[@]}"
sudo apt clean

# Ensure pl_PL.UTF-8 UTF-8 locale is enabled and generated
echo "--- Configuring pl_PL.UTF-8 locale ---"
if [ -f /etc/locale.gen ]; then
  if grep -qE '^[[:space:]]*#?[[:space:]]*pl_PL\.UTF-8[[:space:]]+UTF-8' /etc/locale.gen; then
    sudo sed -i -E 's/^[[:space:]]*#[[:space:]]*(pl_PL\.UTF-8[[:space:]]+UTF-8)/\1/' /etc/locale.gen
  else
    echo 'pl_PL.UTF-8 UTF-8' | sudo tee -a /etc/locale.gen > /dev/null
  fi
else
  echo 'pl_PL.UTF-8 UTF-8' | sudo tee /etc/locale.gen > /dev/null
fi
if command -v locale-gen >/dev/null 2>&1; then
  sudo locale-gen
fi

# After dbus-user-session is installed: make sure the user session works
ensure_ssl_cert_group_membership
if [ "$PACKAGES_ONLY" = "1" ]; then
  ensure_user_session soft || true
else
  ensure_user_session hard
fi

# 6. Install rclone (if not present)
if ! command -v rclone >/dev/null 2>&1; then
  echo "--- Installing rclone ---"
  curl -fsSL https://rclone.org/install.sh | sudo bash
fi

# 7. Add user to audio, video, and render groups & verify /dev/dri group IDs
sudo groupadd -f video
sudo groupadd -f render
sudo usermod -aG audio,video,render "$USER"

verify_dri_groups() {
  if [ ! -d /dev/dri ]; then
    log "No /dev/dri directory present (GPU passthrough not configured yet)."
    return 0
  fi

  local video_gid render_gid dev expected_grp expected_gid dev_gid dev_grp has_error=0
  video_gid="$(getent group video | cut -d: -f3)"
  render_gid="$(getent group render | cut -d: -f3)"
  log "Checking /dev/dri access for '$USER' (container groups: video=$video_gid, render=$render_gid)..."

  shopt -s nullglob
  for dev in /dev/dri/card* /dev/dri/renderD*; do
    case "$(basename "$dev")" in
      card*)    expected_grp="video";  expected_gid="$video_gid" ;;
      renderD*) expected_grp="render"; expected_gid="$render_gid" ;;
      *)        continue ;;
    esac

    dev_gid="$(stat -c '%g' "$dev" 2>/dev/null || true)"
    dev_grp="$(stat -c '%G' "$dev" 2>/dev/null || true)"

    if sudo -u "$USER" test -r "$dev" -a -w "$dev"; then
      if [ "$dev_gid" = "$expected_gid" ]; then
        echo "[OK] $dev is accessible by '$USER' and has the expected group '$expected_grp' (GID $dev_gid)."
      else
        echo "[OK] $dev is accessible by '$USER' (group '$dev_grp', GID $dev_gid; conventional group is '$expected_grp', GID $expected_gid)."
      fi
    else
      echo "[ERROR] '$USER' cannot read and write $dev (group '$dev_grp', GID $dev_gid; conventional group is '$expected_grp', GID $expected_gid)." >&2
      has_error=1
    fi
  done
  shopt -u nullglob

  if [ "$has_error" -eq 1 ]; then
    echo "[ERROR] '$USER' lacks read/write access to one or more devices in /dev/dri." >&2
  fi
}
verify_dri_groups

configure_nvidia_gbm_egl() {
  [ "${ARCH:-$(uname -m)}" = "x86_64" ] || return 0

  local ldconfig_bin
  ldconfig_bin="$(find_ldconfig)"

  local gbm_dir="/usr/lib/x86_64-linux-gnu/gbm"
  local gbm_link="$gbm_dir/nvidia-drm_gbm.so"
  local allocator_target=""

  if [ -e /usr/lib/x86_64-linux-gnu/libnvidia-allocator.so.1 ]; then
    allocator_target="../libnvidia-allocator.so.1"
  elif [ -n "$ldconfig_bin" ]; then
    allocator_target="$("$ldconfig_bin" -p 2>/dev/null | awk '/libnvidia-allocator\.so\.1/ {print $NF; exit}')"
  fi

  if [ -n "$allocator_target" ] && [ ! -e "$gbm_link" ]; then
    log "Configuring NVIDIA GBM backend symlink ($gbm_link -> $allocator_target)..."
    sudo mkdir -p "$gbm_dir"
    sudo ln -sf "$allocator_target" "$gbm_link"
  fi

  local egl_vendor_dir="/usr/share/glvnd/egl_vendor.d"
  local egl_icd_file="$egl_vendor_dir/10_nvidia.json"
  local has_egl_nvidia=0

  if [ -e /usr/lib/x86_64-linux-gnu/libEGL_nvidia.so.0 ] \
     || { [ -n "$ldconfig_bin" ] && "$ldconfig_bin" -p 2>/dev/null | grep -q 'libEGL_nvidia\.so\.0'; }; then
    has_egl_nvidia=1
  fi

  if [ "$has_egl_nvidia" -eq 1 ] && [ ! -e "$egl_icd_file" ]; then
    log "Configuring GLVND NVIDIA EGL ICD ($egl_icd_file)..."
    sudo mkdir -p "$egl_vendor_dir"
    sudo tee "$egl_icd_file" > /dev/null << 'EOF'
{
  "file_format_version": "1.0.0",
  "ICD": {
    "library_path": "libEGL_nvidia.so.0"
  }
}
EOF
  fi
}

verify_nvidia_userspace() {
  if ! has_nvidia_devices && ! has_nvidia_drm_node; then
    return 0
  fi

  if has_nvidia_userspace; then
    configure_nvidia_gbm_egl
    if has_nvidia_egl_userspace; then
      echo "[OK] NVIDIA EGL userspace libraries detected"
    else
      warn "NVIDIA devices are present, but EGL userspace is missing or does not match the kernel driver."
    fi
  else
    warn "NVIDIA device nodes were detected, but NVIDIA userspace libraries are missing."
    warn "  On the container host: pass the required /dev/nvidia* and /dev/dri/* devices into this container."
    warn "  Inside the LXC container: install the exact same driver version as on the host with:"
    warn "    NVIDIA-Linux-x86_64-<HOST_VERSION>.run --no-kernel-module --no-x-check --silent"
  fi
}
verify_nvidia_userspace

# Early exit for --packages-only mode
if [ "$PACKAGES_ONLY" = "1" ]; then
  if [ "${INSTALL_CHROME:-no}" = "yes" ]; then
    echo "--- Installing Google Chrome via install-chrome.sh ---"
    bash "$SCRIPT_DIR/install-chrome.sh"
  fi
  echo "=== Package installation completed successfully (--packages-only) ($(date -Is)) ==="
  log "All required system packages and dependencies have been installed."
  log "Installation log saved to: $INSTALL_LOG"
  exit 0
fi

# 8. Pull and extract Selkies components via udocker
KEEP_SELKIES_IMAGE="${KEEP_SELKIES_IMAGE:-}"
if [ "${SKIP_CLEANUP:-0}" = "1" ]; then
  KEEP_SELKIES_IMAGE="${KEEP_SELKIES_IMAGE:-1}"
elif [ -z "$KEEP_SELKIES_IMAGE" ]; then
  if [ -t 0 ]; then
    echo "--------------------------------------------------"
    echo "Keep the downloaded Selkies udocker image after installation for future re-runs?"
    echo "--------------------------------------------------"
    read -rp "Keep Selkies image in udocker? [y/N]: " keep_img_choice || keep_img_choice=""
    case "${keep_img_choice,,}" in
      y|yes|1|true) KEEP_SELKIES_IMAGE=1 ;;
      *)            KEEP_SELKIES_IMAGE=0 ;;
    esac
  else
    KEEP_SELKIES_IMAGE=0
  fi
fi

case "${KEEP_SELKIES_IMAGE,,}" in
  y|yes|1|true) KEEP_SELKIES_IMAGE=1 ;;
  *)            KEEP_SELKIES_IMAGE=0 ;;
esac
echo "[OK] Keep Selkies udocker image: $([ "$KEEP_SELKIES_IMAGE" = "1" ] && echo "yes" || echo "no") (KEEP_SELKIES_IMAGE=$KEEP_SELKIES_IMAGE)"

echo "--- Pulling Selkies image via udocker ---"
pipx install udocker 2>/dev/null || pipx upgrade udocker 2>/dev/null || true
# Select the appropriate LinuxServer.io Selkies base image for the detected OS
if [ -z "${SELKIES_IMAGE:-}" ]; then
  if [ "$DISTRO" = "ubuntu" ]; then
    SELKIES_IMAGE="lsiobase/selkies:ubunturesolute-e3b5c547-ls65"
    echo "[INFO] Using Ubuntu Resolute Raccoon Selkies 2.3.1 image: $SELKIES_IMAGE"
  else
    SELKIES_IMAGE="lsiobase/selkies:debiantrixie-373b7f50-ls158"
    echo "[INFO] Using Debian Trixie Selkies 2.3.1 image: $SELKIES_IMAGE"
  fi
fi
pull_selkies_image() {
  local image="$1"
  local max_attempts=5
  local retry_delay=15
  local attempt=1
  local pull_log
  local layers_dir
  local mismatch_path resolved_path

  layers_dir="$(readlink -f "$HOME/.udocker/layers" 2>/dev/null || echo "$HOME/.udocker/layers")"
  pull_log="$(mktemp /tmp/udocker-pull.XXXXXX)"

  while [ "$attempt" -le "$max_attempts" ]; do
    echo "[INFO] Pulling Selkies image ($attempt/$max_attempts): $image"
    : > "$pull_log"

    if udocker pull "$image" 2>&1 | tee "$pull_log"; then
      rm -f -- "$pull_log"
      return 0
    fi

    warn "udocker pull failed (attempt $attempt/$max_attempts)."

    while IFS= read -r mismatch_path; do
      [ -n "$mismatch_path" ] || continue
      resolved_path="$(readlink -f -- "$mismatch_path" 2>/dev/null || true)"
      if [ -n "$resolved_path" ] && [[ "$resolved_path" == "$layers_dir/"* ]] && [ -f "$resolved_path" ]; then
        warn "Removing incomplete layer file: $resolved_path"
        rm -f -- "$resolved_path"
      fi
    done < <(sed -n 's/.*file size mismatch:[[:space:]]*//p' "$pull_log" | tr -d '\r' | sed 's/[[:space:]]*$//')

    if [ "$attempt" -lt "$max_attempts" ]; then
      echo "[INFO] Retrying in ${retry_delay}s..."
      sleep "$retry_delay"
    fi
    attempt=$((attempt + 1))
  done

  rm -f -- "$pull_log"
  die "Failed to pull Selkies image '$image' after $max_attempts attempts."
}

if udocker images 2>/dev/null | awk -v img="$SELKIES_IMAGE" '$1 == img { found=1 } END { exit !found }'; then
  echo "[INFO] Selkies image already present locally in udocker: $SELKIES_IMAGE (skipping pull)."
  udocker rm selkies_tmp 2>/dev/null || true
  if ! udocker create --name=selkies_tmp "$SELKIES_IMAGE"; then
    warn "Failed to create container from local udocker image - re-pulling $SELKIES_IMAGE..."
    pull_selkies_image "$SELKIES_IMAGE"
    udocker rm selkies_tmp 2>/dev/null || true
    udocker create --name=selkies_tmp "$SELKIES_IMAGE"
  fi
else
  pull_selkies_image "$SELKIES_IMAGE"
  udocker rm selkies_tmp 2>/dev/null || true
  udocker create --name=selkies_tmp "$SELKIES_IMAGE"
fi

selkies_interposer_path="$(find "$HOME/.udocker" -path '*/usr/lib/selkies_input_interposer.so' -print -quit)"
SELKIES_ROOTFS="${selkies_interposer_path%/usr/lib/selkies_input_interposer.so}"
export SELKIES_ROOTFS
if [ -z "$SELKIES_ROOTFS" ] || [ ! -d "$SELKIES_ROOTFS" ]; then
  echo "ERROR: Could not find SELKIES_ROOTFS in ~/.udocker!" >&2
  exit 1
fi
echo "Located image rootfs: $SELKIES_ROOTFS"

if [ ! -x "$SELKIES_ROOTFS/opt/selkies/bin/selkies" ]; then
  die "Selkies bundle not found at $SELKIES_ROOTFS/opt/selkies/bin/selkies. Check SELKIES_IMAGE."
fi
if ! selkies_version_output="$("$SELKIES_ROOTFS/opt/selkies/bin/selkies" --version 2>&1)"; then
  die "Could not read the Selkies version from $SELKIES_IMAGE. Check SELKIES_IMAGE."
fi
if ! grep -Eq '(^|[^0-9])2[.]3[.]1([^0-9]|$)' <<<"$selkies_version_output"; then
  die "SELKIES_IMAGE must contain Selkies 2.3.1; got: $selkies_version_output"
fi
echo "[OK] Verified Selkies 2.3.1 from $SELKIES_IMAGE"

echo "--- Copying Selkies bundle and libraries ---"
sudo mkdir -p /opt/selkies
sudo cp -a "$SELKIES_ROOTFS/opt/selkies/." /opt/selkies/
sudo ln -sfn /opt/selkies/bin/selkies /usr/bin/selkies
sudo ln -sfn /opt/selkies/bin/selkies-desktop /usr/bin/selkies-desktop
sudo rclone copy -L "$SELKIES_ROOTFS/usr/lib/selkies_input_interposer.so" /usr/lib/
sudo ln -sf /usr/lib/selkies_input_interposer.so /usr/lib/selkies_joystick_interposer.so
if [ -f "$SELKIES_ROOTFS/usr/lib/selkies_v4l2_interposer.so" ]; then
  sudo rclone copy -L "$SELKIES_ROOTFS/usr/lib/selkies_v4l2_interposer.so" /usr/lib/
fi
sudo rclone copy -L "$SELKIES_ROOTFS/opt/lib/libudev.so.1.0.0-fake" /opt/lib/
if [ -f "$SELKIES_ROOTFS/usr/local/bin/selkies-proot" ]; then
  sudo rclone copy -L "$SELKIES_ROOTFS/usr/local/bin/selkies-proot" /usr/local/bin/
  # The LinuxServer image uses an s6-overlay shebang (with-contenv) that does not
  # exist in a plain LXC without Docker. Without this fix, Selkies cannot run the
  # startup check 'selkies-proot check' and hides the Apps section in the sidebar.
  sudo sed -i '1s|^#!.*with-contenv.*|#!/bin/bash|' /usr/local/bin/selkies-proot
  sudo chmod 755 /usr/local/bin/selkies-proot
else
  echo "[WARNING] selkies-proot not found in the image - the Selkies Apps section will be hidden." >&2
fi
if [ -d "$SELKIES_ROOTFS/proot-apps" ]; then
  echo "--- Installing proot-apps for Selkies Apps menu ---"
  sudo rclone copy -L "$SELKIES_ROOTFS/proot-apps" /proot-apps
  sudo chmod -R a+rX /proot-apps
  mkdir -p "$HOME/.local/bin"
  for bundled_file in /proot-apps/*; do
    [ -e "$bundled_file" ] || continue
    [ "$(basename "$bundled_file")" = "proot-apps" ] && continue
    cp -a "$bundled_file" "$HOME/.local/bin/"
    copied_helper="$HOME/.local/bin/$(basename "$bundled_file")"
    if [ -f "$copied_helper" ]; then
      # rclone does not preserve executable mode bits for bundled helper files.
      chmod 755 "$copied_helper"
    fi
  done
  if [ ! -f "$SCRIPT_DIR/proot-apps" ]; then
    die "Repository proot-apps script not found at $SCRIPT_DIR/proot-apps."
  fi
  cp -f "$SCRIPT_DIR/proot-apps" "$HOME/.local/bin/proot-apps"
  chmod +x "$HOME/.local/bin/proot" "$HOME/.local/bin/proot-apps" "$HOME/.local/bin/jq" 2>/dev/null || true
  ln -sfn proot "$HOME/.local/bin/bwrap"
  rm -f "$HOME/.local/bin/proot-bwrap"
  if ! grep -qsF 'export PATH="$HOME/.local/bin:$PATH"' "$HOME/.bashrc" 2>/dev/null; then
    echo 'export PATH="$HOME/.local/bin:$PATH"' >> "$HOME/.bashrc"
  fi
  if ! grep -qsF 'source <(proot-apps completion bash)' "$HOME/.bashrc" 2>/dev/null; then
    echo 'source <(proot-apps completion bash)' >> "$HOME/.bashrc"
  fi
fi
sudo rclone copy -L "$SELKIES_ROOTFS/usr/share/selkies" /usr/share/selkies
sudo chmod -R a+rX /usr/share/selkies

# 9. Check the self-contained Selkies bundle dependencies.
echo "--- Checking dynamic library dependencies in /opt/selkies ---"
MISSING_LIBS=$(find /opt/selkies -type f -perm -u+x -exec ldd {} + 2>/dev/null | grep "not found" | sort -u || true)
if [ -n "$MISSING_LIBS" ]; then
  echo "WARNING: Found missing shared libraries for /opt/selkies:"
  echo "$MISSING_LIBS"
else
  echo "[OK] All library dependencies in /opt/selkies are satisfied."
fi

# 10. Reset capabilities on compositors and disable UDisks2 D-Bus activation (required for unprivileged LXC containers)
for comp in kwin_wayland labwc sway; do
  if command -v "$comp" >/dev/null 2>&1; then
    sudo setcap -r "$(command -v "$comp")" 2>/dev/null || true
    echo "[OK] Removed capabilities from $comp for proper unprivileged LXC operation."
  fi
done
sudo rm -f /usr/share/dbus-1/system-services/org.freedesktop.UDisks2.service

# 11. Prepare the user configuration directory. Pelorus settings now live in selkies.env.
sudo install -d -m 0755 -o "$USER" -g "$(id -gn)" /config
sudo chown -R "$USER:$(id -gn)" /config 2>/dev/null || true

# Prepare /tmp/.X11-unix directory for XWayland session
sudo mkdir -p /tmp/.X11-unix
sudo chmod 1777 /tmp/.X11-unix
sudo rm -f /tmp/.X11-unix/X*
sudo tee /etc/tmpfiles.d/x11-unix.conf > /dev/null <<EOF
d /tmp/.X11-unix 1777 root root -
EOF

# Disable KWallet by default on KDE (can still be re-enabled manually via kwalletmanager)
if [ "$DESKTOP_ENV" = "kde" ] && [ ! -f /etc/xdg/kwalletrc ]; then
  sudo mkdir -p /etc/xdg
  sudo tee /etc/xdg/kwalletrc > /dev/null << 'EOF'
[Wallet]
Enabled=false
First Use=false
EOF
  echo "[OK] Disabled KWallet by default in /etc/xdg/kwalletrc"
fi

# 12. Install session scripts to /usr/local/bin
echo "--- Installing Wayland session scripts ---"
sudo cp selkies-startwm-wayland.sh /usr/local/bin/selkies-startwm-wayland.sh
sudo chmod 755 /usr/local/bin/selkies-startwm-wayland.sh
sudo cp kwin-xwayland.py /usr/local/bin/kwin-xwayland.py
sudo chmod 755 /usr/local/bin/kwin-xwayland.py

# 13. Install or update environment file selkies.env
LXC_TITLE="$(hostname -s 2>/dev/null || true)"
[ -z "$LXC_TITLE" ] && LXC_TITLE="Selkies"
export LXC_TITLE

# Read the last configured value for KEY from an env file, stripping only outer quotes.
config_read() {
  local file="$1" key="$2"
  [ -f "$file" ] || return 0
  awk -F= -v key="$key" '$1 == key { sub(/^[^=]*=/, ""); value=$0 } END { print value }' "$file" \
    | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//' -e 's/^"//' -e 's/"$//' -e "s/^'//" -e "s/'$//"
}

config_has() {
  local file="$1" key="$2"
  [ -f "$file" ] && grep -q "^${key}=" "$file"
}

config_value() {
  local key="$1" legacy_key="${2:-}" default="${3:-}" value file
  local files=("$HOME/.config/selkies/selkies.env")
  if [ "$created_selkies_env" = "1" ]; then
    files=("$HOME/.config/selkies/selkies.env.bak" "${files[0]}")
  else
    files+=("$HOME/.config/selkies/selkies.env.bak")
  fi
  for file in "${files[@]}"; do
    value="$(config_read "$file" "$key")"
    if [ -z "$value" ] && [ -n "$legacy_key" ]; then
      value="$(config_read "$file" "$legacy_key")"
    fi
    if [ -n "$value" ]; then
      printf '%s' "$value"
      return 0
    fi
  done
  printf '%s' "$default"
}

config_set() {
  local key="$1" value="$2" file="$HOME/.config/selkies/selkies.env" tmp
  tmp="$(mktemp "${file}.XXXXXX")"
  awk -v key="$key" 'index($0, key "=") != 1 { print }' "$file" > "$tmp"
  printf '%s=%s\n' "$key" "$value" >> "$tmp"
  chmod 600 "$tmp"
  mv "$tmp" "$file"
}

config_set_quoted() {
  local key="$1" value="$2"
  value="${value//\\/\\\\}"
  value="${value//\"/\\\"}"
  config_set "$key" "\"$value\""
}

config_remove() {
  local key="$1" file="$HOME/.config/selkies/selkies.env" tmp
  tmp="$(mktemp "${file}.XXXXXX")"
  awk -v key="$key" 'index($0, key "=") != 1 { print }' "$file" > "$tmp"
  chmod 600 "$tmp"
  mv "$tmp" "$file"
}

remove_managed_nvidia_egl_pin() {
  local current
  current="$(config_read "$HOME/.config/selkies/selkies.env" __EGL_VENDOR_LIBRARY_FILENAMES)"
  # Remove only the NVIDIA pin managed by this installer; preserve other user-selected vendors.
  if [ "$current" = "/usr/share/glvnd/egl_vendor.d/10_nvidia.json" ]; then
    config_remove __EGL_VENDOR_LIBRARY_FILENAMES
  fi
}

configure_nvidia_egl() {
  local kernel_version userspace_version library json

  if ! has_nvidia_devices && ! has_nvidia_drm_node; then
    remove_managed_nvidia_egl_pin
    return 0
  fi

  library="$(nvidia_egl_library_path || true)"
  json="/usr/share/glvnd/egl_vendor.d/10_nvidia.json"
  if [ -z "$library" ] || [ ! -f "$library" ] || [ ! -f "$json" ]; then
    warn "NVIDIA EGL userspace or $json is missing; not pinning the EGL vendor."
    remove_managed_nvidia_egl_pin
    return 0
  fi

  kernel_version="$(nvidia_kernel_version)"
  userspace_version="$(nvidia_egl_library_version || true)"
  if [ -n "$kernel_version" ]; then
    if [ -z "$userspace_version" ]; then
      warn "Could not determine the NVIDIA EGL library version; not pinning the EGL vendor."
      remove_managed_nvidia_egl_pin
      return 0
    fi
    if [ "$kernel_version" != "$userspace_version" ]; then
      warn "NVIDIA version mismatch: kernel module $kernel_version vs EGL userspace $userspace_version; not pinning the EGL vendor."
      remove_managed_nvidia_egl_pin
      return 0
    fi
  fi

  config_set __EGL_VENDOR_LIBRARY_FILENAMES "$json"
  if [ -n "$kernel_version" ]; then
    log "Pinned EGL vendor to NVIDIA ($json, driver $userspace_version)."
  else
    log "Pinned EGL vendor to NVIDIA ($json); kernel module version is not exposed in this container."
  fi
}

created_selkies_env=0
if [ ! -f ~/.config/selkies/selkies.env ]; then
  created_selkies_env=1
  cp selkies.env ~/.config/selkies/selkies.env
  echo "[OK] Created ~/.config/selkies/selkies.env"
fi

# Prefer explicit installer values, then the current config, then its pre-upgrade backup.
config_set DESKTOP_ENVIRONMENT "$DESKTOP_ENV"
selkies_debug="${SELKIES_DEBUG:-$(config_value SELKIES_DEBUG '' true)}"
config_set SELKIES_DEBUG "$selkies_debug"
configure_nvidia_egl

backup_kwin_compose="$(config_read "$HOME/.config/selkies/selkies.env.bak" KWIN_COMPOSE)"
desired_kwin_compose="${KWIN_COMPOSE:-}"
if [ -z "$desired_kwin_compose" ] && [ "$created_selkies_env" != "1" ]; then
  desired_kwin_compose="$(config_value KWIN_COMPOSE '' '')"
elif [ -z "$desired_kwin_compose" ] && [ -n "$backup_kwin_compose" ]; then
  desired_kwin_compose="$backup_kwin_compose"
fi
if [ -z "$desired_kwin_compose" ]; then
  if has_working_gpu; then
    desired_kwin_compose=O2
    echo "[OK] Working GPU detected - setting KWIN_COMPOSE=O2 in ~/.config/selkies/selkies.env"
  else
    desired_kwin_compose=Q
  fi
fi
config_set KWIN_COMPOSE "$desired_kwin_compose"

lxc_title="$(hostname -s 2>/dev/null || true)"
[ -n "$lxc_title" ] || lxc_title=Selkies
ui_title="${SELKIES_UI_TITLE:-${TITLE:-$(config_value SELKIES_UI_TITLE TITLE "$lxc_title")}}"
config_set_quoted SELKIES_UI_TITLE "$ui_title"

# Pelorus is in-process; preserve its configured setting for every desktop environment.
pelorus_enabled="${SELKIES_PELORUS:-${PELORUS:-$(config_value SELKIES_PELORUS PELORUS true)}}"
config_set SELKIES_PELORUS "$pelorus_enabled"
case "$DESKTOP_ENV" in
  xfce) pelorus_environment='XFCE Desktop (Linux)' ;;
  sway) pelorus_environment='Sway Desktop (Linux)' ;;
  pelorus) pelorus_environment='Selkies Desktop (Linux)' ;;
  *) pelorus_environment='KDE Plasma Desktop (Linux)' ;;
esac
config_set_quoted SELKIES_PELORUS_ENVIRONMENT "$pelorus_environment"

pelorus_provider="${SELKIES_PELORUS_PROVIDER:-$(config_value SELKIES_PELORUS_PROVIDER PELORUS_PROVIDER ollama)}"
pelorus_endpoint="${SELKIES_PELORUS_ENDPOINT:-$(config_value SELKIES_PELORUS_ENDPOINT PELORUS_ENDPOINT http://localhost:11434/v1)}"
if [[ "$pelorus_endpoint" == http://localhost:11434 || "$pelorus_endpoint" == http://localhost:11434/ ]]; then
  pelorus_endpoint="${pelorus_endpoint%/}/v1"
fi
pelorus_model="${SELKIES_PELORUS_MODEL:-$(config_value SELKIES_PELORUS_MODEL PELORUS_MODEL gemma4:12b)}"
pelorus_api_key="${SELKIES_PELORUS_API_KEY:-$(config_value SELKIES_PELORUS_API_KEY PELORUS_API_KEY '')}"
config_set SELKIES_PELORUS_PROVIDER "$pelorus_provider"
config_set SELKIES_PELORUS_ENDPOINT "$pelorus_endpoint"
config_set SELKIES_PELORUS_MODEL "$pelorus_model"
config_set_quoted SELKIES_PELORUS_API_KEY "$pelorus_api_key"

# Migrate legacy ports and URL prefix to Selkies' own listeners.
http_port="${SELKIES_PORT:-${CUSTOM_PORT:-}}"
if [ -z "$http_port" ]; then
  http_port="$(config_value CUSTOM_PORT '' '')"
  if [ -z "$http_port" ]; then
    http_port="$(config_value SELKIES_PORT '' '')"
  fi
  [ "$http_port" = "8082" ] && http_port=""
  [ -n "$http_port" ] || http_port=3000
fi
https_port="${SELKIES_HTTPS_PORT:-${CUSTOM_HTTPS_PORT:-$(config_value SELKIES_HTTPS_PORT CUSTOM_HTTPS_PORT 3001)}}"
config_set SELKIES_PORT "$http_port"
config_set SELKIES_HTTPS_PORT "$https_port"
subfolder="${SELKIES_SUBFOLDER:-${SUBFOLDER:-$(config_value SELKIES_SUBFOLDER SUBFOLDER '')}}"
if [ "$subfolder" = "/" ]; then subfolder=""; fi
if [ -n "$subfolder" ]; then
  config_set SELKIES_SUBFOLDER "$subfolder"
else
  config_remove SELKIES_SUBFOLDER
fi

# Preserve the existing network policy while moving it from nginx to Selkies.
disable_ipv6="${DISABLE_IPV6:-true}"
if [ "$disable_ipv6" = "true" ]; then
  config_set SELKIES_ADDR 0.0.0.0
  config_remove SELKIES_PUBLIC
else
  config_set SELKIES_PUBLIC true
  config_remove SELKIES_ADDR
fi

# Selkies 2.3.1's server owns TLS. Create the default certificate if needed.
https_cert="${SELKIES_HTTPS_CERT:-$(config_value SELKIES_HTTPS_CERT '' /etc/ssl/certs/ssl-cert-snakeoil.pem)}"
https_key="${SELKIES_HTTPS_KEY:-$(config_value SELKIES_HTTPS_KEY '' /etc/ssl/private/ssl-cert-snakeoil.key)}"
if [ ! -f "$https_cert" ] || [ ! -f "$https_key" ]; then
  if [ "$https_cert" = "/etc/ssl/certs/ssl-cert-snakeoil.pem" ] \
     && [ "$https_key" = "/etc/ssl/private/ssl-cert-snakeoil.key" ]; then
    sudo make-ssl-cert generate-default-snakeoil --force-overwrite
  else
    warn "Configured Selkies TLS certificate or key is missing: $https_cert / $https_key"
  fi
fi
config_set SELKIES_HTTPS_CERT "$https_cert"
config_set SELKIES_HTTPS_KEY "$https_key"

# The user systemd manager may still have the supplementary groups it received
# before setup added the user to ssl-cert. Grant this user direct ACL access to
# the default snakeoil key so Selkies can start immediately in that session.
# Keep the group membership too, so access remains correct in later logins.
if [ "$https_key" = "/etc/ssl/private/ssl-cert-snakeoil.key" ]; then
  if ! command -v setfacl >/dev/null 2>&1; then
    die "setfacl is required to grant the Selkies user access to the default TLS key (install the acl package)."
  fi
  sudo setfacl -m "u:$USER:x" /etc/ssl/private
  sudo setfacl -m "u:$USER:r" "$https_key"
  if ! sudo -u "$USER" test -r "$https_key"; then
    die "User '$USER' still cannot read the default TLS key at $https_key."
  fi
  log "Granted '$USER' immediate access to the default TLS key."
fi

# A password passed to setup is stored outside the unit file. Retain a previously
# created password file for --services-only and routine reconfiguration runs.
password_file="$HOME/.config/selkies/basic-auth-password"
if [ -n "${PASSWORD:-}" ]; then
  umask 077
  printf '%s' "$PASSWORD" > "$password_file"
  chmod 600 "$password_file"
  config_set SELKIES_ENABLE_BASIC_AUTH true
  config_set SELKIES_BASIC_AUTH_USER "$USER"
  config_set SELKIES_BASIC_AUTH_PASSWORD_FILE "$password_file"
elif [ -s "$password_file" ]; then
  config_set SELKIES_ENABLE_BASIC_AUTH true
  config_set SELKIES_BASIC_AUTH_USER "$USER"
  config_set SELKIES_BASIC_AUTH_PASSWORD_FILE "$password_file"
else
  if [ "$LEGACY_NGINX_HTPASSWD" = "1" ] || [ -f /etc/nginx/.htpasswd ]; then
    warn "The old nginx password hash cannot be reused. Basic authentication is disabled; rerun with PASSWORD=... to set a new password."
  fi
  config_set SELKIES_ENABLE_BASIC_AUTH false
  config_remove SELKIES_BASIC_AUTH_USER
  config_remove SELKIES_BASIC_AUTH_PASSWORD_FILE
  sudo rm -f /etc/nginx/.htpasswd
fi

# Keep the traditional desktop environments nested on the capture compositor's second socket.
config_set SELKIES_WAYLAND true
config_set SELKIES_WAYLAND_SOCKET_INDEX 1
config_set SELKIES_QUARANTINE_XDG off
if [ "$DESKTOP_ENV" = "pelorus" ]; then
  config_set SELKIES_WM true
  config_set SELKIES_DESKTOP true
  config_set WAYLAND_DISPLAY wayland-1
  config_set SELKIES_APP_WAYLAND_DISPLAY wayland-1
else
  config_set SELKIES_WM false
  config_set SELKIES_DESKTOP false
  config_set WAYLAND_DISPLAY wayland-1
  config_set SELKIES_APP_WAYLAND_DISPLAY wayland-0
fi

# Accessibility must be present in the service environment so applications launched
# by Selkies Desktop inherit it (the session script is a sibling process).
case "${pelorus_enabled,,}" in
  true|locked)
    config_set QT_ACCESSIBILITY 1
    config_set QT_LINUX_ACCESSIBILITY_ALWAYS_ON 1
    config_set GTK_MODULES gail:atk-bridge
    ;;
  *)
    config_remove QT_ACCESSIBILITY
    config_remove QT_LINUX_ACCESSIBILITY_ALWAYS_ON
    config_remove GTK_MODULES
    ;;
esac
config_set SELKIES_COMPUTER_USE_BIND "${SELKIES_COMPUTER_USE_BIND:-$(config_value SELKIES_COMPUTER_USE_BIND PIXELFLUX_CU 5000)}"
cu_token="${SELKIES_COMPUTER_USE_TOKEN:-$(config_value SELKIES_COMPUTER_USE_TOKEN PIXELFLUX_CU_TOKEN '')}"
if [ -z "$cu_token" ]; then
  cu_token="$(openssl rand -hex 32)"
  echo "[OK] Generated Selkies Computer Use token in ~/.config/selkies/selkies.env"
fi
config_set SELKIES_COMPUTER_USE_TOKEN "$cu_token"

if [ "${SELKIES_FILE_TRANSFERS+x}" = "x" ]; then
  file_transfers="$SELKIES_FILE_TRANSFERS"
elif [ "$created_selkies_env" = "1" ] && config_has "$HOME/.config/selkies/selkies.env.bak" SELKIES_FILE_TRANSFERS; then
  file_transfers="$(config_read "$HOME/.config/selkies/selkies.env.bak" SELKIES_FILE_TRANSFERS)"
elif config_has "$HOME/.config/selkies/selkies.env" SELKIES_FILE_TRANSFERS; then
  file_transfers="$(config_read "$HOME/.config/selkies/selkies.env" SELKIES_FILE_TRANSFERS)"
elif config_has "$HOME/.config/selkies/selkies.env.bak" SELKIES_FILE_TRANSFERS; then
  file_transfers="$(config_read "$HOME/.config/selkies/selkies.env.bak" SELKIES_FILE_TRANSFERS)"
else
  file_transfers=upload,download
fi
command_enabled="${SELKIES_COMMAND_ENABLED:-$(config_value SELKIES_COMMAND_ENABLED '' true)}"
if [ "${HARDEN_DESKTOP:-false}" = "true" ]; then
  file_transfers=""
  command_enabled=false
fi
config_set SELKIES_FILE_TRANSFERS "$file_transfers"
file_dialogs="${SELKIES_FILE_DIALOGS:-$(config_value SELKIES_FILE_DIALOGS '' true)}"
video_lossless_still="${SELKIES_VIDEO_LOSSLESS_STILL:-$(config_value SELKIES_VIDEO_LOSSLESS_STILL '' true)}"
config_set SELKIES_FILE_DIALOGS "$file_dialogs"
config_set SELKIES_VIDEO_LOSSLESS_STILL "$video_lossless_still"
config_set SELKIES_COMMAND_ENABLED "$command_enabled"
config_set SELKIES_ENABLE_DUAL_MODE false
config_set SELKIES_UI_ICON /usr/share/selkies/www/icon.png

for cfg_line in \
    "SELKIES_ENCODER=h264enc" \
    "SELKIES_FRAMERATE=60" \
    "SELKIES_ENABLE_RESIZE=true" \
    "SELKIES_INTERPOSER=/usr/lib/selkies_input_interposer.so" \
    "SELKIES_WEBCAM_INTERPOSER=/usr/lib/selkies_v4l2_interposer.so" \
    "FAKE_UDEV_LIB=/opt/lib/libudev.so.1.0.0-fake" \
    "SELKIES_ALLOWED_ORIGINS=*" \
    "XKB_DEFAULT_LAYOUT=pl" \
    "XKB_DEFAULT_MODEL=pc105" \
    "LANG=pl_PL.UTF-8" \
    "LC_ALL=pl_PL.UTF-8"; do
  cfg_key="${cfg_line%%=*}"
  if [ -z "$(config_read "$HOME/.config/selkies/selkies.env" "$cfg_key")" ]; then
    config_set "$cfg_key" "${cfg_line#*=}"
  fi
done

for legacy_key in CUSTOM_WS_PORT CUSTOM_PORT CUSTOM_HTTPS_PORT SUBFOLDER DASHBOARD DISABLE_IPV6 \
  HARDEN_DESKTOP PELORUS PELORUS_PORT PELORUS_ENVIRONMENT PELORUS_PROVIDER PELORUS_ENDPOINT \
  PELORUS_MODEL PELORUS_API_KEY PIXELFLUX_WAYLAND PIXELFLUX_CU PIXELFLUX_CU_TOKEN \
  DISABLE_ZINK ROOT_PATH TITLE; do
  config_remove "$legacy_key"
done
chmod 600 ~/.config/selkies/selkies.env
if [ -f "$HOME/.local/bin/proot-apps" ] && [ ! -x "$HOME/.local/bin/ncat" ]; then
  warn "ncat is not executable; proot-apps may fail to start app control sockets."
fi
if ! grep -Fxq '__EGL_VENDOR_LIBRARY_FILENAMES=/usr/share/glvnd/egl_vendor.d/10_nvidia.json' \
  "$HOME/.config/selkies/selkies.env"; then
  log "NVIDIA EGL vendor not pinned (no validated NVIDIA EGL userspace)."
fi
printf '[INFO] Selkies configuration migrated: HTTP %s, HTTPS %s, Pelorus %s.\n' \
  "$http_port" "$https_port" "$pelorus_enabled"

# Stop and remove any legacy nginx site; Selkies now serves the web client and TLS directly.
sudo systemctl disable --now nginx 2>/dev/null || true
sudo rm -f /etc/nginx/sites-enabled/default /etc/nginx/sites-available/default /etc/nginx/.htpasswd

# 14. Configure PulseAudio services (null-sinks)
echo "--- Configuring PulseAudio ---"
sudo mkdir -p /etc/pulse/default.pa.d
sudo tee /etc/pulse/default.pa.d/selkies.pa > /dev/null <<EOF
load-module module-null-sink sink_name="output" sink_properties=device.description="output"
load-module module-null-sink sink_name="input" sink_properties=device.description="input"
set-default-sink output
set-default-source input.monitor
EOF

# 15. Disable PipeWire in favor of PulseAudio
# --global works without an active session and applies to all users (mask in /etc/systemd/user)
PW_UNITS=(pipewire.service pipewire.socket wireplumber.service pipewire-pulse.service pipewire-pulse.socket)
sudo systemctl --global mask "${PW_UNITS[@]}" 2>/dev/null || warn "Failed to mask PipeWire (--global)"
# Stop anything already running in the current session
systemctl --user stop "${PW_UNITS[@]}" 2>/dev/null || true
echo "[OK] PipeWire masked - PulseAudio remains the only sound server."

# 16. Prepare mapped input devices (formerly handled by 02-init-selkies-config.sh)
echo "--- Preparing mapped gamepad input devices ---"
sudo mkdir -pm1777 /dev/input
for i in 0 1 2 3; do
  [ -e "/dev/input/js$i" ] && sudo chmod 777 "/dev/input/js$i" 2>/dev/null || true
  [ -e "/dev/input/event$((1000 + i))" ] && sudo chmod 777 "/dev/input/event$((1000 + i))" 2>/dev/null || true
done

# 17. Remove temporary udocker container and (unless kept) image + unused layers
udocker rm selkies_tmp 2>/dev/null || true
if [ "${KEEP_SELKIES_IMAGE:-0}" != "1" ] && [ "${SKIP_CLEANUP:-0}" != "1" ]; then
  log "Removing Selkies udocker image and unused layers..."
  udocker rmi "$SELKIES_IMAGE" 2>/dev/null || true
  rm -rf ~/.udocker/tmp/* 2>/dev/null || true
  if udocker images 2>/dev/null | awk 'NR>1 && $1 != "" { found=1 } END { exit found }' \
     && udocker ps 2>/dev/null | awk 'NR>1 && $1 != "" { found=1 } END { exit found }'; then
    rm -rf ~/.udocker/layers/* ~/.udocker/repos/* 2>/dev/null || true
  fi
else
  log "Keeping Selkies udocker image ($SELKIES_IMAGE) for future runs."
fi

# 17b. Optional Google Chrome installation via install-chrome.sh
if [ "${INSTALL_CHROME:-no}" = "yes" ]; then
  echo "--- Installing Google Chrome via install-chrome.sh ---"
  bash "$SCRIPT_DIR/install-chrome.sh"
fi

fi  # end of !SERVICES_ONLY block

# 18. Install the systemd user unit
echo "--- Installing systemd units for user session ---"
mkdir -p ~/.config/systemd/user

# The Selkies session launcher now owns both streaming and desktop lifecycles.
systemctl --user stop selkies.service 2>/dev/null || true
systemctl --user disable --now desktop.service 2>/dev/null || true
rm -f ~/.config/systemd/user/desktop.service

# Remove legacy xvfb service if previously active
if systemctl --user is-active --quiet xvfb 2>/dev/null || systemctl --user is-enabled --quiet xvfb 2>/dev/null; then
  systemctl --user disable --now xvfb 2>/dev/null || true
fi
rm -f ~/.config/systemd/user/xvfb.service

cp selkies.service ~/.config/systemd/user/selkies.service

# Keep service diagnostics in a private, persistent log directory.
sudo install -d -o "$USER" -g "$(id -gn)" -m 0700 /var/log/pelorus
sudo touch /var/log/pelorus/selkies.log
sudo chown "$USER:$(id -gn)" /var/log/pelorus/selkies.log
sudo chmod 0600 /var/log/pelorus/selkies.log

# Rotate diagnostic and future Pelorus activity logs without expiring history.
if command -v logrotate >/dev/null 2>&1; then
  sudo tee /etc/logrotate.d/pelorus > /dev/null <<EOF
/var/log/pelorus/*.log {
    daily
    size 25M
    rotate -1
    missingok
    notifempty
    compress
    delaycompress
    copytruncate
    su $USER $(id -gn)
    create 0600 $USER $(id -gn)
}
EOF
  sudo chmod 0644 /etc/logrotate.d/pelorus
else
  warn "logrotate is unavailable; Pelorus logs will not be rotated."
fi

# 19. Enable and start systemd user services
# Re-verify the session right before using systemctl --user
ensure_user_session hard
sudo loginctl enable-linger "$USER"

# PipeWire (in case of --services-only mode) - global mask
sudo systemctl --global mask pipewire.service pipewire.socket wireplumber.service \
  pipewire-pulse.service pipewire-pulse.socket 2>/dev/null || true

systemctl --user daemon-reexec
systemctl --user daemon-reload
systemctl --user enable --now pulseaudio selkies

echo "=== Installation completed successfully! ($(date -Is)) ==="
echo "Installation log saved to: $INSTALL_LOG"
echo "Access URLs:"
echo "  Desktop: https://<container_ip>:3001/ or http://<container_ip>:3000/"
if [ "$(config_read "$HOME/.config/selkies/selkies.env" SELKIES_PELORUS)" = "true" ]; then
  echo "  Pelorus AI: https://<container_ip>:3001/pelorus/"
fi
echo
echo "Check services:  systemctl --user status pulseaudio selkies"
