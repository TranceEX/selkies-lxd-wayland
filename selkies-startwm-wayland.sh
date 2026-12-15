#!/usr/bin/env bash
# selkies-startwm-wayland.sh
# Startup script for KDE Plasma Wayland session with Selkies and Pelorus.

ulimit -c 0 2>/dev/null || true

# Load environment configuration if present
if [ -f "${HOME}/.config/selkies/selkies.env" ]; then
  set -a
  . "${HOME}/.config/selkies/selkies.env"
  set +a
fi

# Pelorus runs inside the Selkies server in 2.3.0; retain the old name only as a migration fallback.
PELORUS="${SELKIES_PELORUS:-${PELORUS:-false}}"

# Default keyboard layout and UTF-8 locale (overridable via selkies.env)
export XKB_DEFAULT_LAYOUT="${XKB_DEFAULT_LAYOUT:-pl}"
export XKB_DEFAULT_MODEL="${XKB_DEFAULT_MODEL:-pc105}"
export LANG="${LANG:-pl_PL.UTF-8}"
export LC_ALL="${LC_ALL:-pl_PL.UTF-8}"
if [ -n "${XKB_DEFAULT_VARIANT:-}" ]; then
  export XKB_DEFAULT_VARIANT
fi
if [ -n "${XKB_DEFAULT_OPTIONS:-}" ]; then
  export XKB_DEFAULT_OPTIONS
fi

# Dynamic browser tab / UI title fallback from container hostname
_HOST_TITLE="$(hostname -s 2>/dev/null || true)"
export TITLE="${TITLE:-${_HOST_TITLE:-Selkies}}"
export SELKIES_UI_TITLE="${SELKIES_UI_TITLE:-$TITLE}"
unset _HOST_TITLE

# Selkies session starts this desktop on the shared systemd user bus.
# 1. Wait for Pixelflux Wayland socket (wayland-1)
SOCKET_DIR="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}"
PIXELFLUX_SOCKET="${SOCKET_DIR}/${WAYLAND_DISPLAY:-wayland-1}"
if [ -z "${SELKIES_JS_SOCKET_PATH}" ] && [ -n "${SOCKET_DIR}" ]; then
  export SELKIES_JS_SOCKET_PATH="${SOCKET_DIR}"
fi

# CPU rendering optimization (llvmpipe thread count when no GPU render node is present)
HAS_GPU_NODE=false
if ls /dev/dri/renderD* >/dev/null 2>&1 || [ -e /dev/nvidia0 ]; then
  HAS_GPU_NODE=true
else
  CPU_SHARE=$(nproc 2>/dev/null || echo 2)
  if read -r QUOTA PERIOD < /sys/fs/cgroup/cpu.max 2>/dev/null && [ "${QUOTA}" != "max" ]; then
    CPU_SHARE=$(( (QUOTA + PERIOD - 1) / PERIOD ))
  elif [ -r /sys/fs/cgroup/cpu/cpu.cfs_quota_us ]; then
    QUOTA=$(cat /sys/fs/cgroup/cpu/cpu.cfs_quota_us)
    PERIOD=$(cat /sys/fs/cgroup/cpu/cpu.cfs_period_us)
    if [ "${QUOTA}" -gt 0 ] && [ "${PERIOD}" -gt 0 ]; then
      CPU_SHARE=$(( (QUOTA + PERIOD - 1) / PERIOD ))
    fi
  fi
  [ "${CPU_SHARE}" -lt 1 ] && CPU_SHARE=1
  [ "${CPU_SHARE}" -gt 8 ] && CPU_SHARE=8
  export LP_NUM_THREADS="${LP_NUM_THREADS:-${CPU_SHARE}}"
  echo "[selkies-session] No GPU render node detected: setting LP_NUM_THREADS=${LP_NUM_THREADS}"
fi

# A socket file can outlive its server (e.g. while Selkies restarts), so check that it really accepts connections
sock_alive() {
  python3 - "$1" <<'PYEOF' 2>/dev/null
import socket, sys
s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
s.settimeout(1)
s.connect(sys.argv[1])
PYEOF
}

echo "[selkies-session] Waiting for Selkies Wayland socket at ${PIXELFLUX_SOCKET}..."
FOUND_SOCKET=false
for _ in $(seq 1 100); do
  if [ -S "${PIXELFLUX_SOCKET}" ] && sock_alive "${PIXELFLUX_SOCKET}"; then
    FOUND_SOCKET=true
    break
  fi
  sleep 0.2
done

if [ "$FOUND_SOCKET" != "true" ]; then
  echo "[selkies-session] Error: Selkies Wayland socket not found at ${PIXELFLUX_SOCKET}" >&2
  exit 1
fi
echo "[selkies-session] Connected to Selkies Wayland compositor on ${PIXELFLUX_SOCKET}"

# 3. Detect Desktop Environment
DESKTOP_ENVIRONMENT="${DESKTOP_ENVIRONMENT:-kde}"
DESKTOP_ENV_LOWER="${DESKTOP_ENVIRONMENT,,}"
echo "[selkies-session] Target desktop environment: ${DESKTOP_ENV_LOWER}"

# Selkies Desktop uses the in-process Selkies window manager. Do not start a
# second Wayland compositor here; Selkies owns the application windows directly.
if [ "${DESKTOP_ENV_LOWER}" = "pelorus" ]; then
  echo "[selkies-session] Using the built-in Selkies window manager and desktop shell"

  if command -v dbus-update-activation-environment >/dev/null 2>&1; then
    dbus-update-activation-environment --systemd --all 2>/dev/null \
      || dbus-update-activation-environment --all 2>/dev/null || true
  fi

  case "${PELORUS,,}" in
    true|locked)
      dbus-send --session --dest=org.a11y.Bus --type=method_call \
        --print-reply /org/a11y/bus org.freedesktop.DBus.Properties.Set \
        string:org.a11y.Status string:IsEnabled variant:boolean:true 2>/dev/null || true

      if ! pgrep -x at-spi2-registryd >/dev/null 2>&1; then
        for atspi in /usr/libexec/at-spi2-registryd /usr/lib/at-spi2-core/at-spi2-registryd; do
          if [ -x "$atspi" ]; then
            "$atspi" &
            break
          fi
        done
      fi
      ;;
  esac

  # The Selkies process launches and supervises the built-in shell. Keep this
  # session command alive for the lifetime of the user service.
  exec sleep infinity
fi

# Disable screen blanking / powerdown
setterm blank 0 2>/dev/null || true
setterm powerdown 0 2>/dev/null || true

# Prepare shared X11 directory
mkdir -p /tmp/.X11-unix 2>/dev/null || true
chmod 1777 /tmp/.X11-unix 2>/dev/null || true

# 4. Desktop-specific configuration and environment
if [ "${DESKTOP_ENV_LOWER}" = "xfce" ]; then
  # XFCE configuration and directories
  mkdir -p "${HOME}/.config/xfce4/labwc" "${HOME}/.config/autostart" 2>/dev/null || true

  # Seed labwc default configuration for XFCE if not present
  if [ ! -f "${HOME}/.config/xfce4/labwc/rc.xml" ] && [ -f /usr/share/xfce4/labwc/labwc-rc.xml ]; then
    cp -p /usr/share/xfce4/labwc/labwc-rc.xml "${HOME}/.config/xfce4/labwc/rc.xml" 2>/dev/null || true
  fi
  if [ ! -f "${HOME}/.config/xfce4/labwc/environment" ] && [ -f /usr/share/xfce4/labwc/labwc-environment ]; then
    cp -p /usr/share/xfce4/labwc/labwc-environment "${HOME}/.config/xfce4/labwc/environment" 2>/dev/null || true
  fi
  LABWC_ENV="${HOME}/.config/xfce4/labwc/environment"
  touch "${LABWC_ENV}" 2>/dev/null || true
  if [ -f "${LABWC_ENV}" ]; then
    for xkb_var in XKB_DEFAULT_LAYOUT XKB_DEFAULT_MODEL XKB_DEFAULT_VARIANT XKB_DEFAULT_OPTIONS; do
      if [ -n "${!xkb_var:-}" ] && ! grep -q "^${xkb_var}=" "${LABWC_ENV}"; then
        echo "${xkb_var}=${!xkb_var}" >> "${LABWC_ENV}"
      fi
    done
  fi

  # XFCE Wayland session environment
  export XDG_CURRENT_DESKTOP=XFCE
  export XDG_SESSION_DESKTOP=xfce
  export XDG_SESSION_TYPE=wayland
  export DESKTOP_SESSION=xfce
  export GDK_BACKEND="wayland,x11"
  export QT_QPA_PLATFORM=wayland
  export CLUTTER_BACKEND=gdk
  export SDL_VIDEODRIVER=wayland
  export MOZ_ENABLE_WAYLAND=1
  export LABWC_UPDATE_ACTIVATION_ENV=1

  # Software rendering fallback for LXC without GPU passthrough
  if [ "${KWIN_COMPOSE}" = "Q" ] || [ "${KWIN_COMPOSE}" = "QPainter" ]; then
    export WLR_RENDERER=pixman
  fi
elif [ "${DESKTOP_ENV_LOWER}" = "sway" ]; then
  # Sway configuration and directories
  mkdir -p "${HOME}/.config/sway" "${HOME}/.config/autostart" 2>/dev/null || true
  mkdir -p "${HOME}/.config/xdg-desktop-portal" 2>/dev/null || true

  # Avoid activating the wlroots portal backend, which requires PipeWire.
  SWAY_PORTALS_CONF="${HOME}/.config/xdg-desktop-portal/sway-portals.conf"
  if [ ! -f "${SWAY_PORTALS_CONF}" ]; then
    cat > "${SWAY_PORTALS_CONF}" << 'SWAY_PORTALS'
[preferred]
default=gtk
org.freedesktop.impl.portal.ScreenCast=none
org.freedesktop.impl.portal.Screenshot=none
SWAY_PORTALS
  fi

  SWAY_MOD_CONFIGURED=0
  [ -n "${SWAY_MOD:-}" ] && SWAY_MOD_CONFIGURED=1
  SWAY_MOD="${SWAY_MOD:-Mod1}"
  case "${SWAY_MOD}" in
    Mod1|Mod4) ;;
    *)
      echo "[selkies-session] Warning: unsupported SWAY_MOD '${SWAY_MOD}'; using Mod1" >&2
      SWAY_MOD=Mod1
      ;;
  esac

  # Seed default Waybar configuration (top bar with a clickable "Menu" launcher button)
  if command -v waybar >/dev/null 2>&1 \
     && [ ! -f "${HOME}/.config/waybar/config.jsonc" ] && [ ! -f "${HOME}/.config/waybar/config" ]; then
    mkdir -p "${HOME}/.config/waybar" 2>/dev/null || true
    cat > "${HOME}/.config/waybar/config.jsonc" << 'WAYBAR_CFG'
{
  "layer": "top",
  "position": "top",
  "height": 30,
  "spacing": 6,
  "modules-left": ["custom/launcher", "sway/workspaces", "sway/mode"],
  "modules-center": ["sway/window"],
  "modules-right": ["pulseaudio", "cpu", "memory", "clock", "tray"],
  "custom/launcher": {
    "format": "☰ Menu",
    "on-click": "pkill -x wofi || wofi --show drun",
    "tooltip": false
  },
  "sway/workspaces": {
    "disable-scroll": true,
    "persistent-workspaces": {
      "1": [],
      "2": [],
      "3": [],
      "4": []
    }
  },
  "sway/window": { "max-length": 60 },
  "pulseaudio": { "format": "vol {volume}%", "format-muted": "muted", "on-click": "pactl set-sink-mute @DEFAULT_SINK@ toggle" },
  "cpu": { "format": "cpu {usage}%" },
  "memory": { "format": "ram {percentage}%" },
  "clock": { "format": "{:%Y-%m-%d %H:%M}" },
  "tray": { "spacing": 8 }
}
WAYBAR_CFG
    cat > "${HOME}/.config/waybar/style.css" << 'WAYBAR_CSS'
* {
  font-family: "Noto Sans", "DejaVu Sans", sans-serif;
  font-size: 13px;
  border: none;
  border-radius: 0;
}
window#waybar {
  background: #1a1a2e;
  color: #e0e0f0;
}
#custom-launcher {
  padding: 0 14px;
  margin: 3px 4px;
  background: #3b3b6b;
  border-radius: 4px;
  font-weight: bold;
}
#custom-launcher:hover { background: #5555a0; }
#workspaces button {
  padding: 0 8px;
  color: #c0c0e0;
  background: transparent;
}
#workspaces button.empty:not(.focused):not(.visible):not(.urgent):not(:hover) {
  color: #77778f;
  opacity: 0.65;
}
#workspaces button.focused { background: #3b3b6b; color: #ffffff; }
#workspaces button.urgent { background: #a03030; }
#pulseaudio, #cpu, #memory, #clock, #tray { padding: 0 8px; }
WAYBAR_CSS
  fi

  # Seed default Sway configuration if not present
  if [ ! -f "${HOME}/.config/sway/config" ]; then
    SWAY_CONFIG_SEEDED=1
    if [ -f /etc/sway/config ]; then
      cp -p /etc/sway/config "${HOME}/.config/sway/config" 2>/dev/null || true
    fi
    if [ -f "${HOME}/.config/sway/config" ]; then
      # Ensure xwayland is enabled
      if ! grep -q "^xwayland " "${HOME}/.config/sway/config"; then
        echo "xwayland enable" >> "${HOME}/.config/sway/config"
      fi
      # Use foot as default terminal if available
      if command -v foot >/dev/null 2>&1; then
        sed -i 's/^set \$term .*/set $term foot/' "${HOME}/.config/sway/config" 2>/dev/null || true
      fi
      # Use wofi as default menu if available
      if command -v wofi >/dev/null 2>&1; then
        sed -i 's/^set \$menu .*/set $menu wofi --show drun/' "${HOME}/.config/sway/config" 2>/dev/null || true
      fi
      # Solid background when the sway-backgrounds wallpaper is not installed
      if [ ! -f /usr/share/backgrounds/sway/Sway_Wallpaper_Blue_1920x1080.png ]; then
        sed -i 's/^output .* bg .*/# &/' "${HOME}/.config/sway/config" 2>/dev/null || true
        echo 'output * bg #1a1a2e solid_color' >> "${HOME}/.config/sway/config"
      fi
    else
      cat > "${HOME}/.config/sway/config" << 'SWAY_CFG'
set $mod __SWAY_MOD__
set $term foot
set $menu wofi --show drun
xwayland enable
output * bg #1a1a2e solid_color

# Basic keybindings
bindsym $mod+Return exec $term
bindsym $mod+Shift+q kill
bindsym $mod+d exec $menu
bindsym $mod+Shift+c reload
bindsym $mod+Shift+e exit

# Focus navigation
bindsym $mod+Left focus left
bindsym $mod+Down focus down
bindsym $mod+Up focus up
bindsym $mod+Right focus right

bindsym $mod+Shift+Left move left
bindsym $mod+Shift+Down move down
bindsym $mod+Shift+Up move up
bindsym $mod+Shift+Right move right

# Workspaces
bindsym $mod+1 workspace number 1
bindsym $mod+2 workspace number 2
bindsym $mod+3 workspace number 3
bindsym $mod+4 workspace number 4
bindsym $mod+5 workspace number 5
bindsym $mod+Shift+1 move container to workspace number 1
bindsym $mod+Shift+2 move container to workspace number 2
bindsym $mod+Shift+3 move container to workspace number 3
bindsym $mod+Shift+4 move container to workspace number 4
bindsym $mod+Shift+5 move container to workspace number 5

# Layout management
bindsym $mod+b splith
bindsym $mod+v splitv
bindsym $mod+s layout stacking
bindsym $mod+w layout tabbed
bindsym $mod+e layout toggle split
bindsym $mod+f fullscreen
bindsym $mod+Shift+space floating toggle
bindsym $mod+space focus mode_toggle

SWAY_CFG
    fi
    # Ensure keyboard layout from XKB_DEFAULT_LAYOUT is configured unless already present
    if [ -f "${HOME}/.config/sway/config" ] \
       && ! grep -qE '^[[:space:]]*xkb_layout[[:space:]]' "${HOME}/.config/sway/config" \
       && ! grep -qE '^[[:space:]]*input[[:space:]]+("type:keyboard"|type:keyboard)[[:space:]]*\{' "${HOME}/.config/sway/config"; then
      {
        printf '\ninput "type:keyboard" {\n'
        printf '    xkb_layout "%s"\n' "${XKB_DEFAULT_LAYOUT}"
        printf '    xkb_model "%s"\n' "${XKB_DEFAULT_MODEL}"
        if [ -n "${XKB_DEFAULT_VARIANT:-}" ]; then
          printf '    xkb_variant "%s"\n' "${XKB_DEFAULT_VARIANT}"
        fi
        if [ -n "${XKB_DEFAULT_OPTIONS:-}" ]; then
          printf '    xkb_options "%s"\n' "${XKB_DEFAULT_OPTIONS}"
        fi
        printf '}\n'
      } >> "${HOME}/.config/sway/config"
    fi
  fi

  # Remove managed Waybar bars from existing configs; Waybar starts after D-Bus is ready.
  if [ -f "${HOME}/.config/sway/config" ]; then
    SWAY_MOD="${SWAY_MOD}" SWAY_MOD_CONFIGURED="${SWAY_MOD_CONFIGURED}" SWAY_CONFIG_SEEDED="${SWAY_CONFIG_SEEDED:-0}" awk '
      function flush_bar() {
        if (!has_waybar && ENVIRON["SWAY_CONFIG_SEEDED"] != "1") printf "%s", block
        block = ""
        has_waybar = 0
        in_bar = 0
        depth = 0
      }
      /^[[:space:]]*bar[[:space:]]*\{/ && !in_bar {
        in_bar = 1
        block = $0 ORS
        depth = gsub(/\{/, "{") - gsub(/\}/, "}")
        next
      }
      in_bar {
        block = block $0 ORS
        if ($0 ~ /^[[:space:]]*swaybar_command[[:space:]]+waybar([[:space:]]|$)/) has_waybar = 1
        depth += gsub(/\{/, "{") - gsub(/\}/, "}")
        if (depth <= 0) flush_bar()
        next
      }
      { print }
      END {
        if (in_bar && !has_waybar && ENVIRON["SWAY_CONFIG_SEEDED"] != "1") printf "%s", block
      }
    ' "${HOME}/.config/sway/config" > "${HOME}/.config/sway/config.tmp" \
      && mv "${HOME}/.config/sway/config.tmp" "${HOME}/.config/sway/config"
    if [ "${SWAY_CONFIG_SEEDED:-0}" = "1" ] || [ "${SWAY_MOD_CONFIGURED}" = "1" ]; then
      SWAY_MOD="${SWAY_MOD}" awk '
        $1 == "set" && $2 == "$mod" { $3 = ENVIRON["SWAY_MOD"] }
        { print }
      ' "${HOME}/.config/sway/config" > "${HOME}/.config/sway/config.tmp" \
        && mv "${HOME}/.config/sway/config.tmp" "${HOME}/.config/sway/config"
    fi
  fi

  # Sway Wayland session environment
  export XDG_CURRENT_DESKTOP=sway
  export XDG_SESSION_DESKTOP=sway
  export XDG_SESSION_TYPE=wayland
  export DESKTOP_SESSION=sway
  export GDK_BACKEND="wayland,x11"
  export QT_QPA_PLATFORM=wayland
  export CLUTTER_BACKEND=wayland
  export SDL_VIDEODRIVER=wayland
  export MOZ_ENABLE_WAYLAND=1

  # Software rendering fallback for LXC without GPU passthrough
  if [ "${KWIN_COMPOSE}" = "Q" ] || [ "${KWIN_COMPOSE}" = "QPainter" ]; then
    export WLR_RENDERER=pixman
  fi
else
  # KDE initial configuration (only if not already existing)
  mkdir -p "${HOME}/.config" "${HOME}/.local/share" "${HOME}/.config/autostart" 2>/dev/null || true

  # Configure KWin compositing & screen locking
  if [ ! -f "${HOME}/.config/kwinrc" ]; then
    if [ "${KWIN_COMPOSE}" = "O2" ] || [ "${KWIN_COMPOSE}" = "OpenGL" ]; then
      kwriteconfig6 --file "${HOME}/.config/kwinrc" --group Compositing --key Backend "OpenGL" 2>/dev/null || true
      kwriteconfig6 --file "${HOME}/.config/kwinrc" --group Compositing --key Enabled true 2>/dev/null || true
    else
      kwriteconfig6 --file "${HOME}/.config/kwinrc" --group Compositing --key Backend "QPainter" 2>/dev/null || true
      kwriteconfig6 --file "${HOME}/.config/kwinrc" --group Compositing --key Enabled false 2>/dev/null || true
    fi
  fi

  if [ ! -f "${HOME}/.config/kscreenlockerrc" ]; then
    kwriteconfig6 --file "${HOME}/.config/kscreenlockerrc" --group Daemon --key Autolock false 2>/dev/null || true
  fi

  if [ ! -f "${HOME}/.config/kxkbrc" ] || ! grep -q "^LayoutList=" "${HOME}/.config/kxkbrc" 2>/dev/null; then
    if command -v kwriteconfig6 >/dev/null 2>&1; then
      kwriteconfig6 --file "${HOME}/.config/kxkbrc" --group Layout --key LayoutList "${XKB_DEFAULT_LAYOUT}" 2>/dev/null || true
      kwriteconfig6 --file "${HOME}/.config/kxkbrc" --group Layout --key Model "${XKB_DEFAULT_MODEL}" 2>/dev/null || true
      kwriteconfig6 --file "${HOME}/.config/kxkbrc" --group Layout --key Use --type bool true 2>/dev/null || true
      if [ -n "${XKB_DEFAULT_VARIANT:-}" ]; then
        kwriteconfig6 --file "${HOME}/.config/kxkbrc" --group Layout --key VariantList "${XKB_DEFAULT_VARIANT}" 2>/dev/null || true
      fi
      if [ -n "${XKB_DEFAULT_OPTIONS:-}" ]; then
        kwriteconfig6 --file "${HOME}/.config/kxkbrc" --group Layout --key Options "${XKB_DEFAULT_OPTIONS}" 2>/dev/null || true
      fi
    fi
  fi

  if [ ! -f "${HOME}/.config/baloofilerc" ]; then
    kwriteconfig6 --file "${HOME}/.config/baloofilerc" --group "Basic Settings" --key "Indexing-Enabled" false 2>/dev/null || true
  fi

  if [ ! -f "${HOME}/.config/kwalletrc" ]; then
    kwriteconfig6 --file "${HOME}/.config/kwalletrc" --group Wallet --key Enabled --type bool false 2>/dev/null || true
    kwriteconfig6 --file "${HOME}/.config/kwalletrc" --group Wallet --key "First Use" --type bool false 2>/dev/null || true
  fi

  if [ ! -f "${HOME}/.config/xdg-desktop-portal/portals.conf" ]; then
    mkdir -p "${HOME}/.config/xdg-desktop-portal" 2>/dev/null || true
    cat > "${HOME}/.config/xdg-desktop-portal/portals.conf" << 'PORTALS_CONF'
[preferred]
default=kde
org.freedesktop.impl.portal.FileChooser=kde
PORTALS_CONF
  fi

  GTK3_INI="${HOME}/.config/gtk-3.0/settings.ini"
  mkdir -p "${HOME}/.config/gtk-3.0" 2>/dev/null || true
  if [ ! -f "${GTK3_INI}" ]; then
    cat > "${GTK3_INI}" << 'GTK3_CFG'
[Settings]
gtk-dialogs-use-header=0
GTK3_CFG
  elif ! grep -q "^gtk-dialogs-use-header=" "${GTK3_INI}" 2>/dev/null; then
    if grep -q "^\[Settings\][[:space:]]*$" "${GTK3_INI}" 2>/dev/null; then
      awk '
        /^\[Settings\][[:space:]]*$/ && !done { print; print "gtk-dialogs-use-header=0"; done=1; next }
        { print }
      ' "${GTK3_INI}" > "${GTK3_INI}.tmp" && mv "${GTK3_INI}.tmp" "${GTK3_INI}"
    else
      printf '\n[Settings]\ngtk-dialogs-use-header=0\n' >> "${GTK3_INI}"
    fi
  fi

  # Permissive clipboard rules for wl-clipboard
  KWIN_RULES_FILE="${HOME}/.config/kwinrulesrc"
  RULE_DESC="wl-clipboard support"
  if ! grep -q "$RULE_DESC" "$KWIN_RULES_FILE" 2>/dev/null; then
    if command -v kreadconfig6 >/dev/null 2>&1 && command -v kwriteconfig6 >/dev/null 2>&1; then
      RULE_ID="wl-clipboard-rule"
      count=$(kreadconfig6 --file "$KWIN_RULES_FILE" --group General --key count --default 0 2>/dev/null || echo 0)
      count=${count:-0}
      new_count=$((count + 1))
      kwriteconfig6 --file "$KWIN_RULES_FILE" --group General --key count "$new_count" 2>/dev/null || true
      existing_rules=$(kreadconfig6 --file "$KWIN_RULES_FILE" --group General --key rules 2>/dev/null || true)
      if [ -z "$existing_rules" ]; then
        kwriteconfig6 --file "$KWIN_RULES_FILE" --group General --key rules "$RULE_ID" 2>/dev/null || true
      else
        kwriteconfig6 --file "$KWIN_RULES_FILE" --group General --key rules "$existing_rules,$RULE_ID" 2>/dev/null || true
      fi
      kwriteconfig6 --file "$KWIN_RULES_FILE" --group "$RULE_ID" --key Description "$RULE_DESC" 2>/dev/null || true
      kwriteconfig6 --file "$KWIN_RULES_FILE" --group "$RULE_ID" --key wmclass "wl-(copy|paste)" 2>/dev/null || true
      kwriteconfig6 --file "$KWIN_RULES_FILE" --group "$RULE_ID" --key wmclassmatch 3 2>/dev/null || true
      kwriteconfig6 --file "$KWIN_RULES_FILE" --group "$RULE_ID" --key skiptaskbar --type bool "true" 2>/dev/null || true
      kwriteconfig6 --file "$KWIN_RULES_FILE" --group "$RULE_ID" --key skiptaskbarrule 2 2>/dev/null || true
      kwriteconfig6 --file "$KWIN_RULES_FILE" --group "$RULE_ID" --key skipswitcher --type bool "true" 2>/dev/null || true
      kwriteconfig6 --file "$KWIN_RULES_FILE" --group "$RULE_ID" --key skipswitcherrule 2 2>/dev/null || true
      kwriteconfig6 --file "$KWIN_RULES_FILE" --group "$RULE_ID" --key fsplevel 3 2>/dev/null || true
      kwriteconfig6 --file "$KWIN_RULES_FILE" --group "$RULE_ID" --key fsplevelrule 2 2>/dev/null || true
      kwriteconfig6 --file "$KWIN_RULES_FILE" --group "$RULE_ID" --key noborder --type bool "true" 2>/dev/null || true
      kwriteconfig6 --file "$KWIN_RULES_FILE" --group "$RULE_ID" --key noborderrule 2 2>/dev/null || true
    fi
  fi

  # Plasma session environment
  export XDG_CURRENT_DESKTOP=KDE
  export XDG_SESSION_TYPE=wayland
  export XDG_MENU_PREFIX=plasma-
  export KDE_FULL_SESSION=true
  export KDE_SESSION_VERSION=6
  export KDE_SESSION_UID="$(id -u)"
  export QT_QPA_PLATFORM=wayland
  export DISPLAY=:1
  export MOZ_ENABLE_WAYLAND=1
  export KWIN_WAYLAND_NO_PERMISSION_CHECKS=1
  export GTK_USE_PORTAL=1

  if [ -n "$KWIN_COMPOSE" ]; then
    export KWIN_COMPOSE
  fi

  # Source KDE workspace environment scripts if present
  for env_sh in /etc/xdg/plasma-workspace/env/*.sh "${HOME}"/.config/plasma-workspace/env/*.sh; do
    if [ -r "${env_sh}" ]; then
      . "${env_sh}"
    fi
  done

  # Global theme defaults layer & CPU rendering optimizations (shadows and translucency off when no GPU)
  mkdir -p "${HOME}/.config/kdedefaults" 2>/dev/null || true
  export XDG_CONFIG_DIRS="${HOME}/.config/kdedefaults:${XDG_CONFIG_DIRS:-/etc/xdg}"
  if [ "${HAS_GPU_NODE}" = "false" ] || [ "${KWIN_COMPOSE}" = "Q" ] || [ "${KWIN_COMPOSE}" = "QPainter" ]; then
    kwriteconfig6 --file "${HOME}/.config/kdedefaults/kwinrc" --group Plugins --key translucencyEnabled --type bool false 2>/dev/null || true
    kwriteconfig6 --file "${HOME}/.config/kdedefaults/breezerc" --group Common --key ShadowSize ShadowNone 2>/dev/null || true
  fi

  # Initialize application cache
  command -v kbuildsycoca6 >/dev/null 2>&1 && kbuildsycoca6 2>/dev/null || true
fi

# Accessibility flags for Pelorus AI navigator
if [[ "${PELORUS,,}" == "true" || "${PELORUS,,}" == "locked" ]]; then
  export QT_ACCESSIBILITY=1
  export QT_LINUX_ACCESSIBILITY_ALWAYS_ON=1
  export GTK_MODULES=gail:atk-bridge
fi

# 5. Launch nested compositor (client to wayland-1, hosting wayland-0)
# wlroots compositors (sway, labwc) pick the first FREE wayland-N socket name on their own,
# so the name is not guaranteed to be wayland-0. Remove a stale/dangling wayland-0 symlink
# left by a previous run (it would block the compositor from binding wayland-0) and
# remember which sockets exist, so the new one can be identified afterwards.
[ -L "${SOCKET_DIR}/wayland-0" ] && rm -f "${SOCKET_DIR}/wayland-0"
SOCKETS_BEFORE=" $(cd "${SOCKET_DIR}" && ls -d wayland-* 2>/dev/null | grep -v '\.lock$' | tr '\n' ' ')"
if [ "${DESKTOP_ENV_LOWER}" = "xfce" ]; then
  echo "[selkies-session] Starting Labwc nested compositor for XFCE..."
  LABWC_ARGS=()
  if [ -f "${HOME}/.config/xfce4/labwc/rc.xml" ]; then
    LABWC_ARGS+=(--config-dir "${HOME}/.config/xfce4/labwc" --config "${HOME}/.config/xfce4/labwc/rc.xml")
  fi
  WAYLAND_DISPLAY=wayland-1 labwc "${LABWC_ARGS[@]}" &
  COMPOSITOR_PID=$!
elif [ "${DESKTOP_ENV_LOWER}" = "sway" ]; then
  echo "[selkies-session] Starting Sway nested compositor..."
  SWAY_ARGS=(--unsupported-gpu)
  if [ -f "${HOME}/.config/sway/config" ]; then
    SWAY_ARGS+=(-c "${HOME}/.config/sway/config")
  fi
  WAYLAND_DISPLAY=wayland-1 sway "${SWAY_ARGS[@]}" &
  COMPOSITOR_PID=$!
  SESSION_PID=$COMPOSITOR_PID
else
  echo "[selkies-session] Starting KWin Wayland nested compositor for KDE..."
  WAYLAND_DISPLAY=wayland-1 python3 /usr/local/bin/kwin-xwayland.py &
  COMPOSITOR_PID=$!
fi

# Wait for the nested compositor socket. Normally wayland-0, but wlroots may choose another name.
APP_SOCKET_NAME="${SELKIES_APP_WAYLAND_DISPLAY:-wayland-0}"
NESTED_SOCKET=""
for _ in $(seq 1 100); do
  if [ -S "${SOCKET_DIR}/${APP_SOCKET_NAME}" ] && [[ "${SOCKETS_BEFORE}" != *" ${APP_SOCKET_NAME} "* ]]; then
    NESTED_SOCKET="${APP_SOCKET_NAME}"
    break
  fi
  for cand in "${SOCKET_DIR}"/wayland-*; do
    name="$(basename "$cand")"
    [ -S "$cand" ] || continue
    [ "$name" = "$(basename "${PIXELFLUX_SOCKET}")" ] && continue
    [[ "${SOCKETS_BEFORE}" == *" ${name} "* ]] && continue
    NESTED_SOCKET="$name"
    break
  done
  [ -n "${NESTED_SOCKET}" ] && break
  if ! kill -0 "$COMPOSITOR_PID" 2>/dev/null; then
    echo "[selkies-session] Error: Nested compositor process died unexpectedly!" >&2
    exit 1
  fi
  sleep 0.1
done

if [ -z "${NESTED_SOCKET}" ]; then
  echo "[selkies-session] Warning: nested compositor socket not detected, assuming ${APP_SOCKET_NAME}" >&2
  NESTED_SOCKET="${APP_SOCKET_NAME}"
elif [ "${NESTED_SOCKET}" != "${APP_SOCKET_NAME}" ]; then
  echo "[selkies-session] Nested compositor listens on ${NESTED_SOCKET} (expected ${APP_SOCKET_NAME}); linking ${APP_SOCKET_NAME} -> ${NESTED_SOCKET} for Selkies input/clipboard routing"
  if [ -e "${SOCKET_DIR}/${APP_SOCKET_NAME}" ] && [ ! -L "${SOCKET_DIR}/${APP_SOCKET_NAME}" ]; then
    echo "[selkies-session] Warning: ${SOCKET_DIR}/${APP_SOCKET_NAME} is occupied by another process; Selkies input may not reach this session" >&2
  else
    ln -sfn "${NESTED_SOCKET}" "${SOCKET_DIR}/${APP_SOCKET_NAME}"
  fi
else
  echo "[selkies-session] Nested compositor socket: ${NESTED_SOCKET}"
fi

export WAYLAND_DISPLAY="${NESTED_SOCKET}"

if [ "${DESKTOP_ENV_LOWER}" = "sway" ]; then
  # Resolve the nested Sway IPC socket so Waybar can connect when started externally.
  SWAYSOCK=""
  for _ in $(seq 1 50); do
    for candidate in "${SOCKET_DIR}"/sway-ipc.*.sock; do
      [ -S "${candidate}" ] || continue
      if swaymsg -s "${candidate}" -t get_version >/dev/null 2>&1; then
        SWAYSOCK="${candidate}"
        break
      fi
    done
    [ -n "${SWAYSOCK}" ] && break
    sleep 0.1
  done
  if [ -n "${SWAYSOCK}" ]; then
    export SWAYSOCK
  else
    echo "[selkies-session] Warning: Sway IPC socket was not detected; Waybar may not connect" >&2
  fi
fi

if command -v dbus-update-activation-environment >/dev/null 2>&1; then
  dbus-update-activation-environment --systemd --all 2>/dev/null \
    || dbus-update-activation-environment --all 2>/dev/null || true
fi

if [ "${DESKTOP_ENV_LOWER}" = "sway" ] && command -v waybar >/dev/null 2>&1; then
  waybar &
  WAYBAR_PID=$!
  echo "[selkies-session] Started Waybar after the Sway session environment was published (PID: ${WAYBAR_PID})"
fi

# 6. Desktop helper daemons and authentication agent
if [ "${DESKTOP_ENV_LOWER}" != "xfce" ] && [ "${DESKTOP_ENV_LOWER}" != "sway" ]; then
  command -v kcminit_startup >/dev/null 2>&1 && kcminit_startup 2>/dev/null || true
  command -v kded6 >/dev/null 2>&1 && kded6 &
  if [ -x /usr/libexec/xdg-desktop-portal-kde ] && ! pgrep -u "$(id -u)" -f '/xdg-desktop-portal-kde' >/dev/null 2>&1; then
    /usr/libexec/xdg-desktop-portal-kde &
    sleep 0.5
  fi
  if [ -x /usr/libexec/xdg-desktop-portal ] && ! pgrep -u "$(id -u)" -f '/xdg-desktop-portal($| )' >/dev/null 2>&1; then
    /usr/libexec/xdg-desktop-portal &
  fi
fi

# Notification daemon and wallpaper for Sway
if [ "${DESKTOP_ENV_LOWER}" = "sway" ]; then
  command -v mako >/dev/null 2>&1 && ! pgrep -x mako >/dev/null 2>&1 && mako &
  command -v swaybg >/dev/null 2>&1 && ! pgrep -x swaybg >/dev/null 2>&1 && swaybg -c "#1a1a2e" &
fi

# Polkit authentication agent
for polkit_agent in \
    /usr/libexec/polkit-mate-authentication-agent-1 \
    /usr/libexec/kf6/polkit-kde-authentication-agent-1 \
    /usr/lib/x86_64-linux-gnu/libexec/polkit-kde-authentication-agent-1 \
    /usr/lib/*/libexec/polkit-kde-authentication-agent-1 \
    /usr/lib/polkit-kde-authentication-agent-1 \
    /usr/lib/policykit-1-gnome/polkit-gnome-authentication-agent-1 \
    /usr/bin/lxpolkit; do
  if [ -x "$polkit_agent" ]; then
    "$polkit_agent" &
    break
  fi
done

# 7. Accessibility initialization for in-process Pelorus
if [[ "${PELORUS,,}" == "true" || "${PELORUS,,}" == "locked" ]]; then
  echo "[selkies-session] Initializing accessibility for in-process Pelorus..."

  # Enable accessibility property on D-Bus
  dbus-send --session --dest=org.a11y.Bus --type=method_call \
    --print-reply /org/a11y/bus org.freedesktop.DBus.Properties.Set \
    string:org.a11y.Status string:IsEnabled variant:boolean:true 2>/dev/null || true

  # Start at-spi2-registryd if not already running
  if ! pgrep -x at-spi2-registryd >/dev/null 2>&1; then
    for atspi in /usr/libexec/at-spi2-registryd /usr/lib/at-spi2-core/at-spi2-registryd; do
      if [ -x "$atspi" ]; then
        "$atspi" &
        break
      fi
    done
  fi

fi

# 8. Start primary Desktop Session
if [ "${DESKTOP_ENV_LOWER}" = "sway" ]; then
  echo "[selkies-session] Sway session running (PID: ${SESSION_PID})"
elif [ "${DESKTOP_ENV_LOWER}" = "xfce" ]; then
  echo "[selkies-session] Starting XFCE session (xfce4-session)..."
  xfce4-session &
  SESSION_PID=$!

  # Wait for xfce4-session to appear on D-Bus
  for _ in $(seq 1 150); do
    if dbus-send --session --print-reply --dest=org.freedesktop.DBus \
      /org/freedesktop/DBus org.freedesktop.DBus.NameHasOwner \
      string:org.xfce.SessionManager 2>/dev/null | grep -q true; then
      break
    fi
    sleep 0.1
  done
else
  # Tray icons proxy for Plasma
  command -v xembedsniproxy >/dev/null 2>&1 && xembedsniproxy &

  echo "[selkies-session] Starting plasmashell..."
  plasmashell &
  SESSION_PID=$!

  # Wait for plasmashell to appear on D-Bus
  for _ in $(seq 1 150); do
    if dbus-send --session --print-reply --dest=org.freedesktop.DBus \
      /org/freedesktop/DBus org.freedesktop.DBus.NameHasOwner \
      string:org.kde.plasmashell 2>/dev/null | grep -q true; then
      break
    fi
    sleep 0.1
  done
fi

command -v xdg-user-dirs-update >/dev/null 2>&1 && xdg-user-dirs-update 2>/dev/null || true
command -v gmenudbusmenuproxy >/dev/null 2>&1 && gmenudbusmenuproxy &
command -v xhost >/dev/null 2>&1 && xhost +si:localuser:root 2>/dev/null || true

# Autostart desktop entries
for entry in "${HOME}"/.config/autostart/*.desktop; do
  if [ -f "${entry}" ] && ! grep -q "^Hidden=true" "${entry}"; then
    entry_cmd=$(grep -m1 "^Exec=" "${entry}" | cut -d= -f2- | sed 's/ %[a-zA-Z]//g')
    if [ -n "${entry_cmd}" ]; then
      bash -c "${entry_cmd}" &
    fi
  fi
done

# Wait for primary session process to exit
wait "${SESSION_PID}"

# Cleanup
echo "[selkies-session] Desktop session terminated, cleaning up..."
[ -n "${WAYBAR_PID:-}" ] && kill "${WAYBAR_PID}" 2>/dev/null || true
kill "${COMPOSITOR_PID}" 2>/dev/null || true
[ -L "${SOCKET_DIR}/wayland-0" ] && rm -f "${SOCKET_DIR}/wayland-0"
