# selkies-lxd-wayland (Wayland + Pelorus)

High-performance installation and setup scripts for running **Selkies** WebRTC desktop streaming in native **Wayland** mode with the **Pelorus** AI navigator inside **LXC / LXD / Proxmox VE** containers.

Supports **KDE Plasma**, **XFCE**, and **Sway** as nested desktops, plus the built-in **Selkies Desktop** mode for Pelorus window geometry. Sessions run under native `systemd --user` management without Docker or nested container engines.

> [!IMPORTANT]
> **Supported operating systems only:**
> - **Debian 13 (Trixie)** — uses `lsiobase/selkies:debiantrixie-*` image from LinuxServer.io
> - **Ubuntu 26.04 LTS (Resolute Raccoon)** — uses `lsiobase/selkies:ubunturesolute-*` image from LinuxServer.io
>
> The installer detects the OS automatically and aborts with a clear error on any other distribution or version.

---

## Key Features

- **Native Wayland Streaming**: Powered by Pixelflux (Smithay compositor) listening on socket `wayland-1` via WebRTC and HTTPS.
- **Nested Compositors**:
  - **KDE Plasma**: Uses **KWin Wayland** nested client on `wayland-1`, hosting `wayland-0` and XWayland.
  - **XFCE**: Uses **Labwc** (wlroots-based stacking compositor) nested client on `wayland-1`, hosting the application socket and XWayland.
  - **Sway**: Uses **Sway** (wlroots-based i3-compatible tiling compositor) nested client on `wayland-1`, hosting the application socket and XWayland. Ships with a **Waybar** top bar and a clickable **Menu** launcher (`wofi`).
  - The application socket is normally `wayland-0`. wlroots compositors (Sway, Labwc) pick the first free `wayland-N` name themselves, so the session script detects the real name and, if it differs, links `wayland-0` to it (see [Nested compositor socket](#nested-compositor-socket)).
- **In-process Pelorus AI navigation**: Selkies 2.3.1 serves Pelorus at `/pelorus/` and `/api/pelorus` on the desktop listener and uses AT-SPI2 / D-Bus plus the Computer Use API. KDE, XFCE, and Sway retain their nested desktop model, where Pelorus has screenshots and accessibility data but no window geometry. The separate `pelorus` mode uses Selkies' built-in desktop and window manager, which supplies geometry.
- **Browser file dialogs and crisp still screens**: Selkies 2.3.1 opens supported desktop portal file dialogs in the browser and enables lossless paint-over for still screens by default. Both can be disabled with `SELKIES_FILE_DIALOGS=false` or `SELKIES_VIDEO_LOSSLESS_STILL=false`.
- **Proxmox & LXD Native**: Runs as an unprivileged or privileged LXC container; handles `systemd --user` sessions automatically even when initiated via `pct enter` or `su`.
- **Hardware GPU Acceleration & Video Decoding**:
  - Automatic `/dev/dri` device verification (`video` and `render` group IDs).
  - Intel VA-API (`intel-media-va-driver-non-free`) and AMD Mesa drivers for hardware video acceleration.
  - Software rendering fallback (`KWIN_COMPOSE=Q` with multi-threaded `llvmpipe`) when no GPU is attached.
- **Google Chrome Integration**: Optional automated installation with native Wayland flags, basic password store, and VA-API hardware decoding enabled.
- **Persistent User Applications (`proot-apps`)**: Pre-configured support for user-level rootless applications, accessible directly from the Selkies web sidebar ("Apps" menu).
- **Audio Redirection**: PipeWire audio with WirePlumber session management and `pipewire-pulse` for PulseAudio client compatibility.
- **Gamepad / Joystick Passthrough**: Ready-to-use host script to pass gamepad devices into the container.

---

## Architecture Overview

```mermaid
flowchart TD
    Browser[Browser]

    subgraph Container["LXC / LXD / Proxmox container"]
        subgraph Session["systemd --user session"]
            Selkies["Selkies 2.3.1<br/>selkies.service"]
            Web["Web client, WebSockets<br/>HTTP :3000 · HTTPS :3001"]
            Pelorus["Pelorus UI / API<br/>/pelorus/ · /api/pelorus"]
            Pixelflux["Pixelflux Wayland compositor<br/>Wayland socket: wayland-1"]
            ComputerUse["Computer Use API<br/>:5000"]

            Selkies --> Web
            Selkies --> Pelorus
            Selkies --> Pixelflux
            Selkies --> ComputerUse
        end

        subgraph Desktop["Desktop session (choose one mode)"]
            Nested["Nested compositor<br/>KDE Plasma · XFCE / Labwc · Sway"]
            AppSocket["Application Wayland socket<br/>usually wayland-0"]
            Apps["Wayland applications"]
            XWayland["XWayland"]
            BuiltIn["Selkies Desktop<br/>built-in desktop and window manager"]

            Nested --> AppSocket
            AppSocket --> Apps
            AppSocket --> XWayland
            BuiltIn --> Apps
        end

        subgraph Audio["Audio session"]
            PipeWire["PipeWire"]
            WirePlumber["WirePlumber<br/>session manager"]
            PulseCompat["pipewire-pulse<br/>PulseAudio client compatibility"]
            PipeWire --- WirePlumber
            PipeWire --- PulseCompat
        end
    end

    Browser -->|"HTTP / HTTPS :3000 / :3001"| Web
    Browser <-->|"WebRTC media"| Selkies
    Web -->|"display and input"| Pixelflux
    Pixelflux -->|"Wayland: wayland-1"| Nested
    Apps -.->|"audio via PulseAudio protocol"| PulseCompat
```

Selkies serves the browser client, HTTPS, WebSockets, and Pelorus directly. Nginx is not used.

## Requirements & Prerequisites

### 1. Supported Operating Systems & Selkies Images

The installer detects the OS automatically from `/etc/os-release` and selects the matching pinned LinuxServer.io image containing Selkies 2.3.1. Only the following combinations are supported:

| OS | Selkies Image |
|---|---|
| **Debian 13 (Trixie)** | `lsiobase/selkies:debiantrixie-373b7f50-ls158` |
| **Ubuntu 26.04 LTS (Resolute Raccoon)** | `lsiobase/selkies:ubunturesolute-e3b5c547-ls65` |

> [!NOTE]
> Any other OS version causes an immediate error with a list of supported systems. You can override the auto-detected image by passing `SELKIES_IMAGE=<image:tag>` as an environment variable.

The installer verifies the extracted bundle reports Selkies 2.3.1 before copying it into the system.

### 2. Supported Environments
- **Host**: Proxmox VE, LXD, or vanilla LXC.
- **CPU Architectures**: `x86_64` (AMD64) or `aarch64` (ARM64). *Note: Google Chrome installation is available on `x86_64` only.*

### 3. OS-Specific Package Notes

#### Debian 13 (Trixie)
- Enables the `non-free` APT component for `intel-media-va-driver-non-free` (Intel VA-API).
- Uses `firefox-esr` from the main Debian repository.

#### Ubuntu 26.04 LTS (Resolute Raccoon)
- Enables the `universe` and `restricted` APT components for GPU and VA-API drivers.
- Intel VA-API uses `intel-media-va-driver` (no `-non-free` suffix; available in `restricted`).
- For XFCE installations, adds the **Mozilla Team PPA** (`ppa:mozillateam/ppa`) with APT pin priority 1001 to install a proper Firefox `.deb` instead of the default Snap redirect.
- `plasma-welcome` exclusion marker is omitted (package does not exist in Ubuntu 26.04).

### 4. Proxmox VE Container Configuration
For Proxmox VE containers, ensure `nesting` and `keyctl` features are enabled (required for `systemd --user` session bus and lingering):

```bash
pct set <CTID> --features nesting=1,keyctl=1
pct reboot <CTID>
```

### 5. Interactive Host Installers

The host installers create a fresh Debian 13 system container, configure it for Selkies, and launch `setup.sh` inside it. Run the matching script as root on the virtualization host:

```bash
# Proxmox VE
bash proxmox-install.sh

# Incus (the daemon must already be initialized with a default profile)
bash incus-install.sh
```

The wizard asks for the container name/ID, desktop, CPU count, RAM, disk size, and network bridge. It supports DHCP or a static IPv4 address on Proxmox. GPU choices are limited to hardware detected on the host: Intel or NVIDIA. The scripts map the selected GPU devices into the new container; the host must already have the appropriate kernel driver loaded. Incus uses its NVIDIA runtime to pass host NVIDIA libraries into the instance. On Proxmox, NVIDIA user-space driver libraries must also be available inside the container and compatible with the host driver.

### 6. GPU Acceleration (Optional)

By default, the installer configures software rendering (`KWIN_COMPOSE=Q`) with multi-threaded `llvmpipe` / `pixman`, ensuring smooth execution on CPU-only hosts. Software rendering at large resolutions (e.g. a full-size browser window) can make the cursor feel laggy; a GPU render node or a smaller resolution helps.

If GPU passthrough is desired:
- **LXD**:
  ```bash
  lxc config device add <container_name> gpu gpu
  ```
- **Proxmox VE**: Map the DRM devices into the container with the `dev<N>` option in `/etc/pve/lxc/<CTID>.conf`, using the group IDs of `render` and `video` **inside the container** (`getent group render video`), then restart the container:
  ```
  dev0: /dev/dri/renderD128,gid=<render gid>
  dev1: /dev/dri/card0,gid=<video gid>
  ```
- The installer automatically validates `/dev/dri` permissions and GID mapping during installation.
- Switch to GPU rendering by setting `KWIN_COMPOSE=O2` in `~/.config/selkies/selkies.env`, then `systemctl --user restart selkies`. For Sway and Labwc this only means that `WLR_RENDERER=pixman` is no longer forced; wlroots then selects the GPU renderer itself. You can pin the device with `WLR_RENDER_DRM_DEVICE=/dev/dri/renderD128`.
- Verify that the compositor uses the GPU (Sway example):
  ```bash
  ls -l /proc/$(pgrep -x sway)/fd | grep dri
  ```

### Nested compositor socket

Selkies (Pixelflux) owns `wayland-1`. The desktop compositor runs nested on it and creates a socket of its own, which Selkies uses to route input and clipboard (`SELKIES_APP_WAYLAND_DISPLAY`, default `wayland-0`).

KWin can be given a fixed socket name, but wlroots compositors (Sway, Labwc) take the first free `wayland-N`, which is not always `wayland-0`. `selkies-startwm-wayland.sh` therefore:

1. waits until `wayland-1` actually accepts connections (a stale socket file can remain while Selkies restarts),
2. snapshots the existing sockets before starting the compositor and detects the new one afterwards,
3. exports the real name as `WAYLAND_DISPLAY` for the session, and
4. if the name differs from `SELKIES_APP_WAYLAND_DISPLAY`, creates a symlink `wayland-0 -> wayland-N` (removed again when the session ends).

You will see this in `journalctl --user -u selkies`, e.g. `Nested compositor listens on wayland-2 (expected wayland-0); linking wayland-0 -> wayland-2`, and `ls -l "$XDG_RUNTIME_DIR"/wayland-*` shows the symlink.

### Sway desktop notes

- Sway is a tiling compositor. The generated setup provides a Waybar top bar with a **Menu** button (`wofi --show drun`); `Alt+D` opens the same launcher and `Alt+Enter` opens `foot` by default. Set `SWAY_MOD=Mod4` in `~/.config/selkies/selkies.env` to use the Super key instead.
- Waybar starts after the nested Sway socket and D-Bus activation environment are ready. The Sway portal configuration selects GTK and disables the WLR screen capture portals, which require PipeWire.
- The installer preserves existing Sway configuration. Pelorus is enabled by default in Sway and can be disabled with `SELKIES_PELORUS=false` in `~/.config/selkies/selkies.env`.
- The nested desktop model is retained for KDE, XFCE, and Sway. Selkies 2.3.1's in-process Pelorus therefore has no window geometry in these sessions; its page, screenshots, and accessibility tree remain available where Pelorus is enabled.
- To enable Pelorus window geometry, rerun `bash setup.sh pelorus`. This uses the Selkies Desktop shell and its built-in window manager instead of starting a nested KDE, XFCE, or Sway session.
- To change desktop environment, rerun `bash setup.sh kde|xfce|sway|pelorus`.

---

## Installation

### Quick Start

Inside the LXC container as a regular user with `sudo` permissions (or as root; `setup.sh` will automatically switch to the designated user):

```bash
git clone https://github.com/TranceEX/selkies-lxd-wayland.git
cd selkies-lxd-wayland
bash setup.sh
```

During interactive execution, the installer detects any already installed desktop environment and prompts you for:
1. **Desktop Environment & Installation Mode**:
   - `1` for KDE Plasma full install (default)
   - `2` for XFCE full install
   - `3` for Sway full install
   - `4` for Selkies Desktop with Pelorus window geometry
   - `5` for Selkies only using existing KDE Plasma (skips desktop packages)
   - `6` for Selkies only using existing XFCE (skips desktop packages)
   - `7` for Selkies only using existing Sway (skips desktop packages)
2. **Google Chrome**: Option to install Google Chrome with Wayland & VA-API acceleration (x86_64 only).

All installation output is mirrored in real time to `/tmp/selkies-lxd-wayland-install.log`.

---

### Command-Line Arguments & Non-Interactive Usage

You can automate installation or select options via command-line arguments:

```bash
# Install KDE Plasma with Google Chrome
bash setup.sh kde --with-chrome

# Install XFCE without Google Chrome
bash setup.sh xfce --no-chrome

# Install Sway (Wayland tiling compositor)
bash setup.sh sway

# Install Selkies Desktop with Pelorus window geometry
bash setup.sh pelorus

# Install Selkies only for an already installed desktop (skips DE package downloads)
bash setup.sh kde --selkies-only
bash setup.sh sway --selkies-only
# or auto-detect installed desktop:
bash setup.sh --selkies-only

# Install only required system packages and dependencies (skips Selkies & services)
bash setup.sh kde --packages-only

# Repair or reconfigure only systemd --user services without reinstalling packages
bash setup.sh --services-only

# Update existing installation (automatically cleans previous Selkies components)
bash setup.sh

# Reconfigure or install without cleaning previous components
bash setup.sh --no-cleanup
```

#### Available CLI Arguments:
| Argument | Description |
|---|---|
| `kde` / `xfce` / `sway` / `pelorus` | Selects target desktop (`pelorus` uses Selkies' built-in desktop and window manager for Pelorus geometry). |
| `--with-chrome` | Automatically installs Google Chrome (x86_64 only) with hardware decoding. |
| `--no-chrome` | Skips Google Chrome installation prompt. |
| `--selkies-only` | Installs Selkies streaming components and services only, skipping desktop environment packages (for systems with an already installed desktop). |
| `--packages-only` | Installs only required system packages and dependencies, then exits (skips Selkies image extraction, services, and configuration). |
| `--services-only` | Skips package downloads and only writes service files and configuration. |
| `--fix-session` | Diagnoses and repairs the `systemd --user` session bus, then exits. |
| `--no-cleanup` | Skips automatic removal of previous Selkies components during reinstallation or update. |

#### Supported Environment Variables:

| Variable | Default | Description |
|---|---|---|
| `DESKTOP_ENV` | `kde` | Target desktop environment (`kde`, `xfce`, `sway`, or `pelorus`). |
| `INSTALL_CHROME` | `no` | Install Google Chrome (`yes` or `no`). |
| `SELKIES_ONLY` | `0` | Use an already installed desktop without installing desktop packages. |
| `PACKAGES_ONLY` | `0` | Install system packages only. |
| `SERVICES_ONLY` | `0` | Reconfigure services without installing packages or the image. |
| `SKIP_CLEANUP` | `0` | Preserve existing installed components during reconfiguration. |
| `PASSWORD` | *(empty)* | Sets Selkies HTTP Basic Authentication; stored in a mode-0600 password file. |
| `SETUP_USER` | *(auto)* | Target username when setup is run as root. |
| `CUSTOM_PORT` | `3000` | Legacy alias for the direct Selkies HTTP listener. |
| `CUSTOM_HTTPS_PORT` | `3001` | Legacy alias for the direct Selkies HTTPS listener. |
| `DISABLE_IPV6` | `true` | Preserves the old bind policy: true binds Selkies to IPv4 (`0.0.0.0`), false uses the public dual-stack listener. |
| `SELKIES_PORT` | `3000` | HTTP listener port. |
| `SELKIES_HTTPS_PORT` | `3001` | HTTPS listener port. |
| `SUBFOLDER` | *(unset)* | Legacy alias for `SELKIES_SUBFOLDER`, the optional application URL prefix. |
| `SELKIES_PELORUS` | `true` | Enables the in-process Pelorus feature for KDE, XFCE, or Sway; set to `false` to disable it. |
| `HARDEN_DESKTOP` | `false` | Disables file transfers and web command execution when true. |
| `SELKIES_FILE_TRANSFERS` | `upload,download` | Selects enabled file transfer actions. |
| `SELKIES_FILE_DIALOGS` | `true` | Answers supported desktop portal open/save dialogs in the browser. Uses the enabled upload/download directions; GTK and KDE apps may need their portal integration enabled. Set to `false` to disable. |
| `SELKIES_VIDEO_LOSSLESS_STILL` | `true` | Adds exact-pixel paint-over for supported still-screen captures. Some capture paths, including zero-copy, cannot provide paint-over; set to `false` to disable. |
| `SELKIES_IMAGE` | OS-specific pinned 2.3.1 image | Override the image selected for the detected OS; setup verifies its bundled Selkies version. |

---

## Google Chrome Installer (`install-chrome.sh`)

Google Chrome can be installed either via `setup.sh --with-chrome` or standalone using `install-chrome.sh`:

```bash
bash install-chrome.sh
```

### Highlights:
- Configures Chrome policies at `/etc/opt/chrome/policies/managed/default.json` and flag overrides at `~/.config/chrome-flags.conf`.
- Enables native Wayland windowing (`--ozone-platform-hint=auto` / `--ozone-platform=wayland`).
- Enables VA-API hardware video decoding (`--enable-features=VaapiVideoDecodeLinuxGL,VaapiVideoDecoder`).
- Sets `--password-store=basic` to prevent keyring prompts on headless/nested sessions.
- Use `bash install-chrome.sh --flags-only` to refresh configuration files without reinstalling apt packages.

---

## Application Management with `proot-apps`

The environment comes pre-configured with [proot-apps](https://github.com/linuxserver/proot-apps), enabling persistent rootless software installation:

1. **Selkies Web Sidebar**:
   - Applications installed via `proot-apps` appear under the **Apps** menu in the Selkies web interface.
   - Powered by `selkies-proot` integration in `/usr/local/bin/selkies-proot`.
2. **Command-Line Usage**:
   ```bash
   # List available applications
   proot-apps list

   # Install an application (e.g., FileZilla, Blender, LibreOffice)
   proot-apps install filezilla

   # Downloads resume automatically if the connection is interrupted
   proot-apps install antigravity

   # Launch an installed application
   proot-apps run filezilla
   ```
3. **Resumable Downloads**:
   - This project installs its bundled `proot-apps` script instead of the copy included in the LinuxServer.io image. It resumes interrupted downloads and verifies each archive's SHA-256 digest before extraction.

---

## Configuration (`~/.config/selkies/selkies.env`)

The installer migrates existing settings and preserves unrelated values. Changes take effect after restarting `selkies.service`.

### Core Variables

| Section | Variable | Default | Description |
|---|---|---|---|
| **Desktop** | `DESKTOP_ENVIRONMENT` | `kde` | `kde`, `xfce`, `sway`, or `pelorus`. |
| | `SWAY_MOD` | `Mod1` | Sway modifier key: `Mod1` (Alt) or `Mod4` (Super). |
| | `SELKIES_WM` | `false` | `true` in `pelorus` mode to use Selkies' built-in window manager; false for nested KDE, XFCE, and Sway. |
| | `SELKIES_DESKTOP` | `false` | `true` in `pelorus` mode to start Selkies' built-in desktop shell. |
| | `SELKIES_WAYLAND` | `true` | Enables Selkies' Wayland backend. |
| | `SELKIES_WAYLAND_SOCKET_INDEX` | `1` | Uses the capture socket at `wayland-1`; `wayland-0` remains available to the nested desktop. |
| | `SELKIES_APP_WAYLAND_DISPLAY` | `wayland-0` | Nested desktop socket in KDE/XFCE/Sway; `wayland-1` in Pelorus mode. |
| **HTTP/HTTPS** | `SELKIES_PORT` | `3000` | Direct HTTP listener. |
| | `SELKIES_HTTPS_PORT` | `3001` | Direct HTTPS listener. |
| | `SELKIES_HTTPS_CERT` / `SELKIES_HTTPS_KEY` | snakeoil certificate | TLS certificate and private key paths. |
| | `SELKIES_SUBFOLDER` | *(unset)* | Optional URL prefix, for example `/desktop`. |
| | `SELKIES_ENABLE_BASIC_AUTH` | `false` | Enabled by setup when a password is supplied or a managed password file exists. |
| **Streaming** | `SELKIES_ENCODER` | `h264enc` | Video encoder. |
| | `SELKIES_FRAMERATE` | `60` | Target stream frame rate. |
| | `SELKIES_FILE_TRANSFERS` | `upload,download` | Enables file transfers in the web client. |
| | `SELKIES_FILE_DIALOGS` | `true` | Uses the browser for supported desktop portal open/save dialogs; requires the corresponding upload/download direction to be enabled. GTK and KDE applications may need portal integration enabled. |
| | `SELKIES_VIDEO_LOSSLESS_STILL` | `true` | Enables exact-pixel paint-over on supported still-screen capture paths. Zero-copy capture cannot provide paint-over. |
| | `SELKIES_COMMAND_ENABLED` | `true` | Enables the Apps/Launcher sidebar commands. |
| **Pelorus** | `SELKIES_PELORUS` | `true` | Enables Pelorus within the Selkies process for every mode; set to `false` to disable it. |
| **Diagnostics** | `SELKIES_DEBUG` | `true` | Enables Selkies debug diagnostics. The user service writes stdout/stderr to `/var/log/pelorus/selkies.log`. |
| | `SELKIES_PELORUS_PROVIDER` / `SELKIES_PELORUS_ENDPOINT` | Ollama / `http://localhost:11434/v1` | LLM provider configuration. |
| | `SELKIES_PELORUS_MODEL` / `SELKIES_PELORUS_API_KEY` | `gemma4:12b` / empty | Model and optional provider credential. |
| **Computer Use** | `SELKIES_COMPUTER_USE_BIND` | `5000` | Computer Use API bind port. |
| | `SELKIES_COMPUTER_USE_TOKEN` | *(auto-generated)* | Bearer token protecting Computer Use. |

---

### Pelorus logging

The installer stores Selkies service diagnostics in `/var/log/pelorus/selkies.log`, enables `SELKIES_DEBUG=true` by default, and installs a logrotate rule for `*.log` files in that directory. Rotated logs are compressed and retained indefinitely (`rotate -1`); remove old archives manually if storage needs to be reclaimed. Files are readable only by the session user.

This file is a process log, not a Pelorus conversation transcript. The bundled Selkies/Pelorus source currently provides no documented server-side option to persist prompts, visible model responses, tool calls, results, or screenshots to `/var/log/pelorus/data.log`. Capturing that activity requires adding and maintaining instrumentation in the upstream Selkies/Pelorus source and installing a custom versioned bundle. Private model chain-of-thought is not exposed as a supported transcript; a future activity log should record only user prompts, visible responses, tool activity/results, errors, and artifact references, with credentials redacted.

## Security Notice

- Selkies serves the desktop over HTTP and HTTPS directly. Set `PASSWORD` during setup to enable HTTP Basic Authentication.
- The **Computer Use API** on port `5000` permits simulated input and screen capture and is protected by `SELKIES_COMPUTER_USE_TOKEN`. Do not expose it directly to untrusted networks.
- HTTPS uses a self-signed snakeoil certificate by default; configure `SELKIES_HTTPS_CERT` and `SELKIES_HTTPS_KEY` to use your own certificate.

Recommended setup:

```bash
PASSWORD='YourStrongPassword' bash setup.sh
```

---

## Gamepad / Joystick Passthrough

To use physical controllers (Xbox, DualShock, generic USB joysticks) inside the container:

Run the included helper script on the **LXD / Proxmox host** before starting your session:

```bash
bash 00-lxd-host-joystick.sh <container_name>
```

This maps `/dev/input/js0-3` and `/dev/input/event1000-1003` into the container with appropriate permissions.

---

## Access URLs

| Interface | URL |
|---|---|
| **Selkies Desktop (HTTPS)** | `https://<container_ip>:3001/` |
| **Selkies Desktop (HTTP)** | `http://<container_ip>:3000/` |
| **Pelorus AI Navigator** | `https://<container_ip>:3001/pelorus/` |

---

## Verification & Troubleshooting

### Service Verification Commands

```bash
systemctl --user status selkies pipewire pipewire-pulse wireplumber
journalctl --user -u selkies -n 80 --no-pager
ls -l "$XDG_RUNTIME_DIR"/wayland-*
ss -ltnp | grep -E ':(3000|3001|5000)\b'
curl -skI https://localhost:3001/
curl -skI https://localhost:3001/pelorus/
```

The Selkies page and Pelorus are served by the same process and listener. The Computer Use API uses the separate port 5000.

### Common Issues & Solutions

- **Failed to start a systemd user session:** run `bash setup.sh --fix-session` and ensure Proxmox nesting and keyctl are enabled.
- **Black screen:** check `KWIN_COMPOSE=Q` for CPU rendering and inspect `journalctl --user -u selkies`.
- **Nested compositor cannot connect:** inspect Wayland sockets with `ls -l "$XDG_RUNTIME_DIR"/wayland-*`; `wayland-1` belongs to Selkies and the nested compositor socket is normally `wayland-0`.
- **Pelorus has no window geometry in KDE, XFCE, or Sway:** expected with the preserved nested desktop model (`SELKIES_WM=false`). Pelorus still serves its UI and can use screenshots and accessibility data.
- **Pelorus geometry mode:** use `bash setup.sh pelorus`; confirm the log reports the built-in Selkies WM and that the session uses `SELKIES_WM=true` and `SELKIES_DESKTOP=true`.
- **Authentication prompt does not work:** rerun setup with `PASSWORD=...`; the password is stored in `~/.config/selkies/basic-auth-password` with mode 0600.
- **HTTPS certificate warning:** the default snakeoil certificate is self-signed; configure a trusted certificate using `SELKIES_HTTPS_CERT` and `SELKIES_HTTPS_KEY`.
- **Missing audio:** confirm PipeWire and WirePlumber are active with `systemctl --user status pipewire pipewire-pulse wireplumber`, then inspect devices with `pactl list short sinks` and `pactl list short sources`.

For a concise service checklist, see [troubleshoot.txt](troubleshoot.txt).

---

## License & Acknowledgements

This project is licensed under the **GNU General Public License v3.0 (GPL-3.0)**. See the [LICENSE](LICENSE) file for full details.

### Acknowledgements

This project builds upon, adapts, and integrates open-source components developed by the [LinuxServer.io](https://www.linuxserver.io/) team:
- **Pelorus** ([docker-pelorus](https://github.com/linuxserver/docker-pelorus))
- **Selkies Base Image** ([docker-baseimage-selkies](https://github.com/linuxserver/docker-baseimage-selkies))
- **proot-apps** ([proot-apps](https://github.com/linuxserver/proot-apps))

Special thanks to LinuxServer.io and the open-source community for their foundational work.
