#!/usr/bin/env bash

set -Eeuo pipefail

RUN_LOG_FILE=""
RUN_LOG_COMPONENT_DIR=""
RUN_STARTED_AT=""

# Node Vault Linux bootstrap installer.
# Supported package-manager families: APT, DNF and pacman.

trap 'status=$?; printf "[ERROR] Failed at line %s (exit %s).\n" "$LINENO" "$status" >&2; if [[ -n "${RUN_LOG_FILE:-}" ]]; then printf "Run log: %s\n" "$RUN_LOG_FILE" >&2; if [[ -n "${RUN_LOG_COMPONENT_DIR:-}" ]]; then printf "Backend/frontend logs: %s\n" "$RUN_LOG_COMPONENT_DIR" >&2; fi; else printf "Run log: not created (failure happened before log setup).\n" >&2; fi; exit "$status"' ERR

log() {
    printf '\n\033[1;34m[INFO]\033[0m %s\n' "$1"
}

fail() {
    printf '\n\033[1;31m[ERROR]\033[0m %s\n' "$1" >&2
    if [[ -n "$RUN_LOG_FILE" ]]; then
        printf 'Run log: %s\n' "$RUN_LOG_FILE" >&2
        printf 'Backend/frontend logs: %s\n' "$RUN_LOG_COMPONENT_DIR" >&2
    else
        printf 'Run log: not created (failure happened before log setup).\n' >&2
    fi
    exit 1
}

setup_run_logging() {
    local stage="$1"
    local log_dir="$HOME/node-vault-logs"
    local timestamp="$(date +%Y%m%d-%H%M%S)"

    [[ ! -L "$log_dir" ]] || fail "The run log directory is a symlink: $log_dir"
    mkdir -p -- "$log_dir" || fail "Could not create the run log directory: $log_dir"
    chmod 0700 -- "$log_dir" || fail "Could not restrict permissions on the run log directory."
    umask 077
    RUN_LOG_FILE="$(mktemp --tmpdir="$log_dir" --suffix=.log "$stage-$timestamp-XXXXXX")" ||
        fail "Could not create a private run log in $log_dir."
    chmod 0600 -- "$RUN_LOG_FILE" || fail "Could not restrict permissions on the run log file."
    RUN_LOG_COMPONENT_DIR="${RUN_LOG_FILE%.log}.components"
    mkdir -m 0700 -- "$RUN_LOG_COMPONENT_DIR" || fail "Could not create private backend/frontend log files."
    RUN_STARTED_AT="$(date --iso-8601=seconds)"
    exec > >(tee -a "$RUN_LOG_FILE") 2>&1
    printf '[INFO] Full run output is being saved to: %s\n' "$RUN_LOG_FILE"
    printf '[INFO] Backend/frontend command output is being saved under: %s\n' "$RUN_LOG_COMPONENT_DIR"
}

run_project_command() {
    local component="$1"
    local project_dir="$2"
    local component_log="$RUN_LOG_COMPONENT_DIR/$component.log"
    shift 2

    log "Running $component command; output is also saved to $component_log"
    (
        cd -- "$project_dir"
        "$@"
    ) 2>&1 | tee -a "$component_log"
}

log_selinux_denials() {
    local audit_date=""
    local audit_time=""

    command -v ausearch >/dev/null 2>&1 || {
        log "ausearch is unavailable; SELinux audit details were not collected."
        return 0
    }

    audit_date="$(date -d "$RUN_STARTED_AT" '+%m/%d/%Y' 2>/dev/null)" || audit_date=""
    audit_time="$(date -d "$RUN_STARTED_AT" '+%H:%M:%S' 2>/dev/null)" || audit_time=""
    log "SELinux AVC records since this installer started (if any):"
    if [[ -n "$audit_date" && -n "$audit_time" ]]; then
        sudo ausearch -m AVC,USER_AVC -ts "$audit_date" "$audit_time" -i || true
    else
        sudo ausearch -m AVC,USER_AVC -ts recent -i || true
    fi
}

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
LIB_DIR="$SCRIPT_DIR/lib"

source "$LIB_DIR/detection.sh"
source "$LIB_DIR/repository-config.sh"

if [[ "$EUID" -eq 0 ]]; then
    fail "Do not run this script as root. Run it as a normal user."
fi

command -v sudo >/dev/null 2>&1 || fail "sudo is required."
[[ -r /etc/os-release ]] || fail "Cannot identify Linux distribution."
command -v tee >/dev/null 2>&1 || fail "tee is required to save the installer log."

setup_run_logging install

load_repository_config "$SCRIPT_DIR"

detect_package_manager
source "$LIB_DIR/package-managers/${PACKAGE_MANAGER}.sh"

case "$(uname -m)" in
    x86_64|amd64)
        MKCERT_ARCH="amd64"
        ;;
    aarch64|arm64)
        MKCERT_ARCH="arm64"
        ;;
    *)
        fail "Unsupported CPU architecture for mkcert: $(uname -m)"
        ;;
esac

INSTALL_DIR="${INSTALL_DIR:-$HOME/node-vault}"
BACKEND_DIR="$INSTALL_DIR/backend"
FRONTEND_DIR="$INSTALL_DIR/frontend"

DB_NAME="${DB_NAME:-nodevault}"
DB_USER="${DB_USER:-nodevault_user}"
DB_PORT="5432"

BACKEND_REPO="${BACKEND_REPO:-$BACKEND_REPO_URL}"
FRONTEND_REPO="${FRONTEND_REPO:-$FRONTEND_REPO_URL}"
NVM_VERSION="${NVM_VERSION:-0.42.0}"
NVM_DIR="${NVM_DIR:-$HOME/.nvm}"
export NVM_DIR

[[ -n "$BACKEND_REPO" ]] || fail "Backend repository URL cannot be empty."
[[ -n "$FRONTEND_REPO" ]] || fail "Frontend repository URL cannot be empty."
[[ "$DB_NAME" =~ ^[A-Za-z_][A-Za-z0-9_]{0,62}$ ]] || fail "DB_NAME must be a PostgreSQL identifier of at most 63 ASCII letters, digits, or underscores, starting with a letter or underscore."
[[ "$DB_USER" =~ ^[A-Za-z_][A-Za-z0-9_]{0,62}$ ]] || fail "DB_USER must be a PostgreSQL identifier of at most 63 ASCII letters, digits, or underscores, starting with a letter or underscore."
[[ "$NVM_VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || fail "NVM_VERSION must be a version such as 0.42.0."

log "Detected: ${PRETTY_NAME:-Linux} ($PACKAGE_MANAGER)"
log "Requesting administrator permission..."
sudo -v

log "Installing system dependencies..."
install_system_dependencies

log "Preparing PostgreSQL..."
initialize_postgresql
start_postgresql

log "Verifying PostgreSQL..."
pg_isready -h 127.0.0.1 -p "$DB_PORT"
sudo -u postgres psql -X -v ON_ERROR_STOP=1 -c 'SELECT version();' >/dev/null

TMP_DIR="$(mktemp -d)"
cleanup() {
    if [[ -n "${TMP_DIR:-}" && -d "$TMP_DIR" ]]; then
        rm -rf -- "$TMP_DIR"
    fi
}
trap cleanup EXIT

log "Installing mkcert..."
curl -fsSL --retry 3 \
    "https://dl.filippo.io/mkcert/latest?for=linux/${MKCERT_ARCH}" \
    -o "$TMP_DIR/mkcert"
chmod 0755 "$TMP_DIR/mkcert"
sudo install -m 0755 "$TMP_DIR/mkcert" /usr/local/bin/mkcert

log "Installing local Certificate Authority..."
mkcert -install

CAROOT="$(mkcert -CAROOT)"
ROOT_CA_CERT="$CAROOT/rootCA.pem"

[[ -f "$ROOT_CA_CERT" ]] ||
    fail "mkcert root CA certificate was not found."

log "Preparing Node.js version manager..."
if [[ ! -s "$NVM_DIR/nvm.sh" ]]; then
    curl -fsSL --retry 3 \
        "https://raw.githubusercontent.com/nvm-sh/nvm/v${NVM_VERSION}/install.sh" \
        -o "$TMP_DIR/nvm-install.sh"
    PROFILE="$HOME/.bashrc" bash "$TMP_DIR/nvm-install.sh"
fi

[[ -s "$NVM_DIR/nvm.sh" ]] || fail "nvm installation failed."
source "$NVM_DIR/nvm.sh"

log "Preparing Node Vault installation at $INSTALL_DIR..."
mkdir -p "$INSTALL_DIR"

clone_repository() {
    local repo_url="$1"
    local destination="$2"
    local repo_name="$3"

    if [[ -d "$destination/.git" ]]; then
        log "$repo_name repository already exists; reusing it without updating."
        return
    fi

    if [[ -e "$destination" ]]; then
        fail "$destination exists but is not a Git repository. Move it or choose another INSTALL_DIR."
    fi

    log "Cloning $repo_name..."
    git clone "$repo_url" "$destination"
}

clone_repository "$BACKEND_REPO" "$BACKEND_DIR" "Backend"
clone_repository "$FRONTEND_REPO" "$FRONTEND_DIR" "Frontend"

[[ -f "$BACKEND_DIR/package.json" ]] || fail "Backend package.json not found."
[[ -f "$FRONTEND_DIR/package.json" ]] || fail "Frontend package.json not found."

MIGRATION_FILE="$BACKEND_DIR/database/migrations/001_initial_schema.sql"
[[ -f "$MIGRATION_FILE" ]] || fail "SQL migration not found: $MIGRATION_FILE"

if [[ -e "$BACKEND_DIR/.env" || -e "$FRONTEND_DIR/.env.production" ]]; then
    fail "Existing environment files detected. Refusing to overwrite them. Back them up or choose another INSTALL_DIR."
fi

read_nvmrc() {
    local nvmrc_file="$1"
    local version=""

    IFS= read -r version < "$nvmrc_file" || :
    version="${version//$'\r'/}"
    version="${version#"${version%%[![:space:]]*}"}"
    version="${version%"${version##*[![:space:]]}"}"

    [[ -n "$version" ]] || fail "$nvmrc_file is empty."
    [[ "$version" != *[[:space:]]* ]] || fail "$nvmrc_file must contain one Node.js version or nvm alias on its first line."
    [[ "$version" =~ ^[[:alnum:]_.*/-]+$ ]] || fail "$nvmrc_file contains unsupported characters."

    printf '%s' "$version"
}

BACKEND_NODE_VERSION=""
FRONTEND_NODE_VERSION=""
if [[ -f "$BACKEND_DIR/.nvmrc" ]]; then
    BACKEND_NODE_VERSION="$(read_nvmrc "$BACKEND_DIR/.nvmrc")"
fi
if [[ -f "$FRONTEND_DIR/.nvmrc" ]]; then
    FRONTEND_NODE_VERSION="$(read_nvmrc "$FRONTEND_DIR/.nvmrc")"
fi

if [[ -n "$BACKEND_NODE_VERSION" && -n "$FRONTEND_NODE_VERSION" && "$BACKEND_NODE_VERSION" != "$FRONTEND_NODE_VERSION" ]]; then
    fail "Backend and frontend .nvmrc files differ. Set them to the same Node.js version before installing."
fi

NODE_VERSION="${BACKEND_NODE_VERSION:-$FRONTEND_NODE_VERSION}"
if [[ -n "$NODE_VERSION" ]]; then
    log "Installing Node.js version declared in .nvmrc: $NODE_VERSION"
    nvm install "$NODE_VERSION"
else
    log "Neither repository has a .nvmrc; installing the current Node.js LTS as a fallback."
    nvm install --lts
fi

INSTALLED_NODE_VERSION="$(nvm current)"
nvm alias default "$INSTALLED_NODE_VERSION"

NODE_BIN="$(nvm which "$INSTALLED_NODE_VERSION")"

[[ -x "$NODE_BIN" ]] ||
    fail "Could not locate the installed Node.js executable."

log "Node.js executable: $NODE_BIN"

log "Generating PostgreSQL credentials..."
DB_PASSWORD="$(od -An -N32 -tx1 /dev/urandom | tr -d ' \n')"
[[ ${#DB_PASSWORD} -eq 64 ]] || fail "Failed to generate database password."

log "Configuring PostgreSQL role and database..."
sudo -u postgres psql -X -v ON_ERROR_STOP=1 \
    -v db_user="$DB_USER" \
    -v db_password="$DB_PASSWORD" \
    -v db_name="$DB_NAME" <<'SQL'
SELECT format(
    'CREATE ROLE %I WITH LOGIN PASSWORD %L',
    :'db_user',
    :'db_password'
)
WHERE NOT EXISTS (
    SELECT FROM pg_roles WHERE rolname = :'db_user'
)
\gexec

SELECT format(
    'ALTER ROLE %I WITH LOGIN PASSWORD %L',
    :'db_user',
    :'db_password'
)
\gexec

SELECT format(
    'CREATE DATABASE %I OWNER %I',
    :'db_name',
    :'db_user'
)
WHERE NOT EXISTS (
    SELECT FROM pg_database WHERE datname = :'db_name'
)
\gexec

SELECT format(
    'ALTER DATABASE %I OWNER TO %I',
    :'db_name',
    :'db_user'
)
\gexec
SQL

log "Applying the initial database migration..."
PGPASSWORD="$DB_PASSWORD" psql \
    -X \
    -h 127.0.0.1 \
    -p "$DB_PORT" \
    -U "$DB_USER" \
    -d "$DB_NAME" \
    -v ON_ERROR_STOP=1 \
    --single-transaction \
    -f "$MIGRATION_FILE"

log "Detecting a LAN IPv4 address..."
LAN_IP="$(ip -4 route get 1.1.1.1 2>/dev/null | awk '{for (i = 1; i <= NF; i++) if ($i == "src") {print $(i + 1); exit}}')"
if [[ -z "$LAN_IP" ]]; then
    LAN_IP="$(ip -4 -o address show scope global | awk 'NR == 1 {split($4, address, "/"); print address[1]; exit}')"
fi
[[ -n "$LAN_IP" ]] || fail "Could not determine a LAN IPv4 address."

log "Generating HTTPS certificates..."

CERT_DIR="$TMP_DIR/certificates"
mkdir -p "$CERT_DIR"

(
    cd "$CERT_DIR"
    mkcert localhost 127.0.0.1 "$LAN_IP"
)

CERT_FILE="$CERT_DIR/localhost+2.pem"
KEY_FILE="$CERT_DIR/localhost+2-key.pem"

[[ -f "$CERT_FILE" && -f "$KEY_FILE" ]] ||
    fail "HTTPS certificate generation failed."

JWT_KEY="$(od -An -N32 -tx1 /dev/urandom | tr -d ' \n')"
JWT_REFRESH_KEY="$(od -An -N32 -tx1 /dev/urandom | tr -d ' \n')"
[[ ${#JWT_KEY} -eq 64 && ${#JWT_REFRESH_KEY} -eq 64 ]] || fail "Failed to generate application secrets."

log "Installing HTTPS certificates..."

mkdir -p "$BACKEND_DIR/keys" "$FRONTEND_DIR/keys"

install -m 0644 \
    "$CERT_FILE" \
    "$BACKEND_DIR/keys/localhost+2.pem"

install -m 0600 \
    "$KEY_FILE" \
    "$BACKEND_DIR/keys/localhost+2-key.pem"

install -m 0644 \
    "$CERT_FILE" \
    "$FRONTEND_DIR/keys/localhost+2.pem"

install -m 0600 \
    "$KEY_FILE" \
    "$FRONTEND_DIR/keys/localhost+2-key.pem"

log "Preparing root CA certificate for other devices..."

mkdir -p "$INSTALL_DIR/certificates"

ROOT_CA_COPY="$INSTALL_DIR/certificates/rootCA.pem"

install -m 0644 "$ROOT_CA_CERT" "$ROOT_CA_COPY"

log "Generating backend environment configuration..."
umask 077
cat > "$BACKEND_DIR/.env" <<EOF
POSTGRES_HOSTNAME='127.0.0.1'
POSTGRES_DB_NAME='$DB_NAME'
POSTGRES_DB_PORT='$DB_PORT'
POSTGRES_PASSWORD='$DB_PASSWORD'
POSTGRES_DB_USER='$DB_USER'

JWT_KEY='$JWT_KEY'
JWT_REFRESH_KEY='$JWT_REFRESH_KEY'

JWT_EXPIRES_IN='30s'
JWT_REFRESH_EXPIRES_IN='7d'

FRONTEND_URL='https://$LAN_IP:8000'
EOF

log "Generating frontend environment configuration..."
cat > "$FRONTEND_DIR/.env.production" <<'EOF'
VITE_BACKEND_URL=
VITE_VAULT_UNLOCK_TIMEOUT_MS=900000
EOF
chmod 600 "$BACKEND_DIR/.env" "$FRONTEND_DIR/.env.production"

log "Verifying installed tools..."
printf '\nNode.js:  %s\n' "$(node --version)"
printf 'npm:      %s\n' "$(npm --version)"
printf 'Git:      %s\n' "$(git --version)"
printf 'mkcert:   %s\n' "$(mkcert --version)"
printf 'Postgres: %s\n' "$(psql --version)"
pg_isready -h 127.0.0.1 -p "$DB_PORT"

printf '\n==========================================\n'
printf '       NODE VAULT DATABASE READY\n'
printf '==========================================\n'
printf '\nInstallation directory: %s\n' "$INSTALL_DIR"
printf 'Backend:                %s\n' "$BACKEND_DIR"
printf 'Frontend:               %s\n' "$FRONTEND_DIR"
printf 'Database:               %s\n' "$DB_NAME"
printf 'Database user:          %s\n' "$DB_USER"
printf 'Database host:          127.0.0.1\n'
printf 'Database port:          %s\n' "$DB_PORT"
printf 'Detected LAN IPv4:      %s\n' "$LAN_IP"
printf '\nGenerated configuration:\n'
printf '  - backend/.env\n'
printf '  - frontend/.env.production\n'
printf '\nThe database and environment files are ready.\n'

log "Installing backend dependencies..."
run_project_command backend "$BACKEND_DIR" npm ci

log "Installing frontend dependencies..."
run_project_command frontend "$FRONTEND_DIR" npm ci

log "Building frontend for production..."
run_project_command frontend "$FRONTEND_DIR" npm run build

[[ -f "$FRONTEND_DIR/dist/index.html" ]] ||
    fail "Frontend production build failed."

log "Configuring Node Vault systemd service..."

command -v systemctl >/dev/null 2>&1 ||
    fail "systemctl is required for automatic application startup."

[[ -d /run/systemd/system ]] ||
    fail "systemd is not running on this machine."

SERVICE_NAME="node-vault.service"
SERVICE_FILE="/etc/systemd/system/$SERVICE_NAME"
SERVICE_NODE_BIN="/usr/local/bin/node-vault-node"
if sudo test -e "$SERVICE_FILE" || sudo test -L "$SERVICE_FILE"; then
    fail "$SERVICE_FILE already exists. Inspect or remove the previous service before installing again."
fi
if sudo test -e "$SERVICE_NODE_BIN" || sudo test -L "$SERVICE_NODE_BIN"; then
    fail "$SERVICE_NODE_BIN already exists. Inspect it before installing so the installer does not replace an unrelated executable."
fi

SERVICE_USER="$(id -un)"
SERVICE_GROUP="$(id -gn)"
NODE_BIN_DIR="$(dirname "$NODE_BIN")"
SYSTEM_CONFIG_DIR="/etc/node-vault"
SERVICE_ENV_FILE="$SYSTEM_CONFIG_DIR/backend.env"

if sudo test -L "$SYSTEM_CONFIG_DIR"; then
    fail "$SYSTEM_CONFIG_DIR is a symlink. Refusing to write service configuration through it."
fi
if sudo test -e "$SYSTEM_CONFIG_DIR"; then
    sudo test -d "$SYSTEM_CONFIG_DIR" || fail "$SYSTEM_CONFIG_DIR exists but is not a directory."
    SYSTEM_CONFIG_OWNER="$(sudo stat -c '%u' -- "$SYSTEM_CONFIG_DIR")" ||
        fail "Could not inspect ownership of $SYSTEM_CONFIG_DIR."
    [[ "$SYSTEM_CONFIG_OWNER" == 0 ]] || fail "$SYSTEM_CONFIG_DIR is not root-owned. Refusing to use it for service secrets."
    SYSTEM_CONFIG_ENTRY="$(sudo find "$SYSTEM_CONFIG_DIR" -mindepth 1 -maxdepth 1 -print -quit)" ||
        fail "Could not inspect existing files in $SYSTEM_CONFIG_DIR."
    [[ -z "$SYSTEM_CONFIG_ENTRY" ]] ||
        fail "$SYSTEM_CONFIG_DIR already contains files. Refusing to reuse a pre-existing service configuration directory."
else
    sudo install -d -o root -g root -m 0700 -- "$SYSTEM_CONFIG_DIR" ||
        fail "Could not create the protected systemd configuration directory."
fi
if sudo test -e "$SERVICE_ENV_FILE" || sudo test -L "$SERVICE_ENV_FILE"; then
    fail "$SERVICE_ENV_FILE already exists. Inspect or remove the previous Node Vault service configuration before installing again."
fi

sudo tee "$SERVICE_FILE" >/dev/null <<EOF
[Unit]
Description=Node Vault Password Manager
After=network-online.target postgresql.service
Wants=network-online.target
Requires=postgresql.service

[Service]
Type=simple

User=$SERVICE_USER
Group=$SERVICE_GROUP

WorkingDirectory=$BACKEND_DIR

Environment="NODE_ENV=production"
Environment="HOME=$HOME"
Environment="NODE_VAULT_NVM_BIN=$NODE_BIN_DIR"
Environment="PATH=$NODE_BIN_DIR:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"

EnvironmentFile=$SERVICE_ENV_FILE

ExecStart=$SERVICE_NODE_BIN server.js

Restart=on-failure
RestartSec=5

KillSignal=SIGTERM
TimeoutStopSec=30

UMask=0077
NoNewPrivileges=true
PrivateTmp=true
ProtectSystem=full

[Install]
WantedBy=multi-user.target
EOF

sudo chmod 0644 "$SERVICE_FILE"
sudo install -o root -g root -m 0755 -- "$NODE_BIN" "$SERVICE_NODE_BIN" ||
    fail "Could not install the Node.js runtime executable in the system binary directory."
sudo install -o root -g root -m 0600 -- "$BACKEND_DIR/.env" "$SERVICE_ENV_FILE" ||
    fail "Could not install the protected systemd environment file."
if command -v restorecon >/dev/null 2>&1; then
    sudo restorecon -F -- "$SYSTEM_CONFIG_DIR" "$SERVICE_ENV_FILE" "$SERVICE_NODE_BIN" ||
        fail "Could not apply default SELinux contexts to the service configuration and Node.js runtime."
fi

log "Reloading systemd configuration..."
sudo systemctl daemon-reload

log "Enabling Node Vault at system startup..."

if ! sudo systemctl enable --now "$SERVICE_NAME"; then
    sudo systemctl --no-pager --full status "$SERVICE_NAME" || true
    sudo journalctl -u "$SERVICE_NAME" --since "$RUN_STARTED_AT" -n 100 --no-pager || true
    log_selinux_denials
    fail "Could not start Node Vault systemd service."
fi

log "Verifying Node Vault service..."

sudo systemctl is-enabled "$SERVICE_NAME" ||
    fail "Node Vault service is not enabled."

if ! sudo systemctl is-active --quiet "$SERVICE_NAME"; then
    sudo systemctl --no-pager --full status "$SERVICE_NAME" || true
    sudo journalctl -u "$SERVICE_NAME" --since "$RUN_STARTED_AT" -n 100 --no-pager || true
    log_selinux_denials
    fail "Node Vault service did not remain active after startup."
fi
sudo systemctl is-active "$SERVICE_NAME"

log "Checking Node Vault HTTPS endpoint..."

HEALTH_URL="https://localhost:8000/test"
HEALTH_OK=false

for attempt in {1..20}; do
    if curl \
        --cacert "$ROOT_CA_COPY" \
        --connect-timeout 2 \
        --max-time 5 \
        --fail \
        --silent \
        --output /dev/null \
        "$HEALTH_URL" 2>/dev/null; then

        HEALTH_OK=true
        break
    fi

    sleep 1
done

if [[ "$HEALTH_OK" != true ]]; then
    log "Final HTTPS probe output:"
    curl --cacert "$ROOT_CA_COPY" --connect-timeout 2 --max-time 5 --fail --silent --show-error --output /dev/null "$HEALTH_URL" || true
    sudo systemctl --no-pager --full status "$SERVICE_NAME" || true
    sudo journalctl -u "$SERVICE_NAME" --since "$RUN_STARTED_AT" -n 100 --no-pager || true
    log_selinux_denials
    fail "Node Vault started but failed its HTTPS health check."
fi

log "Node Vault HTTPS endpoint is responding successfully."

printf '\n==========================================\n'
printf '       NODE VAULT INSTALLED & RUNNING\n'
printf '==========================================\n'

printf '\nInstallation directory: %s\n' "$INSTALL_DIR"
printf 'Backend:                %s\n' "$BACKEND_DIR"
printf 'Frontend:               %s\n' "$FRONTEND_DIR"
printf 'Database:               %s\n' "$DB_NAME"
printf 'Database user:          %s\n' "$DB_USER"
printf 'Node.js:                %s\n' "$INSTALLED_NODE_VERSION"
printf 'Local URL:              https://localhost:8000\n'
printf 'LAN URL:                https://%s:8000\n' "$LAN_IP"
printf 'Service:                %s\n' "$SERVICE_NAME"
printf 'Service status:         %s\n' "$(systemctl is-active "$SERVICE_NAME")"
printf 'Startup enabled:        %s\n' "$(systemctl is-enabled "$SERVICE_NAME")"

printf '\nUseful commands:\n'
printf '  Check status:  sudo systemctl status node-vault\n'
printf '  Stop:          sudo systemctl stop node-vault\n'
printf '  Start:         sudo systemctl start node-vault\n'
printf '  Restart:       sudo systemctl restart node-vault\n'
printf '  View logs:     sudo journalctl -u node-vault -f\n'

printf '\nNode Vault is configured to start automatically at boot.\n'

printf '\n'
printf '============================================================\n'
printf '                HTTPS TRUST CONFIGURATION\n'
printf '============================================================\n'

printf '\nNode Vault uses a locally generated Certificate Authority.\n'
printf 'Other devices accessing Node Vault must trust this CA.\n'

printf '\nROOT CA CERTIFICATE:\n'
printf '  %s\n' "$ROOT_CA_COPY"

printf '\nCopy rootCA.pem to every device that will access Node Vault.\n'
printf 'Install it as a trusted CA certificate on those devices.\n'

printf '\n'
printf '!!!!!!!!!!!!!!!!!!!! SECURITY WARNING !!!!!!!!!!!!!!!!!!!!\n'
printf '\n'
printf 'NEVER COPY OR SHARE rootCA-key.pem.\n'
printf 'NEVER COPY OR SHARE localhost+2-key.pem.\n'
printf '\n'
printf 'These are PRIVATE KEYS.\n'
printf 'The CA private key can be used to issue trusted certificates.\n'
printf 'The application private key can be used to impersonate Node Vault.\n'
printf '\n'
printf 'Keep these files secure and do not distribute them.\n'
printf '\n'
printf '!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!\n'

printf '\n'
printf '============================================================\n'
printf '                  HOW TO ACCESS NODE VAULT\n'
printf '============================================================\n'
printf '\nOn this computer, visit: https://localhost:8000\n'
printf 'From another device on the same local network, visit: https://%s:8000\n' "$LAN_IP"
printf '\nTo get trusted HTTPS on another device, copy this certificate to it:\n'
printf '  %s\n' "$ROOT_CA_COPY"
printf 'Import rootCA.pem into that device as a trusted root CA. This is optional for trying the URL, but recommended to avoid browser or app certificate warnings.\n'
printf 'Access from another device also depends on your local network and firewall allowing connections to port 8000.\n'
printf '\nComplete installer log: %s\n' "$RUN_LOG_FILE"
printf 'Backend/frontend command logs: %s\n' "$RUN_LOG_COMPONENT_DIR"
