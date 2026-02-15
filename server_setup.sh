#!/usr/bin/env bash
set -euo pipefail

# ============================================================
# server_setup.sh
# Base: Step 1 (Ubuntu runtime) + Step 2 (ordered inputs)
# ============================================================

ts()  { date -u +'%Y-%m-%dT%H:%M:%SZ'; }
log() { printf '[%s] %s\n' "$(ts)" "$*"; }
die() { log "ERROR: $*"; exit 1; }

need_cmd() { command -v "$1" >/dev/null 2>&1 || die "Missing required command: $1"; }

assert_runtime_ok() {
  [[ -n "${BASH_VERSION:-}" ]] || die "Run with bash (not sh)."
  (( BASH_VERSINFO[0] >= 4 )) || die "Bash >= 4 required."

  [[ -r /etc/os-release ]] || die "Cannot read /etc/os-release."
  grep -q '^ID=ubuntu$' /etc/os-release || die "This script is Ubuntu-only."

  need_cmd ssh
  need_cmd scp
  need_cmd git
  need_cmd awk
  need_cmd sed
  need_cmd grep
  need_cmd mktemp

  log "Runtime checks passed (Ubuntu)."
}

usage() {
  cat <<'EOF'
Usage:
  ./server_setup.sh [options]

Inputs (args override prompts; missing/invalid args will prompt):
  --host <ip-or-dns>            Remote server IP or hostname (FQDN required if hostname)
  --port <1-65535>              Current SSH port (prompted; Enter for 22)
  --root-user <name>            Current admin username (prompted; Enter for root)
  --root-pass <password>        Current admin password (accepted as-is; prompt recommended)
  --new-port <1-65535>          New SSH port (prompted; Enter to keep current)
  --new-user <name>             New admin username
  --new-pass <password>         New admin password (must be strong)
  --repo <github-url>           GitHub repo to clone on remote (/tmp/...) later
  --connect-name <name>         Local connect command name to generate later

Output mode:
  --verbose                     Verbose output
  --silent                      Milestones only

Help:
  -h, --help                    Show this help

Examples:
  ./server_setup.sh --host 203.0.113.10
  ./server_setup.sh --host vps.example.com --port 22 --root-user root --new-user somniac \
    --repo https://github.com/user/repo.git --connect-name connect_server --silent

Notes:
  - Current root/admin password is NOT validated (it may be weak/blank).
  - New password IS validated for strength.
  - Hostnames must be FQDN-like (contain a dot) to avoid accepting junk like "g".
EOF
}

# ----------------------------
# Globals + arg presence flags
# ----------------------------

HOST=""
PORT=""
ROOT_USER=""
ROOT_PASS=""

NEW_PORT=""
NEW_USER=""
NEW_PASS=""

REPO_URL=""
CONNECT_NAME=""
RUN_MODE=""

HOST_SET=0
PORT_SET=0
ROOT_USER_SET=0
ROOT_PASS_SET=0
NEW_PORT_SET=0
NEW_USER_SET=0
NEW_PASS_SET=0
REPO_SET=0
CONNECT_SET=0
MODE_SET=0

info() { log "$*"; }
debug() { :; }

set_run_mode() {
  case "$RUN_MODE" in
    verbose) debug() { log "$*"; } ;;
    silent)  debug() { :; } ;;
    *) die "Invalid run mode." ;;
  esac
}

# ----------------------------
# Validators (return 0/1 only)
# ----------------------------

is_ipv4() {
  local ip="$1" IFS=.
  [[ "$ip" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || return 1
  local o1 o2 o3 o4
  read -r o1 o2 o3 o4 <<<"$ip"
  for o in "$o1" "$o2" "$o3" "$o4"; do
    [[ "$o" =~ ^[0-9]+$ ]] || return 1
    (( o >= 0 && o <= 255 )) || return 1
  done
}

is_hostname() {
  local h="$1"
  # FQDN-ish: must contain a dot and only valid hostname chars
  [[ "$h" =~ ^[A-Za-z0-9-]+\.[A-Za-z0-9.-]+$ ]]
}

validate_host() { is_ipv4 "$1" || is_hostname "$1"; }

validate_port() {
  [[ "$1" =~ ^[0-9]+$ ]] && (( $1 >= 1 && $1 <= 65535 ))
}

validate_username() {
  # Keep Linux-valid, including short names like "g" if you want it.
  [[ "$1" =~ ^[a-z_][a-z0-9_-]{0,31}$ ]]
}

validate_repo() {
  [[ "$1" =~ ^https://github\.com/[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+(\.git)?$ ]] ||
  [[ "$1" =~ ^git@github\.com:[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+(\.git)?$ ]]
}

validate_connect_name() {
  [[ "$1" =~ ^[A-Za-z_][A-Za-z0-9_-]{0,63}$ ]]
}

validate_new_password() {
  local p="$1"
  [[ -n "$p" ]] || return 1
  (( ${#p} >= 10 )) || return 1
  [[ "$p" == *[a-z]* ]] || return 1
  [[ "$p" == *[A-Z]* ]] || return 1
  [[ "$p" == *[0-9]* ]] || return 1
  [[ "$p" == *[^A-Za-z0-9]* ]] || return 1
  return 0
}

# ----------------------------
# Prompt helpers (immediate validation + re-prompt)
# ----------------------------

prompt_with_validation() {
  local varname="$1"
  local label="$2"
  local example="$3"
  local validator="$4"
  local value=""

  while true; do
    printf "%s\n" "$label"
    [[ -n "$example" ]] && printf "e.g. %s\n" "$example"
    read -r -p "> " value

    if [[ -z "$value" ]]; then
      printf "Invalid input. Try again.\n\n"
      continue
    fi

    if "$validator" "$value"; then
      printf -v "$varname" '%s' "$value"
      break
    else
      printf "Invalid input. Try again.\n\n"
    fi
  done
}

prompt_secret_with_validation() {
  local varname="$1"
  local label="$2"
  local validator="$3"
  local value=""

  while true; do
    printf "%s\n" "$label"
    read -r -s -p "> " value
    printf "\n"

    if [[ -z "$value" ]]; then
      printf "Invalid input. Try again.\n\n"
      continue
    fi

    if "$validator" "$value"; then
      printf -v "$varname" '%s' "$value"
      break
    else
      printf "Password must be 10+ chars and include upper, lower, number, and symbol.\n\n"
    fi
  done
}

# ----------------------------
# Args parsing (sets *_SET flags)
# ----------------------------

parse_args() {
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --host) HOST="${2:-}"; HOST_SET=1; shift 2 ;;
      --port) PORT="${2:-}"; PORT_SET=1; shift 2 ;;
      --root-user) ROOT_USER="${2:-}"; ROOT_USER_SET=1; shift 2 ;;
      --root-pass) ROOT_PASS="${2:-}"; ROOT_PASS_SET=1; shift 2 ;;
      --new-port) NEW_PORT="${2:-}"; NEW_PORT_SET=1; shift 2 ;;
      --new-user) NEW_USER="${2:-}"; NEW_USER_SET=1; shift 2 ;;
      --new-pass) NEW_PASS="${2:-}"; NEW_PASS_SET=1; shift 2 ;;
      --repo) REPO_URL="${2:-}"; REPO_SET=1; shift 2 ;;
      --connect-name) CONNECT_NAME="${2:-}"; CONNECT_SET=1; shift 2 ;;
      --verbose) RUN_MODE="verbose"; MODE_SET=1; shift ;;
      --silent) RUN_MODE="silent"; MODE_SET=1; shift ;;
      -h|--help) usage; exit 0 ;;
      *) die "Unknown argument: $1 (use --help)" ;;
    esac
  done
}

# ----------------------------
# Step 2: Ordered input collection
# Order requested:
# 1 host
# 2 current port (enter=22)
# 3 current root user (enter=root)
# 4 current password (accept as-is)
# 5 new port (enter=keep same)
# 6 new admin user
# 7 new password (strong)
# 8 git repo
# 9 command name
# 10 silent?
# ----------------------------

collect_and_validate_inputs() {

  # 1) Host
  if [[ "$HOST_SET" -eq 1 ]] && ! validate_host "$HOST"; then HOST=""; fi
  [[ -n "$HOST" ]] || prompt_with_validation HOST "Server IP address:" "184.225.112.45" validate_host

  # 2) Current port (always ask unless provided AND valid)
  if [[ "$PORT_SET" -eq 1 ]] && validate_port "$PORT"; then
    : # keep
  else
    while true; do
      printf "Current SSH port (Enter for 22):\n"
      read -r -p "> " PORT
      [[ -z "$PORT" ]] && PORT="22"
      validate_port "$PORT" && break
      printf "Invalid port. Try again.\n\n"
    done
  fi

  # 3) Current admin user (always ask unless provided AND valid)
  if [[ "$ROOT_USER_SET" -eq 1 ]] && validate_username "$ROOT_USER"; then
    : # keep
  else
    while true; do
      printf "Remote administrative username (Enter for root):\n"
      read -r -p "> " ROOT_USER
      [[ -z "$ROOT_USER" ]] && ROOT_USER="root"
      validate_username "$ROOT_USER" && break
      printf "Invalid username. Try again.\n\n"
    done
  fi

  # 4) Current password (accept as-is; if not provided via args, prompt once)
  if [[ "$ROOT_PASS_SET" -ne 1 ]]; then
    printf "Current password for %s:\n" "$ROOT_USER"
    read -r -s -p "> " ROOT_PASS
    printf "\n"
  fi

  # 5) New port (Enter keeps current; always ask unless provided AND valid)
  if [[ "$NEW_PORT_SET" -eq 1 ]] && validate_port "$NEW_PORT"; then
    : # keep
  else
    while true; do
      printf "New SSH port (Enter to keep %s):\n" "$PORT"
      read -r -p "> " NEW_PORT
      [[ -z "$NEW_PORT" ]] && NEW_PORT="$PORT"
      validate_port "$NEW_PORT" && break
      printf "Invalid port. Try again.\n\n"
    done
  fi

  # 6) New admin user
  if [[ "$NEW_USER_SET" -eq 1 ]] && ! validate_username "$NEW_USER"; then NEW_USER=""; fi
  [[ -n "$NEW_USER" ]] || prompt_with_validation NEW_USER "New administrative username:" "" validate_username

  # 7) New password (strong)
  if [[ "$NEW_PASS_SET" -eq 1 ]] && ! validate_new_password "$NEW_PASS"; then NEW_PASS=""; fi
  [[ -n "$NEW_PASS" ]] || prompt_secret_with_validation NEW_PASS "Password for $NEW_USER:" validate_new_password

  # 8) Git repo
  if [[ "$REPO_SET" -eq 1 ]] && ! validate_repo "$REPO_URL"; then REPO_URL=""; fi
  [[ -n "$REPO_URL" ]] || prompt_with_validation REPO_URL "GitHub repository URL:" "https://github.com/user/repo.git" validate_repo

  # 9) Command name
  if [[ "$CONNECT_SET" -eq 1 ]] && ! validate_connect_name "$CONNECT_NAME"; then CONNECT_NAME=""; fi
  [[ -n "$CONNECT_NAME" ]] || prompt_with_validation CONNECT_NAME "Local connect command name:" "connect_server" validate_connect_name

  # 10) Silent mode (only ask if not set by args)
  if [[ "$MODE_SET" -ne 1 ]]; then
    while true; do
      printf "Run in silent mode? (y/n):\n"
      read -r -p "> " choice
      case "$choice" in
        y|Y) RUN_MODE="silent"; break ;;
        n|N) RUN_MODE="verbose"; break ;;
        *) printf "Enter y or n.\n\n" ;;
      esac
    done
  fi

  set_run_mode
  info "Inputs collected and validated."
  debug "HOST=$HOST"
  debug "PORT=$PORT"
  debug "ROOT_USER=$ROOT_USER"
  debug "NEW_PORT=$NEW_PORT"
  debug "NEW_USER=$NEW_USER"
  debug "REPO_URL=$REPO_URL"
  debug "CONNECT_NAME=$CONNECT_NAME"
  debug "RUN_MODE=$RUN_MODE"
}

# ----------------------------
# Step 3: SSH password session (no sshpass) + create sudo user + verify login
# ----------------------------

cleanup_files=()
cleanup() {
  for f in "${cleanup_files[@]:-}"; do
    [[ -n "$f" && -e "$f" ]] && rm -f "$f" || true
  done
}
trap cleanup EXIT

make_askpass() {
  # Creates a tiny helper that prints the password to stdout (used by ssh)
  # Usage: make_askpass "password" -> echoes path
  local pw="$1"
  local f
  f="$(mktemp)"
  cleanup_files+=("$f")
  chmod 700 "$f"
  # Use printf to avoid a trailing newline surprises (ssh is fine either way)
  cat >"$f" <<EOF
#!/usr/bin/env sh
printf '%s' "$(printf "%s" "$pw" | sed "s/'/'\\\\''/g")"
EOF
  echo "$f"
}

ssh_pw_run() {
  # Run a command remotely using password auth via SSH_ASKPASS (no sshpass).
  # Args: user host port password command
  local user="$1" host="$2" port="$3" pass="$4" cmd="$5"
  local askpass
  askpass="$(make_askpass "$pass")"

  # Force SSH to request password via askpass, non-interactive.
  # setsid detaches from tty so ssh uses SSH_ASKPASS.
  DISPLAY=dummy \
  SSH_ASKPASS="$askpass" \
  SSH_ASKPASS_REQUIRE=force \
  setsid -w ssh \
    -o PreferredAuthentications=password \
    -o PubkeyAuthentication=no \
    -o NumberOfPasswordPrompts=1 \
    -o StrictHostKeyChecking=accept-new \
    -o ConnectTimeout=10 \
    -p "$port" \
    "${user}@${host}" -- "bash -lc $(printf '%q' "$cmd")"
}

ssh_pw_test() {
  # Returns 0 if password login works, non-zero if not.
  local user="$1" host="$2" port="$3" pass="$4"
  ssh_pw_run "$user" "$host" "$port" "$pass" "true" >/dev/null 2>&1
}

b64() { printf '%s' "$1" | base64 -w0; }

create_admin_user_remote() {
  info "Step 3.1: Testing password login as ${ROOT_USER}@${HOST}:${PORT} ..."
  if ! ssh_pw_test "$ROOT_USER" "$HOST" "$PORT" "$ROOT_PASS"; then
    die "Cannot login with password as ${ROOT_USER}@${HOST}:${PORT}. Likely PasswordAuthentication is disabled, wrong password, wrong port, or root login blocked."
  fi
  info "Root/admin password login OK."

  # We will avoid leaking passwords into shell quoting by passing base64 and decoding remotely.
  local new_user_b64 new_pass_b64
  new_user_b64="$(b64 "$NEW_USER")"
  new_pass_b64="$(b64 "$NEW_PASS")"

  info "Step 3.2: Creating/updating user '$NEW_USER' with sudo privileges..."
  ssh_pw_run "$ROOT_USER" "$HOST" "$PORT" "$ROOT_PASS" "
    set -euo pipefail

    NEW_USER=\$(printf '%s' '$new_user_b64' | base64 -d)
    NEW_PASS=\$(printf '%s' '$new_pass_b64' | base64 -d)

    # Create user if missing (with home dir)
    if ! id -u \"\$NEW_USER\" >/dev/null 2>&1; then
      useradd -m -s /bin/bash \"\$NEW_USER\"
    fi

    # Set password (accepts weak/strong; your local validation enforces strong)
    printf '%s:%s\n' \"\$NEW_USER\" \"\$NEW_PASS\" | chpasswd

    # Ensure sudo privileges (Ubuntu uses group 'sudo')
    usermod -aG sudo \"\$NEW_USER\"

    # Ensure home ownership is correct
    if [ -d \"/home/\$NEW_USER\" ]; then
      chown -R \"\$NEW_USER:\$NEW_USER\" \"/home/\$NEW_USER\" || true
    fi

    echo 'OK'
  " >/dev/null

  info "User '$NEW_USER' created/updated and added to sudo."
}

verify_new_user_login() {
  info "Step 3.3: Testing password login as ${NEW_USER}@${HOST}:${PORT} ..."
  if ! ssh_pw_test "$NEW_USER" "$HOST" "$PORT" "$NEW_PASS"; then
    die "New user password login failed on ${NEW_USER}@${HOST}:${PORT}. Likely PasswordAuthentication is disabled for users, or account not created correctly."
  fi
  info "New user password login OK."
}

run_step3_bootstrap() {
  create_admin_user_remote
  verify_new_user_login
  info "Step 3 complete (no SSH hardening changes yet)."
}

# ----------------------------
# Step 4: Port change (optional) + per-host key + install pubkey + key login test
# ----------------------------

sanitize_host_for_filename() {
  # 82.29.190.13 -> 82_29_190_13
  echo "$1" | sed 's/[^A-Za-z0-9]/_/g'
}

ensure_local_keypair() {
  local host_s key_dir

  host_s="$(sanitize_host_for_filename "$HOST")"
  key_dir="${HOME}/.ssh/server_setup_keys"
  mkdir -p "$key_dir"
  chmod 700 "$key_dir"

  KEY_PATH="${key_dir}/${CONNECT_NAME}_${host_s}_ed25519"
  PUB_PATH="${KEY_PATH}.pub"

  # If key already exists → delete both private and public
  if [[ -f "$KEY_PATH" || -f "$PUB_PATH" ]]; then
    info "Existing keypair detected. Deleting old key..."
    rm -f "$KEY_PATH" "$PUB_PATH"
  fi

  info "Generating new ed25519 keypair: $KEY_PATH"
  ssh-keygen -t ed25519 -a 64 -f "$KEY_PATH" -N "" -C "${CONNECT_NAME}@${HOST}" >/dev/null

  chmod 600 "$KEY_PATH"
  chmod 644 "$PUB_PATH"
}

# password-based sudo runner as NEW_USER (because Step 3 proved it works)
sudo_as_new_user_pw() {
  local cmd="$1"

  # Run sudo with password supplied via stdin (-S). Use a known prompt to avoid weird parsing.
  ssh_pw_run "$NEW_USER" "$HOST" "$PORT" "$NEW_PASS" "
    set -euo pipefail
    printf '%s\n' '$NEW_PASS' | sudo -S -p '[sudo_pw] ' bash -lc $(printf '%q' "$cmd")
  "
}


install_pubkey_for_new_user() {
  info "Installing public key for $NEW_USER on server..."
  local pub_b64
  pub_b64="$(base64 -w0 < "$PUB_PATH")"

  sudo_as_new_user_pw "
    set -euo pipefail
    u='$NEW_USER'
    home=\$(getent passwd \"\$u\" | cut -d: -f6)
    sshdir=\"\$home/.ssh\"
    auth=\"\$sshdir/authorized_keys\"

    install -d -m 0700 -o \"\$u\" -g \"\$u\" \"\$sshdir\"
    touch \"\$auth\"
    chown \"\$u\":\"\$u\" \"\$auth\"
    chmod 0600 \"\$auth\"

    pub=\$(printf '%s' '$pub_b64' | base64 -d)

    # idempotent append
    grep -qxF \"\$pub\" \"\$auth\" || echo \"\$pub\" >> \"\$auth\"
  " >/dev/null

  info "Public key installed."
}

set_ssh_port_if_needed() {
  if [[ "$NEW_PORT" == "$PORT" ]]; then
    info "SSH port unchanged ($PORT). Skipping port change."
    return 0
  fi

  info "Setting SSH port to $NEW_PORT (current $PORT)..."

  # 1) Write sshd Port config (fine, but socket activation controls binding)
  sudo_as_new_user_pw "
    set -euo pipefail
    f='/etc/ssh/sshd_config.d/05-port.conf'
    tmp=\$(mktemp)
    cat >\"\$tmp\" <<EOF
# 05-port.conf - managed by server_setup.sh
Port $NEW_PORT
EOF
    install -m 0644 \"\$tmp\" \"\$f\"
    rm -f \"\$tmp\"

    sshd -t
  " >/dev/null

  # 2) Add BOTH ports to ssh.socket via drop-in (safe transition)
  info "Updating ssh.socket to listen on $PORT and $NEW_PORT (transition)..."
  sudo_as_new_user_pw "
    set -euo pipefail
    mkdir -p /etc/systemd/system/ssh.socket.d
    cat >/etc/systemd/system/ssh.socket.d/override.conf <<'EOF'
[Socket]
ListenStream=
ListenStream=0.0.0.0:${PORT}
ListenStream=[::]:${PORT}
ListenStream=0.0.0.0:${NEW_PORT}
ListenStream=[::]:${NEW_PORT}
EOF
    systemctl daemon-reload
    systemctl restart ssh.socket
  " >/dev/null

  info "Port transition applied. Testing key login on $NEW_PORT before closing $PORT..."

  # 3) Verify key login works on NEW_PORT (critical safety check)
  test_key_login "$NEW_PORT"

  # 4) Now remove old port from ssh.socket (close 22)
  info "Key login on $NEW_PORT confirmed. Removing old port $PORT from ssh.socket..."
  sudo_as_new_user_pw "
    set -euo pipefail
    cat >/etc/systemd/system/ssh.socket.d/override.conf <<'EOF'
[Socket]
ListenStream=
ListenStream=0.0.0.0:${NEW_PORT}
ListenStream=[::]:${NEW_PORT}
EOF
    systemctl daemon-reload
    systemctl restart ssh.socket
  " >/dev/null

  info "Old port $PORT removed. ssh.socket now listens only on $NEW_PORT."
}


test_key_login() {
  local port_to_test="$1"
  info "Testing key login: ${NEW_USER}@${HOST}:${port_to_test} ..."
  ssh -i "$KEY_PATH" \
    -p "$port_to_test" \
    -o BatchMode=yes \
    -o StrictHostKeyChecking=accept-new \
    -o ConnectTimeout=10 \
    "${NEW_USER}@${HOST}" -- "true" >/dev/null

  info "Key login OK on port $port_to_test."
}

create_connect_command() {
  info "Creating local connect command..."

  local bin_dir cmd_path

  bin_dir="${HOME}/.local/bin"
  mkdir -p "$bin_dir"

  cmd_path="${bin_dir}/${CONNECT_NAME}"

  # Always overwrite to keep deterministic
  cat > "$cmd_path" <<EOF
#!/usr/bin/env bash
ssh -i "${KEY_PATH}" -p "${NEW_PORT}" "${NEW_USER}@${HOST}"
EOF

  chmod +x "$cmd_path"

  info "Command created: ${cmd_path}"

  # Inform user if ~/.local/bin is not in PATH
  if ! echo "$PATH" | grep -q "$bin_dir"; then
    info "NOTE: ${bin_dir} is not in your PATH."
    info "Add this to your shell config:"
    info "export PATH=\"\$HOME/.local/bin:\$PATH\""
  fi
}

run_step4_port_and_keys() {
  ensure_local_keypair
  install_pubkey_for_new_user
  set_ssh_port_if_needed

  test_key_login "$NEW_PORT"

  create_connect_command

  info "Step 4 complete."
}

main() {
  assert_runtime_ok
  parse_args "$@"
  collect_and_validate_inputs
  run_step3_bootstrap
  run_step4_port_and_keys
}

main "$@"
