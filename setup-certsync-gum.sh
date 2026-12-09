#!/usr/bin/env bash
set -euo pipefail

# =============================================================
#  TacticalRMM -> Nginx Certificate Sync Installer
#  Single-file installer. Run on the TacticalRMM server.
#
#  Supports:
#    - Nginx Proxy Manager (bare metal)
#    - Nginx Proxy Manager (Docker)
#    - Generic nginx-based reverse proxies
#
#  How it works:
#    1. Detects your certificate domain from local Certbot lineages
#    2. Deploys a small probe to the proxy host that asks nginx
#       itself (nginx -T) where the certs for your domain live
#    3. Installs a Certbot deploy hook that re-probes and syncs
#       the renewed cert on every renewal
# =============================================================

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LOG_FILE=$(mktemp /tmp/certsync-install.XXXXXX.log)
TEMP_DIR=$(mktemp -d)
cleanup() {
  rm -rf "$TEMP_DIR"
  tput cnorm 2>/dev/null || true
}
trap cleanup EXIT

# ---------- Privilege handling ----------
SUDO="sudo"
[[ $EUID -eq 0 ]] && SUDO=""

# ---------- UI capability detection ----------
HAS_TTY=0
[[ -t 0 && -t 1 ]] && HAS_TTY=1

# TUI backend: gum (charmbracelet) — styled inline prompts instead of
# fullscreen dialogs. Falls back to plain prompts when gum is absent.
# Install on Debian/Ubuntu:
#   sudo mkdir -p /etc/apt/keyrings
#   curl -fsSL https://repo.charm.sh/apt/gpg.key | sudo gpg --dearmor -o /etc/apt/keyrings/charm.gpg
#   echo "deb [signed-by=/etc/apt/keyrings/charm.gpg] https://repo.charm.sh/apt/ * *" | sudo tee /etc/apt/sources.list.d/charm.list
#   sudo apt update && sudo apt install gum
HAS_GUM=0
if [[ $HAS_TTY -eq 1 ]] && command -v gum >/dev/null 2>&1; then
  HAS_GUM=1
fi

# Box width: track the terminal, but keep at least 72 usable text columns
# (messages are hand-wrapped at ~72 chars) and don't sprawl on wide screens.
TERM_COLS=$(tput cols 2>/dev/null || echo 80)
UI_WIDTH=$(( TERM_COLS - 6 ))
(( UI_WIDTH > 80 )) && UI_WIDTH=80
(( UI_WIDTH < 60 )) && UI_WIDTH=60

# Fancy glyphs only when the console speaks UTF-8 (bare server consoles often don't)
if [[ "${LC_ALL:-}${LANG:-}" == *[Uu][Tt][Ff]?8* ]]; then
  SPIN_FRAMES=('⠋' '⠙' '⠹' '⠸' '⠼' '⠴' '⠦' '⠧' '⠇' '⠏')
  OK_MARK="✔" BAD_MARK="✘" ARROW="➜"
else
  SPIN_FRAMES=('|' '/' '-' '\')
  OK_MARK="OK" BAD_MARK="!!" ARROW="->"
fi

if [[ $HAS_TTY -eq 1 ]] && command -v tput >/dev/null 2>&1 && [[ $(tput colors 2>/dev/null || echo 0) -ge 8 ]]; then
  C_CYAN=$(tput setaf 6) C_GREEN=$(tput setaf 2) C_RED=$(tput setaf 1)
  C_YELLOW=$(tput setaf 3) C_BOLD=$(tput bold) C_DIM=$(tput dim) C_RESET=$(tput sgr0)
else
  C_CYAN="" C_GREEN="" C_RED="" C_YELLOW="" C_BOLD="" C_DIM="" C_RESET=""
fi

# ---------- UI primitives ----------
banner() {
  [[ $HAS_TTY -eq 1 ]] && clear 2>/dev/null || true
  printf '%s%s' "$C_CYAN" "$C_BOLD"
  cat <<'BANNER'
   ______          __     _____
  / ____/__  _____/ /_   / ___/__  ______  _____
 / /   / _ \/ ___/ __/   \__ \/ / / / __ \/ ___/
/ /___/  __/ /  / /_    ___/ / /_/ / / / / /__
\____/\___/_/   \__/   /____/\__, /_/ /_/\___/
                            /____/
BANNER
  printf '%s' "$C_RESET"
  printf '%s  TacticalRMM %s Nginx Reverse Proxy : Zero-Touch Cert Renewals%s\n' "$C_DIM" "$ARROW" "$C_RESET"
  printf '%s  ===========================================================%s\n\n' "$C_DIM" "$C_RESET"
}

die() {
  printf '\n%s%s %s%s\n' "$C_RED" "$BAD_MARK" "$*" "$C_RESET" >&2
  exit 1
}

on_error() {
  local rc=$?
  tput cnorm 2>/dev/null || true
  printf '\n%s%s Installation failed (exit %d).%s\n' "$C_RED" "$BAD_MARK" "$rc" "$C_RESET" >&2
  if [[ -s $LOG_FILE ]]; then
    printf '%sLast log lines:%s\n' "$C_YELLOW" "$C_RESET" >&2
    tail -n 15 "$LOG_FILE" >&2
  fi
  printf 'Full log: %s\n' "$LOG_FILE" >&2
}
trap on_error ERR

info() { printf ' %s%s%s %s\n' "$C_CYAN" "$ARROW" "$C_RESET" "$*"; }
good() { printf ' %s%s%s %s\n' "$C_GREEN" "$OK_MARK" "$C_RESET" "$*"; }

# Run a command behind an animated spinner; output is captured to the log.
run_step() {
  local msg="$1"; shift
  if [[ $HAS_TTY -eq 1 ]]; then
    "$@" >>"$LOG_FILE" 2>&1 &
    local pid=$! i=0
    tput civis 2>/dev/null || true
    while kill -0 "$pid" 2>/dev/null; do
      printf '\r %s%s%s %s ' "$C_CYAN" "${SPIN_FRAMES[$((i % ${#SPIN_FRAMES[@]}))]}" "$C_RESET" "$msg"
      i=$((i + 1))
      sleep 0.12
    done
    tput cnorm 2>/dev/null || true
    if wait "$pid"; then
      printf '\r %s%s%s %s \n' "$C_GREEN" "$OK_MARK" "$C_RESET" "$msg"
    else
      printf '\r %s%s%s %s \n' "$C_RED" "$BAD_MARK" "$C_RESET" "$msg"
      return 1
    fi
  else
    info "$msg"
    "$@" >>"$LOG_FILE" 2>&1
  fi
}

# Render a styled gum box to the terminal (helper for ui_msg/ui_alert/ui_confirm).
# $1=border-color $2=title-color $3=title $4=message
gum_box() {
  gum style --border rounded --border-foreground "$1" --padding "1 3" --margin "1 1" --width "$UI_WIDTH" \
    "$(gum style --bold --foreground "$2" "$3")" "" "$4"
}

ui_input() { # $1=title $2=prompt $3=default -> stdout
  if [[ $HAS_GUM -eq 1 ]]; then
    gum style --bold --foreground 6 --margin "1 1 0 1" "$1" >&2
    gum input --header "$2" --value "${3:-}" --width $(( UI_WIDTH - 8 )) \
      --header.foreground 7 --cursor.foreground 6
  else
    local v
    read -rp "$2 [${3:-}]: " v
    printf '%s' "${v:-$3}"
  fi
}

ui_msg() { # $1=title $2=message
  if [[ $HAS_GUM -eq 1 ]]; then
    gum_box 6 6 "$1" "$2"
    # read || true: Enter-to-continue must never abort the installer
    read -rsp "  Press Enter to continue..." _ </dev/tty || true
    printf '\n'
  else
    printf '\n%s%s%s\n%s\n\n' "$C_BOLD" "$1" "$C_RESET" "$2"
  fi
}

# High-visibility warning. Thick red border + red bold text so it reads
# as a STOP, not a routine notice.
ui_alert() { # $1=title $2=message
  if [[ $HAS_GUM -eq 1 ]]; then
    gum style --border thick --border-foreground 1 --padding "1 3" --margin "1 1" --width "$UI_WIDTH" \
      "$(gum style --bold --foreground 3 --background 1 "  $1  ")" "" \
      "$(gum style --foreground 1 --bold "$2")"
    read -rsp "  Press Enter to continue..." _ </dev/tty || true
    printf '\n'
  else
    printf '\n%s%s' "$C_RED" "$C_BOLD"
    printf '############################################################\n'
    printf '##  %s\n' "$1"
    printf '############################################################%s\n' "$C_RESET"
    printf '%s\n\n' "$2"
  fi
}

ui_confirm() { # $1=title $2=message [$3=yes-label [$4=no-label]] -> exit status
  local yes_lbl="${3:-Yes}" no_lbl="${4:-No}"
  if [[ $HAS_GUM -eq 1 ]]; then
    gum_box 6 6 "$1" "$2"
    gum confirm "$1" --affirmative "$yes_lbl" --negative "$no_lbl" \
      --prompt.foreground 6 --selected.background 6
  else
    local v
    printf '\n%s\n' "$2"
    read -rp "$yes_lbl / $no_lbl [y/N]: " v
    [[ "$v" =~ ^[Yy] ]]
  fi
}

ui_radiolist() { # $1=title $2=prompt $3=default_tag, then tag/desc pairs -> stdout
  local title=$1 prompt=$2 default=$3
  shift 3
  if [[ $HAS_GUM -eq 1 ]]; then
    local lines=() tag desc def_line="" sel
    while (($#)); do
      tag=$1 desc=$2
      shift 2
      lines+=("$(printf '%-16s %s' "$tag" "$desc")")
      [[ "$tag" == "$default" ]] && def_line="${lines[-1]}"
    done
    gum style --bold --foreground 6 --margin "1 1 0 1" "$title" >&2
    local args=(--header "$prompt" --cursor "> " --height 10
                --header.foreground 7 --cursor.foreground 6)
    [[ -n "$def_line" ]] && args+=(--selected "$def_line")
    sel=$(printf '%s\n' "${lines[@]}" | gum choose "${args[@]}") || return 1
    # the tag is the first whitespace-delimited field of the chosen line
    printf '%s' "${sel%% *}"
  else
    local tags=() descs=() sel j
    while (($#)); do
      tags+=("$1") descs+=("$2")
      shift 2
    done
    printf '\n%s\n' "$prompt" >&2
    for j in "${!tags[@]}"; do
      printf '  %d) %-18s %s\n' "$((j + 1))" "${tags[j]}" "${descs[j]}" >&2
    done
    while :; do
      read -rp "Select 1-${#tags[@]} [default: $default]: " sel
      if [[ -z "$sel" ]]; then printf '%s' "$default"; return 0; fi
      if [[ "$sel" =~ ^[0-9]+$ ]] && ((sel >= 1 && sel <= ${#tags[@]})); then
        printf '%s' "${tags[$((sel - 1))]}"
        return 0
      fi
      echo "Invalid selection." >&2
    done
  fi
}

# ---------- Remote helpers ----------
remote() { # $1 = command string to run on the proxy host
  ssh -i "$KEY_PATH" -o BatchMode=yes -o ConnectTimeout=15 "$NGINX_USER@$NGINX_IP" "$1"
}
remote_copy() { # scp wrapper
  scp -q -i "$KEY_PATH" -o BatchMode=yes "$@"
}

# ---------- Local certificate helpers ----------
# Inspect the selected lineage's cert and set LOCAL_EXPIRED / CERT_STATUS_LINE
# / ENDDATE. LOCAL_EXPIRED=1 means "do not sync" (expired OR missing).
check_local_cert() {
  LOCAL_CERT="/etc/letsencrypt/live/$LINEAGE_NAME/cert.pem"
  if $SUDO test -f "$LOCAL_CERT"; then
    ENDDATE=$($SUDO openssl x509 -enddate -noout -in "$LOCAL_CERT" 2>/dev/null | cut -d= -f2)
    if $SUDO openssl x509 -checkend 0 -noout -in "$LOCAL_CERT" >/dev/null 2>&1; then
      local end_epoch days
      end_epoch=$(date -d "$ENDDATE" +%s 2>/dev/null || echo 0)
      days=$(( (end_epoch - $(date +%s)) / 86400 ))
      LOCAL_EXPIRED=0
      CERT_STATUS_LINE="Local cert   : VALID — expires $ENDDATE ($days days left)"
    else
      LOCAL_EXPIRED=1
      CERT_STATUS_LINE="Local cert   : *** EXPIRED *** ($ENDDATE)"
    fi
  else
    LOCAL_EXPIRED=1
    ENDDATE=""
    CERT_STATUS_LINE="Local cert   : *** NOT PRESENT *** ($LOCAL_CERT)"
  fi
}

# Guide the user through a manual DNS-01 wildcard issuance/renewal. Certbot's
# --manual mode is interactive (it prints a TXT record and waits), so this
# must run on the real TTY — never inside a TUI widget. Returns 0 on a fresh,
# valid cert; non-zero otherwise.
guided_renew() {
  local email domains
  email=$(ui_input "ACME Email" "Email for Let's Encrypt (expiry notices, account recovery):" "${ACME_EMAIL:-}") || return 1
  [[ -n "$email" ]] || { ui_msg "Required" "An email address is required to issue a certificate."; return 1; }
  ACME_EMAIL="$email"
  domains=$(ui_input "Domains" "Domains to include (-d). Wildcard needs DNS-01:" "*.$BASE_DOMAIN") || return 1
  [[ -n "$domains" ]] || return 1

  # Build certbot -d args from the (possibly multi) domain string.
  # Disable globbing so the wildcard '*.domain' is never expanded against cwd.
  local d dargs=()
  set -f
  for d in $domains; do dargs+=(-d "$d"); done
  set +f

  ui_msg "Manual DNS Challenge — How It Works" "Certbot will now run INTERACTIVELY in this terminal.

For each domain it will print a line like:

  _acme-challenge.$BASE_DOMAIN  TXT  \"<random-value>\"

Steps:
  1. Log in to your DNS provider.
  2. Create a TXT record named _acme-challenge.$BASE_DOMAIN
     with the exact value Certbot shows.
  3. Wait for it to propagate. In ANOTHER terminal you can check:
       dig +short TXT _acme-challenge.$BASE_DOMAIN @8.8.8.8
     Only continue once the value appears.
  4. Return here and press Enter so Certbot can verify and issue.

Certbot starts when you close this dialog."

  banner
  printf '%s%s Launching certbot for %s ...%s\n\n' "$C_CYAN" "$ARROW" "$domains" "$C_RESET"

  # --cert-name pins the lineage dir to the name the hook/watchdog expect,
  # even on a first issuance or when renaming an existing lineage.
  if $SUDO certbot certonly --manual --preferred-challenges dns \
       --cert-name "$LINEAGE_NAME" "${dargs[@]}" \
       -m "$email" --agree-tos --no-eff-email; then
    check_local_cert
    [[ $LOCAL_EXPIRED -eq 0 ]]
    return
  fi
  return 1
}

# =============================================================
#  Step 0: offer to install gum when missing
#  Uses the official Charm apt repo, but updates ONLY that repo:
#  other repos on the box may be broken (TRMM servers often carry
#  a dead nodesource node_18.x repo that 404s and fails a full
#  'apt update'), and that must not block this install.
# =============================================================
install_gum() {
  local fetch
  if command -v curl >/dev/null 2>&1; then
    fetch="curl -fsSL"
  else
    fetch="wget -qO-"
  fi
  $SUDO mkdir -p /etc/apt/keyrings
  $fetch https://repo.charm.sh/apt/gpg.key | $SUDO gpg --dearmor --yes -o /etc/apt/keyrings/charm.gpg
  echo "deb [signed-by=/etc/apt/keyrings/charm.gpg] https://repo.charm.sh/apt/ * *" \
    | $SUDO tee /etc/apt/sources.list.d/charm.list >/dev/null
  $SUDO apt-get update \
    -o Dir::Etc::sourcelist="sources.list.d/charm.list" \
    -o Dir::Etc::sourceparts="-" \
    -o APT::Get::List-Cleanup="0"
  $SUDO apt-get install -y gum
}

if [[ $HAS_GUM -eq 0 && $HAS_TTY -eq 1 ]]; then
  banner
  if ui_confirm "Fancy UI Available" "This installer can use 'gum' (charmbracelet) for a much nicer
interactive UI — styled boxes, pickers, and prompts.

gum is not installed. Install it now from the official Charm
apt repository? (Only the Charm repo is updated, so broken
third-party repos on this server will not block it.)

If you skip, plain text prompts are used instead." "Install" "Skip"; then
    if [[ -n "$SUDO" ]]; then
      info "Installing gum requires sudo — you may be prompted for your password:"
      $SUDO -v || die "sudo access required."
    fi
    if run_step "Installing gum (Charm apt repo)" install_gum; then
      hash -r 2>/dev/null || true
      if command -v gum >/dev/null 2>&1; then
        HAS_GUM=1
        good "gum $(gum --version 2>/dev/null | grep -oE '[0-9.]+' | head -1) installed — fancy UI enabled."
      fi
    else
      info "gum installation failed (see $LOG_FILE) — continuing with plain prompts."
    fi
  else
    info "Skipping gum — using plain prompts."
  fi
fi

# =============================================================
#  Certbot version check + optional pip upgrade
#  Certbot < 2.3 does not fire deploy hooks on `certbot certonly`.
#  Snap-based installs in Proxmox LXC containers cannot update past
#  whatever version was baked into the image (squashfs/loop device
#  support is absent in LXC). Offer a pip venv upgrade in that case.
# =============================================================
CERTBOT_AUTO_HOOK=0   # will be set to 1 if certbot >= 2.3 confirmed

check_certbot_version() {
  # Prefer the pip-installed binary when present — avoids stale bash hash
  # table returning the old snap path after upgrade_certbot_pip runs.
  local certbot_bin
  if [[ -x /usr/local/bin/certbot ]]; then
    certbot_bin=/usr/local/bin/certbot
  elif command -v certbot >/dev/null 2>&1; then
    certbot_bin=$(command -v certbot)
  else
    return
  fi
  local ver major minor
  ver=$("$certbot_bin" --version 2>/dev/null | grep -oE '[0-9]+\.[0-9]+' | head -1)
  [[ -n "$ver" ]] || return
  major=${ver%%.*}
  minor=${ver##*.}
  if (( major > 2 || (major == 2 && minor >= 3) )); then
    CERTBOT_AUTO_HOOK=1
  fi
}

upgrade_certbot_pip() {
  $SUDO apt-get install -y python3 python3-venv python3-pip >>"$LOG_FILE" 2>&1
  $SUDO python3 -m venv /opt/certbot/ >>"$LOG_FILE" 2>&1
  $SUDO /opt/certbot/bin/pip install --quiet --upgrade pip certbot >>"$LOG_FILE" 2>&1
  $SUDO ln -sf /opt/certbot/bin/certbot /usr/local/bin/certbot
}

check_certbot_version

if [[ $CERTBOT_AUTO_HOOK -eq 0 ]] && command -v certbot >/dev/null 2>&1; then
  INSTALLED_VER=$(certbot --version 2>/dev/null | grep -oE '[0-9]+\.[0-9.]+' | head -1)
  IS_SNAP=0
  certbot_path=$(command -v certbot 2>/dev/null)
  [[ "$certbot_path" == /snap/* ]] && IS_SNAP=1

  if [[ $IS_SNAP -eq 1 ]]; then
    SNAP_NOTE="It is installed via snap. In a Proxmox LXC container snap cannot
update past the version baked into the image (squashfs is unavailable),
so this is permanently stuck at $INSTALLED_VER."
  else
    SNAP_NOTE="Version $INSTALLED_VER is installed."
  fi

  if ui_confirm "Certbot Too Old" "Certbot $INSTALLED_VER is installed — deploy hooks only auto-fire
on 'certbot certonly' with version 2.3 or newer.

$SNAP_NOTE

Upgrade now via pip? This creates a venv at /opt/certbot/ and
symlinks /usr/local/bin/certbot → /opt/certbot/bin/certbot, which
takes PATH priority over /snap/bin/certbot. Your existing certificate
and renewal config in /etc/letsencrypt/ are untouched.

Without upgrading, the sync hook will NOT auto-run after each
renewal — you will need to run 'sudo certsync' manually." \
    "Upgrade" "Skip"; then
    # Cache sudo credentials NOW, before run_step hides the terminal.
    # sudo writes its password prompt directly to /dev/tty and bypasses
    # any stdout/stderr redirect, so it would appear under the spinner.
    banner
    if [[ -n "$SUDO" ]]; then
      info "Certbot upgrade requires sudo — you may be prompted for your password:"
      $SUDO -v || die "sudo access required."
    fi
    run_step "Upgrading certbot via pip (this may take a minute)" upgrade_certbot_pip
    # check_certbot_version must run in the parent shell — run_step uses a
    # subshell, so any variable assignments inside it are discarded.
    hash -r 2>/dev/null || true
    check_certbot_version
    NEW_VER=$(/usr/local/bin/certbot --version 2>/dev/null | grep -oE '[0-9]+\.[0-9.]+' | head -1)
    if [[ $CERTBOT_AUTO_HOOK -eq 1 ]]; then
      good "certbot $NEW_VER installed — deploy hook will auto-fire after each renewal."
    else
      ui_msg "Upgrade Note" "certbot $NEW_VER is installed at /usr/local/bin/certbot.
The version check still did not confirm >= 2.3 — this is unexpected.

To be safe, run 'sudo certsync' manually after each renewal until
you can verify with: /usr/local/bin/certbot --version"
    fi
  else
    ui_msg "Manual Sync Required" "Certbot $INSTALLED_VER will be used. Because it is below 2.3,
the deploy hook will NOT fire automatically after 'certbot certonly'.

After each renewal, run:

  sudo certsync

The daily drift watchdog will email root if you ever forget."
  fi
fi

# =============================================================
#  Welcome + connection details
# =============================================================
banner


ui_msg "Welcome" "This installer sets up zero-touch certificate sync from this
TacticalRMM server to your nginx-based reverse proxy.

It will:

  1. Generate a dedicated SSH key and authorize it on the proxy
  2. Detect your certificate domain from local Certbot lineages
  3. Deploy a discovery probe that asks nginx itself where the
     certs for your domain are served from (works with NPM
     bare-metal, NPM Docker, and generic nginx)
  4. Install a Certbot deploy hook that syncs renewed certs
     and reloads the proxy automatically

You will need the SSH password for the proxy host (once)."

while :; do
  NGINX_IP=$(ui_input "Proxy Host" "Hostname or IP address of the nginx/NPM server:" "") || die "Setup cancelled."
  [[ -n "$NGINX_IP" ]] && break
  ui_msg "Required" "A hostname or IP address is required."
done

NGINX_USER=$(ui_input "SSH User" "SSH username on $NGINX_IP (needs rights to run nginx -T / docker):" "root") || die "Setup cancelled."
NGINX_USER=${NGINX_USER:-root}

KEY_PATH="$HOME/.ssh/id_trmm_to_nginx"
HOOK_PATH="/etc/letsencrypt/renewal-hooks/deploy/copy-to-nginx.sh"

banner

# Validate sudo upfront so it never prompts mid-spinner
if [[ -n "$SUDO" ]]; then
  info "Validating sudo access (needed to read Certbot lineages and install the hook)..."
  $SUDO -v || die "sudo access is required."
fi

# =============================================================
#  Step 1: SSH key + authorization
# =============================================================
if [[ ! -f "$KEY_PATH" ]]; then
  mkdir -p "$HOME/.ssh"
  chmod 700 "$HOME/.ssh"
  run_step "Generating ed25519 SSH key pair ($KEY_PATH)" \
    ssh-keygen -t ed25519 -f "$KEY_PATH" -N "" -C "trmm-to-nginx-certsync"
else
  info "Using existing SSH key at $KEY_PATH"
fi

printf '\n%sYou will now be prompted for the SSH password of %s@%s (once):%s\n' \
  "$C_YELLOW" "$NGINX_USER" "$NGINX_IP" "$C_RESET"
ssh-copy-id -i "${KEY_PATH}.pub" -o StrictHostKeyChecking=accept-new "$NGINX_USER@$NGINX_IP"

run_step "Verifying passwordless SSH connection" \
  ssh -i "$KEY_PATH" -o BatchMode=yes -o ConnectTimeout=10 "$NGINX_USER@$NGINX_IP" true

# Certbot runs the deploy hook as root, so root needs the host key in
# /root/.ssh/known_hosts too — seed it now instead of failing at renewal time.
run_step "Priming root's SSH known_hosts (Certbot runs the hook as root)" \
  $SUDO ssh -i "$KEY_PATH" -o BatchMode=yes -o StrictHostKeyChecking=accept-new \
    -o ConnectTimeout=10 "$NGINX_USER@$NGINX_IP" true

# =============================================================
#  Step 2: Domain detection from local Certbot lineages
# =============================================================
mapfile -t LINEAGES < <($SUDO ls -1 /etc/letsencrypt/live 2>/dev/null | grep -v '^README' || true)

LINEAGE_NAME=""
if [[ ${#LINEAGES[@]} -gt 0 ]]; then
  RADIO_ARGS=()
  for l in "${LINEAGES[@]}"; do
    RADIO_ARGS+=("$l" "Certbot lineage on this server")
  done
  RADIO_ARGS+=("manual" "Enter a domain manually")
  LINEAGE_NAME=$(ui_radiolist "Certificate" \
    "Which certificate should be synced to the proxy?" \
    "${LINEAGES[0]}" "${RADIO_ARGS[@]}") || die "Setup cancelled."
else
  ui_msg "No Certbot lineages found" "No certificates were found under /etc/letsencrypt/live on this
server. You can still continue by entering your domain manually,
but the deploy hook will only fire once Certbot manages a
certificate for it."
  LINEAGE_NAME="manual"
fi

if [[ "$LINEAGE_NAME" == "manual" ]]; then
  while :; do
    BASE_DOMAIN=$(ui_input "Domain" "Base domain covered by your wildcard certificate:" "") || die "Setup cancelled."
    [[ "$BASE_DOMAIN" =~ ^[A-Za-z0-9.-]+\.[A-Za-z]{2,}$ ]] && break
    ui_msg "Invalid domain" "'$BASE_DOMAIN' does not look like a valid domain name."
  done
  LINEAGE_NAME="$BASE_DOMAIN"
else
  # Lineage names can carry a -0001 style suffix; the domain does not.
  DEFAULT_DOMAIN=$(printf '%s' "$LINEAGE_NAME" | sed 's/-[0-9]\{4\}$//')
  BASE_DOMAIN=$(ui_input "Domain" "Base domain for this certificate (from lineage '$LINEAGE_NAME'):" "$DEFAULT_DOMAIN") || die "Setup cancelled."
  BASE_DOMAIN=${BASE_DOMAIN:-$DEFAULT_DOMAIN}
fi

SUBDOMAINS=$(ui_input "Hosts" "Subdomains the proxy should serve for $BASE_DOMAIN (space-separated):" "rmm api mesh") || die "Setup cancelled."
SUBDOMAINS=${SUBDOMAINS:-rmm api mesh}

# -------- Pre-flight: inspect the LOCAL certificate's expiry --------
# Pushing an expired cert to the proxy is worse than doing nothing, so we
# check freshness HERE, before connecting to NPM. If it's expired or missing,
# offer to renew it right now — a sync is pointless without a valid source.
check_local_cert

while [[ $LOCAL_EXPIRED -eq 1 ]]; do
  # Lead with an unmissable red alert, then ask for the choice separately.
  ui_alert "CERTIFICATE NOT USABLE" "  +----------------------------------------------------+
  |                                                    |
  |     C E R T I F I C A T E   N O T   U S A B L E    |
  |                                                    |
  +----------------------------------------------------+

  ${CERT_STATUS_LINE#Local cert   : }

  $LOCAL_CERT

A certificate sync is POINTLESS without a valid certificate.
Syncing now would push a dead cert onto the proxy and overwrite
whatever it is serving today.

You will choose how to proceed on the next screen."

  if command -v certbot >/dev/null 2>&1; then
    RENEW_CHOICE=$(ui_radiolist "Next Step" \
      "The local certificate is not usable. How do you want to proceed?" \
      "renew" \
      "renew"    "Renew now (guided manual DNS-01 challenge)" \
      "continue" "Install hook/probe anyway (skip the initial sync)" \
      "cancel"   "Cancel setup") || die "Setup cancelled."
  else
    # No certbot available — can't renew here.
    RENEW_CHOICE=$(ui_radiolist "Next Step" \
      "certbot was not found on this server, so this installer cannot
renew the certificate for you. Install/renew it, then re-run.
For now, how do you want to proceed?" \
      "continue" \
      "continue" "Install hook/probe anyway (skip the initial sync)" \
      "cancel"   "Cancel setup") || die "Setup cancelled."
  fi

  case "$RENEW_CHOICE" in
    renew)
      if guided_renew; then
        banner
        good "Certificate issued — $CERT_STATUS_LINE"
      else
        ui_msg "Renewal Did Not Complete" "The certificate is still not valid. Common causes:

  - the TXT record had not propagated when you pressed Enter
  - a typo in the record name or value
  - the wrong DNS zone / provider

You can try again, continue without syncing, or cancel."
      fi
      # loop re-evaluates LOCAL_EXPIRED
      ;;
    continue)
      break
      ;;
    *)
      die "Setup cancelled — renew the certificate, then re-run."
      ;;
  esac
done

ui_confirm "Confirm Setup" "Ready to configure cert sync with these settings:

  Proxy host   : $NGINX_USER@$NGINX_IP
  Certificate  : /etc/letsencrypt/live/$LINEAGE_NAME
  $CERT_STATUS_LINE
  Base domain  : $BASE_DOMAIN
  Subdomains   : $SUBDOMAINS
  SSH key      : $KEY_PATH
  Certbot hook : $HOOK_PATH

Proceed?" "Continue" "Cancel" || die "Setup cancelled."

banner

# =============================================================
#  Step 3: Stage + deploy the discovery probe
# =============================================================
# The probe runs ON the proxy host. It asks nginx itself (nginx -T)
# which cert files serve the domain — no NPM API, no assumptions
# about port 81 or npm-XX naming. Works for bare-metal NPM, Docker
# NPM, and generic nginx.
cat <<'PROBE_EOF' > "$TEMP_DIR/cert-probe.sh"
#!/usr/bin/env bash
set -euo pipefail
# cert-probe.sh — discover where TLS certs for a domain live on this proxy host.
# Usage: cert-probe.sh <base-domain> [forced-backend] [subdomains]
# Output (key=value lines):
#   BACKEND=docker-npm|baremetal-npm|nginx
#   CONTAINER=<name>                 (docker-npm only)
#   RELOAD=<shell command to reload the proxy>
#   CERT=<fqdn>:<path to fullchain>  (one per matching server block)
#
# Matching is deliberately EXACT: only the literal wildcard block
# (*.<domain>) and the explicit subdomains passed in are matched.
# Arbitrary siblings (e.g. fobs.<domain>) are NOT matched, so a
# sibling on its own dedicated certificate is never touched.

DOMAIN="${1:?usage: cert-probe.sh <base-domain> [backend] [subdomains]}"
FORCED="${2:-}"
SUBS="${3:-}"

# Build the exact allow-list of server_names we will sync to.
ALLOW="*.$DOMAIN"
for s in $SUBS; do
  ALLOW="$ALLOW ${s}.${DOMAIN}"
done

find_nginx() {
  command -v nginx 2>/dev/null && return 0
  command -v openresty 2>/dev/null && return 0
  if [[ -x /usr/local/openresty/nginx/sbin/nginx ]]; then
    echo /usr/local/openresty/nginx/sbin/nginx
    return 0
  fi
  return 1
}

CONTAINER=""
NPM_CONTAINER=""
if command -v docker >/dev/null 2>&1; then
  NPM_CONTAINER=$(docker ps --format '{{.Names}} {{.Image}}' 2>/dev/null \
    | awk 'tolower($2) ~ /nginx-proxy-manager/ {print $1; exit}') || true
fi

# Locate a generic (non-NPM) nginx container. Name-heuristic first (cheap),
# then exec-probe each running container for a working nginx binary. Used
# only when the host has no NPM container and no host nginx binary, so it
# never runs on a box that already resolves to an existing backend.
find_nginx_container() {
  command -v docker >/dev/null 2>&1 || return 1
  local c
  c=$(docker ps --format '{{.Names}} {{.Image}}' 2>/dev/null \
    | awk 'tolower($2) ~ /nginx|openresty|swag/ {print $1; exit}') || true
  if [[ -n "$c" ]]; then echo "$c"; return 0; fi
  for c in $(docker ps --format '{{.Names}}' 2>/dev/null); do
    if docker exec "$c" nginx -v >/dev/null 2>&1; then echo "$c"; return 0; fi
  done
  return 1
}

# Autodetect order is strictly additive: docker-nginx is only chosen when the
# host would otherwise have errored (no NPM container, not bare-metal NPM, no
# host nginx binary). Every pre-existing backend keeps its original branch.
BACKEND="$FORCED"
if [[ -z "$BACKEND" ]]; then
  if [[ -n "$NPM_CONTAINER" ]]; then
    BACKEND="docker-npm"; CONTAINER="$NPM_CONTAINER"
  elif [[ -f /data/keys.json && -d /app ]]; then
    BACKEND="baremetal-npm"
  elif find_nginx >/dev/null 2>&1; then
    BACKEND="nginx"
  elif gc=$(find_nginx_container); then
    BACKEND="docker-nginx"; CONTAINER="$gc"
  else
    BACKEND="nginx"
  fi
fi

case "$BACKEND" in
  docker-npm)
    [[ -z "$CONTAINER" ]] && CONTAINER="$NPM_CONTAINER"
    if [[ -z "$CONTAINER" ]]; then
      echo "ERROR=docker-npm selected but no nginx-proxy-manager container is running" >&2
      exit 1
    fi
    CONF=$(docker exec "$CONTAINER" nginx -T 2>/dev/null) || {
      echo "ERROR=nginx -T failed inside container $CONTAINER" >&2
      exit 1
    }
    RELOAD="docker exec $CONTAINER nginx -s reload"
    ;;
  docker-nginx)
    [[ -z "$CONTAINER" ]] && CONTAINER=$(find_nginx_container || true)
    if [[ -z "$CONTAINER" ]]; then
      echo "ERROR=docker-nginx selected but no nginx container is running" >&2
      exit 1
    fi
    CONF=$(docker exec "$CONTAINER" nginx -T 2>/dev/null) || {
      echo "ERROR=nginx -T failed inside container $CONTAINER" >&2
      exit 1
    }
    RELOAD="docker exec $CONTAINER nginx -s reload"
    ;;
  baremetal-npm)
    NGINX_BIN=$(find_nginx) || { echo "ERROR=no nginx/openresty binary found" >&2; exit 1; }
    CONF=$("$NGINX_BIN" -T 2>/dev/null) || { echo "ERROR=nginx -T failed" >&2; exit 1; }
    # Reload the TLS layer directly. 'systemctl restart npm' only restarts
    # the Node management backend; the openresty/nginx process actually
    # serving certificates keeps the old ones in memory until the backend
    # eventually regenerates and reloads — which can lag by minutes.
    if systemctl cat openresty.service >/dev/null 2>&1; then
      RELOAD="systemctl reload openresty"
    else
      RELOAD="$NGINX_BIN -s reload"
    fi
    ;;
  nginx)
    NGINX_BIN=$(find_nginx) || { echo "ERROR=no nginx binary found" >&2; exit 1; }
    CONF=$("$NGINX_BIN" -T 2>/dev/null) || { echo "ERROR=nginx -T failed" >&2; exit 1; }
    RELOAD="$NGINX_BIN -s reload"
    ;;
  *)
    echo "ERROR=unknown backend '$BACKEND'" >&2
    exit 1
    ;;
esac

echo "BACKEND=$BACKEND"
if [[ -n "$CONTAINER" ]]; then
  echo "CONTAINER=$CONTAINER"
fi
echo "RELOAD=$RELOAD"

# Pair each server block's server_name with the ssl_certificate that serves
# it, emitting only the names on the exact allow-list (wildcard + the
# requested subdomains). Exact membership test — no suffix globbing — so
# unrelated siblings under the same domain are never reported.
printf '%s\n' "$CONF" | awk -v allow="$ALLOW" '
  BEGIN { na = split(allow, A, /[ \t]+/); for (k = 1; k <= na; k++) ok[A[k]] = 1 }
  $1 == "server_name" {
    names = $0
    sub(/^[ \t]*server_name[ \t]+/, "", names)
    sub(/;.*/, "", names)
  }
  $1 == "ssl_certificate" {
    path = $2
    sub(/;.*/, "", path)
    n = split(names, arr, /[ \t]+/)
    for (i = 1; i <= n; i++)
      if (arr[i] in ok)
        print "CERT=" arr[i] ":" path
  }' | sort -u
PROBE_EOF

# Stage the NPM API push agent. Runs ON the NPM host (or inside the NPM
# container) at sync time. Pushing through NPM's own API makes NPM write
# its managed cert files AND update its database, so the UI expiry date
# stays correct — a direct file copy leaves the UI showing stale dates.
# Only CUSTOM certificates matching the wildcard are touched; NPM-managed
# Let's Encrypt entries are never overwritten.
cat <<'PUSH_EOF' > "$TEMP_DIR/cert-push.js"
#!/usr/bin/env node
// cert-push.js <base-domain> <fullchain.pem> <privkey.pem>
// Uploads a renewed certificate into every matching CUSTOM certificate
// entry in Nginx Proxy Manager via its local API (port 81), using a
// locally-signed admin JWT (same trick as cert-sync.js).
const fs = require('fs');
const http = require('http');
const jwt = require('/app/node_modules/jsonwebtoken');

const [, , baseDomain, certPath, keyPath] = process.argv;
if (!baseDomain || !certPath || !keyPath) {
  console.error('usage: cert-push.js <base-domain> <fullchain> <privkey>');
  process.exit(2);
}
const WILDCARD = '*.' + baseDomain;

let keys;
try { keys = require('/data/keys.json'); }
catch (e) { console.error('Failed to read /data/keys.json:', e.message); process.exit(1); }

const token = jwt.sign(
  { iss: 'api', attrs: { id: 1 }, scope: ['user'] },
  keys.key,
  { algorithm: 'RS256', expiresIn: '10m' }
);

function api(path, method, body, contentType) {
  return new Promise((resolve, reject) => {
    const req = http.request({
      hostname: '127.0.0.1', port: 81, path: path, method: method,
      headers: Object.assign(
        { 'Authorization': 'Bearer ' + token },
        body ? { 'Content-Type': contentType, 'Content-Length': body.length } : {}
      )
    }, (res) => {
      let data = '';
      res.on('data', (c) => data += c);
      res.on('end', () => {
        if (res.statusCode >= 200 && res.statusCode < 300) resolve(data ? JSON.parse(data) : {});
        else reject(new Error('API ' + res.statusCode + ': ' + data));
      });
    });
    req.on('error', reject);
    if (body) req.write(body);
    req.end();
  });
}

(async () => {
  const certs = await api('/api/nginx/certificates', 'GET');
  const targets = certs.filter(function (c) {
    return (c.domain_names || []).includes(WILDCARD) && c.provider === 'other';
  });
  if (targets.length === 0) {
    console.error('No CUSTOM certificate matching ' + WILDCARD + ' found in NPM.');
    console.error("(NPM-managed Let's Encrypt entries are not overwritten.)");
    process.exit(3);
  }
  const certData = fs.readFileSync(certPath);
  const keyData = fs.readFileSync(keyPath);
  const boundary = '----certsync' + Date.now();
  const part = function (name, filename, data) {
    return Buffer.concat([
      Buffer.from('--' + boundary + '\r\nContent-Disposition: form-data; name="' +
        name + '"; filename="' + filename + '"\r\nContent-Type: application/octet-stream\r\n\r\n'),
      data, Buffer.from('\r\n')
    ]);
  };
  const body = Buffer.concat([
    part('certificate', 'fullchain.pem', certData),
    part('certificate_key', 'privkey.pem', keyData),
    Buffer.from('--' + boundary + '--\r\n')
  ]);
  for (const c of targets) {
    await api('/api/nginx/certificates/' + c.id + '/upload', 'POST', body,
      'multipart/form-data; boundary=' + boundary);
    console.log('[API] Updated NPM certificate id ' + c.id +
      ' (' + (c.nice_name || (c.domain_names || []).join(',')) + ')');
  }
})().catch(function (e) { console.error('API push failed:', e.message); process.exit(1); });
PUSH_EOF

# Stage the NPM provisioning agent template. Only deployed if the user
# opts in to creating missing proxy hosts (Step 5). Placeholders
# (__BASE_DOMAIN__, __FORWARD_HOST__, __HOSTS_JSON__) are substituted
# at install time.
cat <<'JS_EOF' > "$TEMP_DIR/cert-sync.js.tpl"
const http = require('http');
const jwt = require('/app/node_modules/jsonwebtoken');

const HOSTS = __HOSTS_JSON__;
const BASE_DOMAIN = '__BASE_DOMAIN__';
const FORWARD_HOST = '__FORWARD_HOST__';
const WILDCARD_DOMAIN = `*.${BASE_DOMAIN}`;

// 1. Generate local admin JWT token
let keys;
try {
  keys = require('/data/keys.json');
} catch (e) {
  console.error('Failed to read /data/keys.json:', e.message);
  process.exit(1);
}

const token = jwt.sign(
  { iss: 'api', attrs: { id: 1 }, scope: ['user'] },
  keys.key,
  { algorithm: 'RS256', expiresIn: '1h' }
);

// Helper to query the local NPM API
function apiRequest(path, method = 'GET', body = null) {
  return new Promise((resolve, reject) => {
    const req = http.request({
      hostname: '127.0.0.1',
      port: 81,
      path: path,
      method: method,
      headers: {
        'Authorization': `Bearer ${token}`,
        'Content-Type': 'application/json'
      }
    }, (res) => {
      let data = '';
      res.on('data', chunk => data += chunk);
      res.on('end', () => {
        if (res.statusCode >= 200 && res.statusCode < 300) {
          resolve(data ? JSON.parse(data) : {});
        } else {
          reject(new Error(`API Error ${res.statusCode}: ${data}`));
        }
      });
    });
    req.on('error', reject);
    if (body) req.write(JSON.stringify(body));
    req.end();
  });
}

// Host template configurations
const HOST_TEMPLATES = {
  '_default': {
    forward_scheme: 'https',
    forward_host: FORWARD_HOST,
    forward_port: 443,
    caching_enabled: true,
    block_exploits: true,
    allow_websocket_upgrade: true,
    ssl_forced: true,
    advanced_config: ''
  },
  'api': {
    forward_scheme: 'https',
    forward_host: FORWARD_HOST,
    forward_port: 443,
    caching_enabled: true,
    block_exploits: true,
    allow_websocket_upgrade: true,
    ssl_forced: true,
    advanced_config: ''
  },
  'rmm': {
    forward_scheme: 'https',
    forward_host: FORWARD_HOST,
    forward_port: 443,
    caching_enabled: true,
    block_exploits: true,
    allow_websocket_upgrade: true,
    ssl_forced: true,
    advanced_config: '# Standard Proxy Headers (Keep these for RMM functionality)\r\nproxy_set_header Upgrade $http_upgrade;\r\nproxy_set_header Connection "upgrade";\r\nproxy_set_header Host $host;\r\nproxy_set_header X-Real-IP $remote_addr;\r\nproxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;\r\nproxy_set_header X-Forwarded-Proto $scheme;\r\n\r\n## Hardening Headers (Reduced to most stable versions)\r\n#add_header Strict-Transport-Security "max-age=31536000; includeSubDomains" always;\r\n#add_header X-Content-Type-Options "nosniff" always;\r\n#add_header X-Frame-Options "SAMEORIGIN" always;\r\n#add_header Referrer-Policy "strict-origin-when-cross-origin" always;\r\n\r\n## Simplified CSP (Broad enough to allow subdomains without breaking the app)\r\n#add_header Content-Security-Policy "default-src \'self\' https://*.__BASE_DOMAIN__; script-src \'self\' \'unsafe-inline\' \'unsafe-eval\'; style-src \'self\' \'unsafe-inline\'; img-src \'self\' data: https://*.__BASE_DOMAIN__; connect-src \'self\' wss://*.__BASE_DOMAIN__ https://*.__BASE_DOMAIN__;\" always;'
  },
  'mesh': {
    forward_scheme: 'http',
    forward_host: FORWARD_HOST,
    forward_port: 4430,
    caching_enabled: false,
    block_exploits: true,
    allow_websocket_upgrade: true,
    ssl_forced: true,
    advanced_config: '# 1. Force CORS with the \'always\' flag\r\nproxy_hide_header \'Access-Control-Allow-Origin\';\r\nadd_header \'Access-Control-Allow-Origin\' \'https://__BASE_DOMAIN__\' always;\r\nadd_header \'Access-Control-Allow-Methods\' \'GET, POST, OPTIONS\' always;\r\n\r\n# 2. Tell the browser the CORS header varies by Origin\r\n# This prevents the browser from using a "bad" cache version\r\nadd_header \'Vary\' \'Origin\' always;\r\n\r\n# 3. Permissive CSP\r\nproxy_hide_header \'Content-Security-Policy\';\r\nadd_header Content-Security-Policy "default-src \'self\'; img-src \'self\' data: blob: https://*.__BASE_DOMAIN__; frame-ancestors \'self\' https://*.__BASE_DOMAIN__;\" always;\r\n\r\n# 4. Double Proxy Optimization\r\nproxy_buffer_size          256k;\r\nproxy_buffers              4 512k;\r\nproxy_busy_buffers_size    512k;\r\nproxy_read_timeout         300;\r\nproxy_connect_timeout      300;\r\nproxy_send_timeout         300;'
  }
};

async function main() {
  try {
    // 1. Fetch wildcard certificate ID
    const certs = await apiRequest('/api/nginx/certificates');
    const wildCerts = certs
      .filter(c => c.domain_names.includes(WILDCARD_DOMAIN))
      .sort((a, b) => b.id - a.id);

    if (wildCerts.length === 0) {
      console.error(`Error: Wildcard certificate for ${WILDCARD_DOMAIN} not found in NPM.`);
      process.exit(1);
    }
    const certId = wildCerts[0].id;

    // 2. Fetch existing proxy hosts
    const existingHosts = await apiRequest('/api/nginx/proxy-hosts');

    // 3. For each host, find or provision
    for (const hostName of HOSTS) {
      const fqdn = `${hostName}.${BASE_DOMAIN}`;
      let proxyHost = existingHosts.find(h => h.domain_names.includes(fqdn));

      if (!proxyHost) {
        console.warn(`[API] Host ${fqdn} is missing. Creating...`);
        const template = HOST_TEMPLATES[hostName] || HOST_TEMPLATES['_default'];

        const payload = {
          domain_names: [fqdn],
          forward_scheme: template.forward_scheme,
          forward_host: template.forward_host,
          forward_port: template.forward_port,
          caching_enabled: template.caching_enabled,
          block_exploits: template.block_exploits,
          allow_websocket_upgrade: template.allow_websocket_upgrade,
          ssl_forced: template.ssl_forced,
          certificate_id: certId,
          advanced_config: template.advanced_config,
          hsts_enabled: false,
          hsts_subdomains: false,
          http2_support: false,
          access_list_id: 0,
          locations: [],
          meta: {
            letsencrypt_agree: false,
            dns_challenge: false
          }
        };

        proxyHost = await apiRequest('/api/nginx/proxy-hosts', 'POST', payload);
        console.warn(`[API] Successfully created host ${fqdn} with ID ${proxyHost.id}`);
      } else {
        console.warn(`[API] Host ${fqdn} already exists (ID ${proxyHost.id}).`);
      }
    }
    console.warn('[API] Provisioning complete.');
  } catch (err) {
    console.error('API Error:', err.message);
    process.exit(1);
  }
}

main();
JS_EOF

deploy_probe() {
  remote_copy "$TEMP_DIR/cert-probe.sh" "$NGINX_USER@$NGINX_IP:cert-probe.sh"
  remote_copy "$TEMP_DIR/cert-push.js" "$NGINX_USER@$NGINX_IP:cert-push.js"
  remote "chmod +x ./cert-probe.sh"
}

# gum has no gauge widget; the spinner covers this step in either mode.
run_step "Deploying discovery probe to $NGINX_IP" deploy_probe

# =============================================================
#  Step 4: Probe the proxy host
# =============================================================
run_probe() { # $1 = forced backend ("" = autodetect)
  remote "./cert-probe.sh '$BASE_DOMAIN' '$1' '$SUBDOMAINS'" > "$TEMP_DIR/probe.out"
}

parse_probe() {
  PROBE_BACKEND=$(sed -n 's/^BACKEND=//p' "$TEMP_DIR/probe.out" | head -n1)
  PROBE_CONTAINER=$(sed -n 's/^CONTAINER=//p' "$TEMP_DIR/probe.out" | head -n1)
  PROBE_RELOAD=$(sed -n 's/^RELOAD=//p' "$TEMP_DIR/probe.out" | head -n1)
  mapfile -t PROBE_CERTS < <(sed -n 's/^CERT=//p' "$TEMP_DIR/probe.out")
}

run_step "Probing $NGINX_IP (proxy stack, reload command, cert locations)" run_probe ""
parse_probe

backend_desc() {
  case "$1" in
    docker-npm)    echo "Nginx Proxy Manager in Docker" ;;
    baremetal-npm) echo "Nginx Proxy Manager on bare metal" ;;
    docker-nginx)  echo "Generic nginx reverse proxy in Docker" ;;
    nginx)         echo "Generic nginx reverse proxy" ;;
  esac
}

BACKEND_CHOICE=$(ui_radiolist "Proxy Backend" \
  "Probe detected: $(backend_desc "$PROBE_BACKEND")
Confirm or override the backend type:" \
  "$PROBE_BACKEND" \
  "docker-npm"    "Nginx Proxy Manager (Docker container)" \
  "baremetal-npm" "Nginx Proxy Manager (bare metal install)" \
  "docker-nginx"  "Generic nginx reverse proxy (Docker container)" \
  "nginx"         "Generic nginx reverse proxy") || die "Setup cancelled."

if [[ "$BACKEND_CHOICE" != "$PROBE_BACKEND" ]]; then
  run_step "Re-probing with backend forced to $BACKEND_CHOICE" run_probe "$BACKEND_CHOICE"
  parse_probe
fi

# =============================================================
#  Step 5: Coverage check + optional NPM provisioning
# =============================================================
list_found() {
  local c
  for c in "${PROBE_CERTS[@]:-}"; do
    [[ -n "$c" ]] && printf '  %s\n' "$c"
  done
}

MISSING=()
for sub in $SUBDOMAINS; do
  fqdn="$sub.$BASE_DOMAIN"
  found=0
  for c in "${PROBE_CERTS[@]:-}"; do
    [[ "${c%%:*}" == "$fqdn" ]] && found=1
  done
  [[ $found -eq 1 ]] || MISSING+=("$fqdn")
done

if [[ ${#MISSING[@]} -gt 0 && "$BACKEND_CHOICE" != "nginx" ]]; then
  if ui_confirm "Missing Proxy Hosts" "These hosts have no server block on the proxy yet:

$(printf '  %s\n' "${MISSING[@]}")

Create them automatically via the NPM API?
(Requires the wildcard cert *.$BASE_DOMAIN to already exist in NPM.)" "Create" "Skip"; then

    DEFAULT_FWD=$(hostname -I 2>/dev/null | awk '{print $1}')
    FORWARD_HOST=$(ui_input "Forward Target" "Internal IP the proxy should forward to (this TRMM server):" "${DEFAULT_FWD:-192.168.1.150}") || die "Setup cancelled."

    # Build the provisioning agent from the template with the real
    # domain, forward host, and host list injected.
    HOSTS_JSON="["
    for s in $SUBDOMAINS; do HOSTS_JSON+="\"$s\","; done
    HOSTS_JSON="${HOSTS_JSON%,}]"

    sed -e "s|__BASE_DOMAIN__|$BASE_DOMAIN|g" \
        -e "s|__FORWARD_HOST__|$FORWARD_HOST|g" \
        -e "s|__HOSTS_JSON__|$HOSTS_JSON|g" \
        "$TEMP_DIR/cert-sync.js.tpl" > "$TEMP_DIR/cert-sync.js"

    provision_agent() {
      if [[ "$BACKEND_CHOICE" == "docker-npm" ]]; then
        remote_copy "$TEMP_DIR/cert-sync.js" "$NGINX_USER@$NGINX_IP:/tmp/cert-sync.js"
        remote "docker cp /tmp/cert-sync.js '$PROBE_CONTAINER:/tmp/cert-sync.js' && docker exec '$PROBE_CONTAINER' node /tmp/cert-sync.js" \
          2>&1 | tee -a "$LOG_FILE" > "$TEMP_DIR/provision.out"
        remote "docker exec '$PROBE_CONTAINER' rm -f /tmp/cert-sync.js; rm -f /tmp/cert-sync.js" || true
      else
        remote_copy "$TEMP_DIR/cert-sync.js" "$NGINX_USER@$NGINX_IP:cert-sync.js"
        remote "node ./cert-sync.js" 2>&1 | tee -a "$LOG_FILE" > "$TEMP_DIR/provision.out"
      fi
    }

    run_step "Provisioning missing proxy hosts via NPM API" provision_agent
    ui_msg "Provisioning Result" "$(cat "$TEMP_DIR/provision.out")"

    run_step "Re-probing $NGINX_IP after provisioning" run_probe "$BACKEND_CHOICE"
    parse_probe
  else
    info "Skipping provisioning; continuing with the hosts that exist."
  fi
elif [[ ${#MISSING[@]} -gt 0 ]]; then
  ui_msg "Heads Up" "These hosts have no server block on the proxy yet:

$(printf '  %s\n' "${MISSING[@]}")

Automatic provisioning is only available for NPM backends.
Create them in your proxy manually, then re-run this installer
(or just let the hook sync whatever exists at renewal time)."
fi

# =============================================================
#  Step 6: Static fallback when nothing was discovered
# =============================================================
STATIC_CERT_DIR=""
STATIC_RELOAD=""
if [[ ${#PROBE_CERTS[@]} -eq 0 ]]; then
  if ui_confirm "Nothing Discovered" "The probe found no server blocks serving $BASE_DOMAIN
(or its subdomains) on $NGINX_IP.

You can configure a static destination instead — the hook will
copy certs to a fixed directory and run a fixed reload command,
skipping discovery. Configure manually?" "Configure" "Cancel"; then
    while :; do
      STATIC_CERT_DIR=$(ui_input "Cert Directory" "Absolute directory on $NGINX_IP to copy fullchain.pem/privkey.pem into:" "/etc/nginx/ssl/$BASE_DOMAIN") || die "Setup cancelled."
      [[ "$STATIC_CERT_DIR" == /* ]] && break
      ui_msg "Invalid path" "The directory must be an absolute path."
    done
    STATIC_RELOAD=$(ui_input "Reload Command" "Command to reload the proxy after copying:" "systemctl reload nginx") || die "Setup cancelled."
    remote "mkdir -p '$STATIC_CERT_DIR'"
  else
    die "No certificate destinations found and no static fallback configured."
  fi
fi

# =============================================================
#  Step 7: Generate + install the Certbot deploy hook
# =============================================================
cat <<'HOOK_EOF' > "$TEMP_DIR/hook.tpl"
#!/usr/bin/env bash
set -euo pipefail
# Certbot deploy hook: sync the renewed certificate to the nginx proxy host.
# Installed by setup-certsync.sh. Certbot runs this as root after each renewal.

NGINX_SERVER="__NGINX_SERVER__"
SSH_KEY="__SSH_KEY__"
LINEAGE_NAME="__LINEAGE__"
BASE_DOMAIN="__BASE_DOMAIN__"
SUBDOMAINS="__SUBDOMAINS__"
FORCED_BACKEND="__FORCED_BACKEND__"
STATIC_CERT_DIR="__STATIC_CERT_DIR__"
STATIC_RELOAD="__STATIC_RELOAD__"

SSH_OPTS=(-i "$SSH_KEY" -o BatchMode=yes -o StrictHostKeyChecking=accept-new -o ConnectTimeout=15)

# Persistent log so unattended runs (Certbot deploy hook) are diagnosable.
# Every line is timestamped and tee'd to stdout (not stderr: Certbot
# reports any hook stderr as "error output") so interactive `certsync`
# runs still show output live.
LOG_DIR=/var/log
CERTSYNC_LOG="$LOG_DIR/certsync.log"
touch "$CERTSYNC_LOG" 2>/dev/null || CERTSYNC_LOG=/tmp/certsync.log
log() { echo "$(date '+%F %T') [Cert-Sync] $*" | tee -a "$CERTSYNC_LOG"; }

on_err() {
  local rc=$?
  log "FAILED at line $1 (exit $rc). See $CERTSYNC_LOG."
}
trap 'on_err $LINENO' ERR

log "===== cert-sync run started (pid $$) ====="

# Certbot fires this hook for every renewed lineage; only act on ours.
RENEWED_LINEAGE="${RENEWED_LINEAGE:-/etc/letsencrypt/live/$LINEAGE_NAME}"
if [[ "$(basename "$RENEWED_LINEAGE")" != "$LINEAGE_NAME" ]]; then
  log "Skipping lineage $(basename "$RENEWED_LINEAGE") (this hook manages $LINEAGE_NAME)."
  exit 0
fi
log "Renewed lineage: $RENEWED_LINEAGE"

# SAFETY GATE: never push an expired certificate. Checked BEFORE connecting
# to the proxy. At real renewal time the cert is days-fresh, so this only
# ever fires on a manual/initial run against a stale on-disk cert — exactly
# the footgun of clobbering the proxy with an expired cert.
LOCAL_CERT="$RENEWED_LINEAGE/cert.pem"
[[ -f "$LOCAL_CERT" ]] || LOCAL_CERT="$RENEWED_LINEAGE/fullchain.pem"
if [[ ! -f "$LOCAL_CERT" ]]; then
  log "ERROR: no certificate found at $RENEWED_LINEAGE (cert.pem/fullchain.pem)."
  exit 1
fi
if ! openssl x509 -checkend 0 -noout -in "$LOCAL_CERT" >/dev/null 2>&1; then
  enddate=$(openssl x509 -enddate -noout -in "$LOCAL_CERT" 2>/dev/null | cut -d= -f2)
  log "ERROR: local certificate is EXPIRED (notAfter: $enddate)."
  log "       Refusing to push an expired cert to $NGINX_SERVER. Renew first, then: sudo certsync"
  exit 1
fi
log "Local cert OK: $LOCAL_CERT expires $(openssl x509 -enddate -noout -in "$LOCAL_CERT" 2>/dev/null | cut -d= -f2)"

CONTAINER=""
if [[ -n "$STATIC_CERT_DIR" ]]; then
  BACKEND="static"
  RELOAD="$STATIC_RELOAD"
  CERT_DIRS=("$STATIC_CERT_DIR")
  log "Static destination: $STATIC_CERT_DIR (reload: $RELOAD)"
else
  log "Probing $NGINX_SERVER for certificate locations (domain $BASE_DOMAIN, subs: $SUBDOMAINS)..."
  probe_out=$(ssh "${SSH_OPTS[@]}" "$NGINX_SERVER" "./cert-probe.sh '$BASE_DOMAIN' '$FORCED_BACKEND' '$SUBDOMAINS'")
  log "Probe returned:"
  while IFS= read -r line; do log "  $line"; done <<<"$probe_out"
  BACKEND=$(sed -n 's/^BACKEND=//p' <<<"$probe_out" | head -n1)
  CONTAINER=$(sed -n 's/^CONTAINER=//p' <<<"$probe_out" | head -n1)
  RELOAD=$(sed -n 's/^RELOAD=//p' <<<"$probe_out" | head -n1)
  mapfile -t CERT_DIRS < <(sed -n 's/^CERT=[^:]*://p' <<<"$probe_out" | xargs -r -n1 dirname | sort -u)
fi

if [[ ${#CERT_DIRS[@]} -eq 0 || -z "$RELOAD" ]]; then
  log "ERROR: no certificate destinations found for $BASE_DOMAIN on $NGINX_SERVER."
  log "       (No server block on the proxy serves *.$BASE_DOMAIN or the requested subdomains.)"
  exit 1
fi
log "Backend: $BACKEND | reload: $RELOAD | target dirs: ${CERT_DIRS[*]}"
for dir in "${CERT_DIRS[@]}"; do
  if [[ "$dir" != /* ]]; then
    log "ERROR: invalid certificate directory '$dir'."
    exit 1
  fi
done

# NPM backends: push the certificate through NPM's own local API first.
# NPM then writes its managed cert files AND updates its database, so the
# UI expiry date stays correct (a direct file copy leaves the UI stale).
# If the API push fails for any reason, fall back to direct file copy so
# the sync itself never silently fails. Generic nginx and static
# destinations always use direct file copy.
API_PUSHED=0
if [[ "$BACKEND" == "baremetal-npm" || "$BACKEND" == "docker-npm" ]]; then
  log "NPM detected — pushing certificate via the NPM API..."
  tmp=$(ssh "${SSH_OPTS[@]}" "$NGINX_SERVER" "mktemp -d /tmp/certsync.XXXXXX")
  scp "${SSH_OPTS[@]}" "$RENEWED_LINEAGE/fullchain.pem" "$RENEWED_LINEAGE/privkey.pem" "$NGINX_SERVER:$tmp/"
  if [[ "$BACKEND" == "docker-npm" ]]; then
    if [[ -z "$CONTAINER" ]]; then
      log "ERROR: docker-npm backend but no container detected."
      exit 1
    fi
    if push_out=$(ssh "${SSH_OPTS[@]}" "$NGINX_SERVER" "docker cp ./cert-push.js '$CONTAINER:/tmp/cert-push.js' && docker cp '$tmp/fullchain.pem' '$CONTAINER:/tmp/certsync-fullchain.pem' && docker cp '$tmp/privkey.pem' '$CONTAINER:/tmp/certsync-privkey.pem' && docker exec '$CONTAINER' node /tmp/cert-push.js '$BASE_DOMAIN' /tmp/certsync-fullchain.pem /tmp/certsync-privkey.pem" 2>&1); then
      API_PUSHED=1
    fi
    ssh "${SSH_OPTS[@]}" "$NGINX_SERVER" "docker exec '$CONTAINER' rm -f /tmp/cert-push.js /tmp/certsync-fullchain.pem /tmp/certsync-privkey.pem" >/dev/null 2>&1 || true
  else
    if push_out=$(ssh "${SSH_OPTS[@]}" "$NGINX_SERVER" "node ./cert-push.js '$BASE_DOMAIN' '$tmp/fullchain.pem' '$tmp/privkey.pem'" 2>&1); then
      API_PUSHED=1
    fi
  fi
  while IFS= read -r line; do [[ -n "$line" ]] && log "  $line"; done <<<"${push_out:-}"
  ssh "${SSH_OPTS[@]}" "$NGINX_SERVER" "rm -rf '$tmp'" >/dev/null 2>&1 || true
  if [[ $API_PUSHED -eq 1 ]]; then
    log "NPM API push OK — cert files and UI metadata updated by NPM itself."
  else
    log "WARNING: NPM API push failed; falling back to direct file copy."
  fi
fi

if [[ $API_PUSHED -eq 0 ]]; then
  if [[ "$BACKEND" == "docker-npm" || "$BACKEND" == "docker-nginx" ]]; then
    if [[ -z "$CONTAINER" ]]; then
      log "ERROR: docker-npm backend but no container detected."
      exit 1
    fi
    tmp=$(ssh "${SSH_OPTS[@]}" "$NGINX_SERVER" "mktemp -d /tmp/certsync.XXXXXX")
    scp "${SSH_OPTS[@]}" "$RENEWED_LINEAGE/fullchain.pem" "$RENEWED_LINEAGE/privkey.pem" "$NGINX_SERVER:$tmp/"
    ssh "${SSH_OPTS[@]}" "$NGINX_SERVER" "docker exec '$CONTAINER' rm -rf /tmp/certsync-staging && docker cp '$tmp' '$CONTAINER:/tmp/certsync-staging'"
    for dir in "${CERT_DIRS[@]}"; do
      log "Installing certificate into $CONTAINER:$dir"
      ssh "${SSH_OPTS[@]}" "$NGINX_SERVER" "docker exec '$CONTAINER' cp /tmp/certsync-staging/fullchain.pem '$dir/fullchain.pem' && docker exec '$CONTAINER' cp /tmp/certsync-staging/privkey.pem '$dir/privkey.pem' && docker exec '$CONTAINER' chmod 644 '$dir/fullchain.pem' && docker exec '$CONTAINER' chmod 600 '$dir/privkey.pem'"
    done
    ssh "${SSH_OPTS[@]}" "$NGINX_SERVER" "docker exec '$CONTAINER' rm -rf /tmp/certsync-staging; rm -rf '$tmp'"
  else
    for dir in "${CERT_DIRS[@]}"; do
      log "Copying certificate to $NGINX_SERVER:$dir"
      scp "${SSH_OPTS[@]}" "$RENEWED_LINEAGE/fullchain.pem" "$NGINX_SERVER:$dir/fullchain.pem"
      scp "${SSH_OPTS[@]}" "$RENEWED_LINEAGE/privkey.pem"  "$NGINX_SERVER:$dir/privkey.pem"
      ssh "${SSH_OPTS[@]}" "$NGINX_SERVER" "chmod 644 '$dir/fullchain.pem' && chmod 600 '$dir/privkey.pem'"
    done
  fi
fi

log "Reloading proxy: $RELOAD"
sleep 3
ssh "${SSH_OPTS[@]}" "$NGINX_SERVER" "$RELOAD"

# Reload nginx on THIS host too if it serves the lineage (e.g. Tactical RMM's
# own nginx reads /etc/letsencrypt/live/<lineage>). LAN clients with split DNS
# may reach this host directly, bypassing the proxy, and nginx keeps the old
# cert in memory until reloaded.
if command -v nginx >/dev/null 2>&1 && systemctl is-active --quiet nginx 2>/dev/null; then
  if nginx -T 2>/dev/null | grep -q "/etc/letsencrypt/live/$LINEAGE_NAME/"; then
    log "Local nginx uses this certificate; reloading it (systemctl reload nginx)."
    systemctl reload nginx || log "WARNING: local nginx reload failed."
  fi
fi

# Verify the proxy is actually SERVING the new cert. A reload can exit 0 yet
# leave the old cert live (wrong unit, master not re-reading, etc.).
LOCAL_SERIAL=$(openssl x509 -noout -serial -in "$LOCAL_CERT" 2>/dev/null | cut -d= -f2 || true)
PROXY_HOST="${NGINX_SERVER#*@}"
VERIFY_FQDNS=()
for sub in $SUBDOMAINS; do VERIFY_FQDNS+=("$sub.$BASE_DOMAIN"); done

served_serial() {
  timeout 15 openssl s_client -connect "$PROXY_HOST:443" -servername "$1" </dev/null 2>/dev/null \
    | openssl x509 -noout -serial 2>/dev/null | cut -d= -f2 || true
}
verify_served() {
  local bad=0 fqdn got
  for fqdn in "${VERIFY_FQDNS[@]}"; do
    got=$(served_serial "$fqdn")
    if [[ -z "$got" ]]; then
      log "  $fqdn: no TLS answer from $PROXY_HOST:443 (cannot verify)"
    elif [[ "$got" == "$LOCAL_SERIAL" ]]; then
      log "  $fqdn: serving the new certificate (serial $got)"
    else
      log "  $fqdn: STILL serving serial $got (expected $LOCAL_SERIAL)"
      bad=1
    fi
  done
  return $bad
}
restart_cmd() {
  case "$RELOAD" in
    "systemctl reload "*)            echo "systemctl restart ${RELOAD#systemctl reload }" ;;
    "docker exec "*" nginx -s reload") echo "docker restart $CONTAINER" ;;
    *) echo "" ;;
  esac
}

if [[ -n "$LOCAL_SERIAL" && ${#VERIFY_FQDNS[@]} -gt 0 ]]; then
  log "Verifying the proxy is serving the new certificate..."
  sleep 2
  if ! verify_served; then
    RESTART=$(restart_cmd)
    if [[ -z "$RESTART" ]]; then
      log "ERROR: proxy is still serving the old certificate after '$RELOAD', and no restart command is known for backend $BACKEND. Restart the proxy by hand."
      exit 1
    fi
    log "Reload did not take effect; restarting the proxy instead: $RESTART"
    ssh "${SSH_OPTS[@]}" "$NGINX_SERVER" "$RESTART"
    sleep 5
    if ! verify_served; then
      log "ERROR: proxy is STILL serving the old certificate after '$RESTART'. Check the proxy by hand."
      exit 1
    fi
  fi
fi
log "Certificate synchronization completed successfully."
log "===== cert-sync run finished OK ====="
HOOK_EOF

sed -e "s|__NGINX_SERVER__|$NGINX_USER@$NGINX_IP|g" \
    -e "s|__SSH_KEY__|$KEY_PATH|g" \
    -e "s|__LINEAGE__|$LINEAGE_NAME|g" \
    -e "s|__BASE_DOMAIN__|$BASE_DOMAIN|g" \
    -e "s|__SUBDOMAINS__|$SUBDOMAINS|g" \
    -e "s|__FORCED_BACKEND__|$BACKEND_CHOICE|g" \
    -e "s|__STATIC_CERT_DIR__|$STATIC_CERT_DIR|g" \
    -e "s|__STATIC_RELOAD__|$STATIC_RELOAD|g" \
    "$TEMP_DIR/hook.tpl" > "$TEMP_DIR/copy-to-nginx.sh"

run_step "Installing Certbot deploy hook ($HOOK_PATH)" \
  $SUDO install -D -m 755 "$TEMP_DIR/copy-to-nginx.sh" "$HOOK_PATH"

# Manual-renewal support: with `certbot certonly --manual` (interactive DNS
# wildcard challenges), hooks in renewal-hooks/deploy/ only fire on
# Certbot >= 2.3, and `certbot renew` does not apply at all. Cover every
# version with (a) a renew_hook entry in the lineage config and (b) a
# manual trigger command.
cat > "$TEMP_DIR/certsync" << EOF
#!/usr/bin/env bash
# Manually trigger the TRMM -> nginx certificate sync.
set -euo pipefail
if [[ \$EUID -ne 0 ]]; then
  echo "certsync reads the certificate private key and must run as root: sudo certsync" >&2
  exit 1
fi
export RENEWED_LINEAGE="/etc/letsencrypt/live/$LINEAGE_NAME"
exec "$HOOK_PATH"
EOF
run_step "Installing manual trigger (sudo certsync)" \
  $SUDO install -m 755 "$TEMP_DIR/certsync" /usr/local/bin/certsync

RENEWAL_CONF="/etc/letsencrypt/renewal/$LINEAGE_NAME.conf"
if $SUDO test -f "$RENEWAL_CONF"; then
  if ! $SUDO grep -q '^renew_hook' "$RENEWAL_CONF"; then
    run_step "Registering renew_hook in $RENEWAL_CONF" \
      $SUDO sed -i "/^\[renewalparams\]/a renew_hook = $HOOK_PATH" "$RENEWAL_CONF"
  else
    info "renew_hook already set in $RENEWAL_CONF; leaving it untouched."
  fi
else
  info "No renewal config at $RENEWAL_CONF yet; after your first issuance, run: sudo certsync"
fi

# =============================================================
#  Step 8: Renewal automation check + expiry/drift watchdog
# =============================================================
FOUND_AUTOMATION=()
if systemctl list-timers --all 2>/dev/null | grep -Eq 'certbot|snap\.certbot'; then
  FOUND_AUTOMATION+=("systemd timer (certbot.timer / snap.certbot.renew.timer)")
fi
if [[ -f /etc/cron.d/certbot ]]; then
  FOUND_AUTOMATION+=("/etc/cron.d/certbot")
fi
if $SUDO crontab -l 2>/dev/null | grep -q certbot; then
  FOUND_AUTOMATION+=("root crontab entry mentioning certbot")
fi
if crontab -l 2>/dev/null | grep -q certbot; then
  FOUND_AUTOMATION+=("$USER crontab entry mentioning certbot")
fi

if [[ ${#FOUND_AUTOMATION[@]} -gt 0 ]]; then
  AUTO_TEXT="Existing Certbot automation detected on this server:

$(printf '  - %s\n' "${FOUND_AUTOMATION[@]}")"
else
  AUTO_TEXT="No existing Certbot renewal automation (systemd timer or cron)
was found on this server."
fi

AUTH=$($SUDO sed -n 's/^authenticator *= *//p' "$RENEWAL_CONF" 2>/dev/null | head -n1 || true)
HAS_AUTH_HOOK=0
if $SUDO grep -q '^manual_auth_hook' "$RENEWAL_CONF" 2>/dev/null; then
  HAS_AUTH_HOOK=1
fi

if [[ "$AUTH" == "manual" && $HAS_AUTH_HOOK -eq 0 ]]; then
  RENEW_TEXT="This certificate uses the MANUAL DNS challenge, so cron cannot
renew it unattended — a human has to place the DNS TXT record.
(Unattended renewal would require a DNS provider API plugin or
a --manual-auth-hook script.)"
elif [[ -n "$AUTH" ]]; then
  RENEW_TEXT="This certificate uses the '$AUTH' authenticator, so the standard
Certbot timer/cron can renew it unattended — and the deploy hook
will sync it to the proxy automatically."
else
  RENEW_TEXT="No renewal configuration exists for this certificate yet, so
its renewability cannot be determined."
fi

WATCHDOG_STATUS="not installed"
if ui_confirm "Sync Drift Watchdog" "$AUTO_TEXT

$RENEW_TEXT

TacticalRMM already reminds you when the certificate nears
expiry — but that check reads the cert on THIS server. Nothing
warns you if a renewal happens here and the sync to the proxy
is missed: the dashboard looks healthy while the proxy keeps
serving the old cert until it expires.

Recommended: a daily DRIFT CHECK comparing the certificate this
server holds against the one the proxy actually serves, warning
you to run 'sudo certsync' if they differ. Warnings go to syslog
and cron mail (MAILTO=root), and it exits non-zero on warning so
it can also be wired up as a TacticalRMM script check.

Install it?" "Install" "Skip"; then

  read -r FIRST_SUB _ <<< "$SUBDOMAINS"
  CHECK_FQDN="$FIRST_SUB.$BASE_DOMAIN"

  cat <<'WATCH_EOF' > "$TEMP_DIR/certsync-check.tpl"
#!/usr/bin/env bash
set -euo pipefail
# Daily sync-drift check (installed by setup-certsync.sh).
# Compares the local certificate with the one the proxy actually serves and
# warns if a renewal was not synced. Exit 0 = healthy, exit 1 = warning.
# Output only on warning, so cron mail stays quiet when everything is fine.
# Also usable as a TacticalRMM script check.

CERT="/etc/letsencrypt/live/__LINEAGE__/cert.pem"
PROXY_ADDR="__NGINX_IP__"
CHECK_FQDN="__CHECK_FQDN__"

if [[ ! -f "$CERT" ]]; then
  echo "WARNING: certificate $CERT not found."
  exit 1
fi

local_serial=$(openssl x509 -serial -noout -in "$CERT" | cut -d= -f2)
remote_serial=$(echo \
  | timeout 10 openssl s_client -connect "$PROXY_ADDR:443" -servername "$CHECK_FQDN" 2>/dev/null \
  | openssl x509 -serial -noout 2>/dev/null | cut -d= -f2 || true)

if [[ -z "$remote_serial" ]]; then
  echo "WARNING: could not retrieve the certificate from $PROXY_ADDR:443 (SNI $CHECK_FQDN)."
  logger -t certsync "drift check could not reach $PROXY_ADDR:443" || true
  exit 1
fi

if [[ "$remote_serial" != "$local_serial" ]]; then
  echo "WARNING: proxy $PROXY_ADDR serves a different certificate for $CHECK_FQDN"
  echo "  local serial : $local_serial"
  echo "  proxy serial : $remote_serial"
  echo "The last renewal was not synced. Run: sudo certsync"
  logger -t certsync "proxy cert drift detected for $CHECK_FQDN" || true
  exit 1
fi

exit 0
WATCH_EOF

  sed -e "s|__LINEAGE__|$LINEAGE_NAME|g" \
      -e "s|__NGINX_IP__|$NGINX_IP|g" \
      -e "s|__CHECK_FQDN__|$CHECK_FQDN|g" \
      "$TEMP_DIR/certsync-check.tpl" > "$TEMP_DIR/certsync-check"

  cat > "$TEMP_DIR/certsync-watch.cron" << EOF
# Daily TLS sync-drift check for $LINEAGE_NAME (installed by setup-certsync.sh)
MAILTO=root
17 8 * * * root /usr/local/bin/certsync-check
EOF

  install_watchdog() {
    $SUDO install -m 755 "$TEMP_DIR/certsync-check" /usr/local/bin/certsync-check
    $SUDO install -m 644 "$TEMP_DIR/certsync-watch.cron" /etc/cron.d/certsync-watch
  }
  run_step "Installing sync-drift watchdog (daily at 08:17)" install_watchdog
  WATCHDOG_STATUS="sync-drift check daily at 08:17 (/usr/local/bin/certsync-check)"
else
  info "Skipping watchdog installation."
fi

# =============================================================
#  Step 9: Initial sync (full end-to-end test)
# =============================================================
SYNCED="not run"
if [[ $LOCAL_EXPIRED -eq 1 ]]; then
  ui_msg "Initial Sync Skipped" "The local certificate is expired, so the initial sync was
skipped — we will not push an expired cert to the proxy.

Once you have renewed:

  sudo certbot certonly --manual -d '*.$BASE_DOMAIN' ...

run the sync manually:

  sudo certsync"
  SYNCED="skipped (local cert expired — renew, then: sudo certsync)"
elif $SUDO test -d "/etc/letsencrypt/live/$LINEAGE_NAME"; then
  if ui_confirm "Initial Sync" "Run the first certificate sync right now?

This executes the deploy hook exactly as Certbot will at renewal
time: probe, copy fullchain.pem + privkey.pem, reload the proxy.
It is the best end-to-end test of the whole pipeline.

(The hook re-checks expiry and will refuse to push a stale cert.)" "Sync Now" "Skip"; then
    printf '\n'
    if $SUDO env "RENEWED_LINEAGE=/etc/letsencrypt/live/$LINEAGE_NAME" "$HOOK_PATH" 2>&1 | tee -a "$LOG_FILE"; then
      SYNCED="completed successfully"
      good "Initial sync completed."
    else
      $SUDO rm -f "$HOOK_PATH"
      die "Initial sync failed — the deploy hook has been removed so renewals stay clean. Log: $LOG_FILE"
    fi
  else
    SYNCED="skipped by user"
  fi
else
  info "Lineage /etc/letsencrypt/live/$LINEAGE_NAME does not exist yet; skipping initial sync."
  SYNCED="skipped (lineage not present yet)"
fi

# =============================================================
#  Summary
# =============================================================
if [[ -n "$STATIC_CERT_DIR" ]]; then
  MAPPING_TEXT="  (static) $STATIC_CERT_DIR
  reload: $STATIC_RELOAD"
else
  MAPPING_TEXT="$(list_found)
  reload: $PROBE_RELOAD"
fi

# Renewal advice tailored to the certbot actually on this box
# (CERTBOT_AUTO_HOOK was determined at the start, post-upgrade if taken).
if [[ $CERTBOT_AUTO_HOOK -eq 1 ]]; then
  RENEW_ADVICE="Certbot >= 2.3 is installed: when you renew

  sudo certbot certonly --manual -d '*.$BASE_DOMAIN' ...

the sync to the proxy fires AUTOMATICALLY. To sync by hand at
any time, run:

  sudo certsync"
else
  RENEW_ADVICE="Certbot on this server is OLDER than 2.3, so the sync does NOT
fire automatically after 'certbot certonly'. After each renewal,
run:

  sudo certsync

(The drift watchdog will warn you if you ever forget.)"
fi

SUMMARY="Setup completed successfully!

  Backend      : $(backend_desc "$BACKEND_CHOICE")
  Certificate  : /etc/letsencrypt/live/$LINEAGE_NAME
  Initial sync : $SYNCED

Discovered destinations on $NGINX_IP:
$MAPPING_TEXT

  Certbot hook : $HOOK_PATH
  Manual sync  : sudo certsync
  Sync log     : /var/log/certsync.log  (every hook run, timestamped)
  Watchdog     : $WATCHDOG_STATUS
  Probe script : $NGINX_USER@$NGINX_IP:~/cert-probe.sh
  SSH key      : $KEY_PATH
  Install log  : $LOG_FILE

The hook re-discovers cert locations on every renewal, so NPM
cert IDs changing (npm-7 -> npm-12) will not break the sync.

$RENEW_ADVICE"

ui_msg "Setup Complete" "$SUMMARY"

# =============================================================
#  Final step: reload TacticalRMM
#  The new SSH key and hook need TRMM's services restarted to
#  take effect. update.sh --force does this without installing
#  any TRMM update. We exec into it so sudo prompts appear on
#  the live terminal and the user lands back at the shell when
#  it finishes.
# =============================================================
UPDATE_SH="$SCRIPT_DIR/update.sh"

if [[ -f "$UPDATE_SH" ]]; then
  UPDATE_SH_NOTE="update.sh found at $SCRIPT_DIR/update.sh"
else
  UPDATE_SH_NOTE="update.sh was not found in $SCRIPT_DIR — it will be
downloaded from GitHub before running."
fi

RUN_TRMM_UPDATE=0
ui_confirm "Reload TacticalRMM" "Cert-sync setup is complete but
it still needs to be applied to Tactical RMM. 
If you don't already have the update.sh script in /opt/tacticalrmm, 
we will download the official script from github.

$UPDATE_SH_NOTE

Running update.sh --force does not install any TRMM update — it
simply restarts the TRMM services. You will be prompted for your
sudo password on the terminal after this dialog closes.

Reload TacticalRMM now?" "Reload Now" "Skip" && RUN_TRMM_UPDATE=1 || true

# No duplicate terminal summary needed: gum prints inline, so the
# Setup Complete box above is still on screen.

if [[ $RUN_TRMM_UPDATE -eq 1 ]]; then
  if [[ $EUID -eq 0 ]]; then
    # TRMM's update.sh refuses to run as root — it must be run as the
    # regular (tactical) user. Don't exec into a guaranteed failure.
    info "TacticalRMM's update.sh cannot run as root."
    info "Run it as your regular user:  cd $SCRIPT_DIR && ./update.sh --force"
    exit 0
  fi
  if [[ ! -f "$UPDATE_SH" ]]; then
    run_step "Downloading update.sh from amidaware/tacticalrmm" \
      wget -q -O "$UPDATE_SH" \
        "https://raw.githubusercontent.com/amidaware/tacticalrmm/master/update.sh"
    chmod +x "$UPDATE_SH"
  fi
  printf '\n%s%s Handing off to TacticalRMM update.sh --force ...%s\n\n' \
    "$C_CYAN" "$ARROW" "$C_RESET"
  cd "$SCRIPT_DIR"
  rm -rf "$TEMP_DIR"   # the EXIT trap will not fire across exec
  exec bash "$UPDATE_SH" --force
fi

exit 0
