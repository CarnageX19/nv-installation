
#!/usr/bin/env bash

set -Eeuo pipefail

# --------------------------------------------------
# Node Vault - Linux Bootstrap Installer
# Supported: Ubuntu, Debian based Distro
# --------------------------------------------------

trap 'status=$?; echo "[ERROR] Failed at line $LINENO (exit $status)." >&2; exit "$status"' ERR

log() {
    echo -e "\n\033[1;34m[INFO]\033[0m $1"
}

fail() {
    echo -e "\n\033[1;31m[ERROR]\033[0m $1" >&2
    exit 1
}

# 1. Check execution permissions
if [[ "$EUID" -eq 0 ]]; then
    fail "Do not run this script as root. Run it as a normal user."
fi

command -v sudo >/dev/null 2>&1 ||
    fail "sudo is required."

command -v apt-get >/dev/null 2>&1 ||
    fail "This installer currently supports APT-based distributions."

# 2. Identify Linux distribution
if [[ ! -r /etc/os-release ]]; then
    fail "Cannot identify Linux distribution."
fi

source /etc/os-release

DISTRO_FAMILY="${ID:-} ${ID_LIKE:-}"

case "$DISTRO_FAMILY" in
    *debian*|*ubuntu*)
        ;;
    *)
        fail "Unsupported distribution: ${PRETTY_NAME:-unknown}"
        ;;
esac

# 3. Identify CPU architecture
case "$(uname -m)" in
    x86_64|amd64)
        MKCERT_ARCH="amd64"
        ;;
    aarch64|arm64)
        MKCERT_ARCH="arm64"
        ;;
    *)
        fail "Unsupported CPU architecture: $(uname -m)"
        ;;
esac

log "Detected: ${PRETTY_NAME:-Linux}"

# 4. Request sudo authentication
log "Requesting administrator permission..."
sudo -v

# 5. Install system dependencies
log "Updating APT package lists..."

sudo apt-get update

log "Installing system dependencies..."

sudo env DEBIAN_FRONTEND=noninteractive apt-get install -y \
    ca-certificates \
    curl \
    git \
    build-essential \
    postgresql \
    postgresql-client \
    libnss3-tools

# 6. Start PostgreSQL
log "Starting PostgreSQL..."

if command -v systemctl >/dev/null 2>&1; then
    sudo systemctl enable --now postgresql
else
    sudo service postgresql start
fi

# 7. Verify PostgreSQL
log "Verifying PostgreSQL..."

pg_isready

sudo -u postgres psql -X -v ON_ERROR_STOP=1 \
    -c 'SELECT version();' >/dev/null

# 8. Install mkcert
log "Installing mkcert..."

TMP_DIR="$(mktemp -d)"

cleanup() {
    rm -rf "$TMP_DIR"
}

trap cleanup EXIT

curl -fsSL --retry 3 \
    "https://dl.filippo.io/mkcert/latest?for=linux/${MKCERT_ARCH}" \
    -o "$TMP_DIR/mkcert"

chmod 0755 "$TMP_DIR/mkcert"

sudo install -m 0755 "$TMP_DIR/mkcert" /usr/local/bin/mkcert

# 9. Install nvm
log "Installing nvm..."

export NVM_DIR="${NVM_DIR:-$HOME/.nvm}"

if [[ ! -s "$NVM_DIR/nvm.sh" ]]; then

    curl -fsSL --retry 3 \
        https://raw.githubusercontent.com/nvm-sh/nvm/v0.40.7/install.sh \
        -o "$TMP_DIR/nvm-install.sh"

    PROFILE="$HOME/.bashrc" bash "$TMP_DIR/nvm-install.sh"

fi

[[ -s "$NVM_DIR/nvm.sh" ]] ||
    fail "nvm installation failed."

# Load nvm into the current script
source "$NVM_DIR/nvm.sh"

# 10. Install Node.js and npm
log "Installing current Node.js LTS..."

nvm install --lts

nvm alias default "$(nvm current)"

# 11. Verify installations
log "Verifying installed tools..."

echo ""
echo "Node.js:  $(node --version)"
echo "npm:      $(npm --version)"
echo "Git:      $(git --version)"
echo "mkcert:   $(mkcert --version)"
echo "Postgres: $(psql --version)"

pg_isready

# 12. Installation summary
echo ""
echo "=========================================="
echo "    NODE VAULT BOOTSTRAP COMPLETED"
echo "=========================================="

echo ""
echo "Installed:"
echo "  - Git"
echo "  - curl and build tools"
echo "  - PostgreSQL server and client"
echo "  - mkcert"
echo "  - nvm"
echo "  - Node.js LTS"
echo "  - npm"

echo ""
echo "Not configured yet:"
echo "  - Git repositories"
echo "  - Node Vault database/user"
echo "  - SQL migrations"
echo "  - Application environment variables"
echo "  - HTTPS certificates"
echo "  - Application launch"

# --------------------------------------------------
# MILESTONE 2 - NODE VAULT APPLICATION SETUP
# --------------------------------------------------

log "Preparing Node Vault installation..."

INSTALL_DIR="$HOME/node-vault"
BACKEND_DIR="$INSTALL_DIR/backend"
FRONTEND_DIR="$INSTALL_DIR/frontend"

DB_NAME="nodevault"
DB_USER="nodevault_user"
DB_PORT="5432"

# 1. Ask for repository URLs

echo ""
echo "Enter your Git repository URLs."
echo "For private GitHub repositories, Git will prompt for your username and PAT."
echo ""

BACKEND_REPO="git@github.com:CarnageX19/password-manager-backend.git"
FRONTEND_REPO="git@github.com:CarnageX19/password-manager-plus.git"

[[ -n "$BACKEND_REPO" ]] || fail "Backend repository URL cannot be empty."
[[ -n "$FRONTEND_REPO" ]] || fail "Frontend repository URL cannot be empty."

# 2. Create installation directory

mkdir -p "$INSTALL_DIR"

clone_repository() {
    local repo_url="$1"
    local destination="$2"
    local repo_name="$3"

    if [[ -d "$destination/.git" ]]; then
        log "$repo_name already cloned. Reusing existing repository."
        return
    fi

    if [[ -e "$destination" ]]; then
        fail "$destination exists but is not a Git repository."
    fi

    log "Cloning $repo_name..."

    git clone "$repo_url" "$destination"
}

clone_repository "$BACKEND_REPO" "$BACKEND_DIR" "Backend"
clone_repository "$FRONTEND_REPO" "$FRONTEND_DIR" "Frontend"

# 3. Validate required project files

[[ -f "$BACKEND_DIR/package.json" ]] ||
    fail "Backend package.json not found."

[[ -f "$FRONTEND_DIR/package.json" ]] ||
    fail "Frontend package.json not found."

MIGRATION_FILE="$BACKEND_DIR/database/migrations/001_initial_schema.sql"

[[ -f "$MIGRATION_FILE" ]] ||
    fail "SQL migration not found: $MIGRATION_FILE"

# 4. Protect existing configuration

if [[ -e "$BACKEND_DIR/.env" || -e "$FRONTEND_DIR/.env.production" ]]; then
    fail "Existing environment files detected. Refusing to overwrite them."
fi

# 5. Generate database password

log "Generating PostgreSQL credentials..."

DB_PASSWORD="$(od -An -N32 -tx1 /dev/urandom | tr -d ' \n')"

[[ ${#DB_PASSWORD} -eq 64 ]] ||
    fail "Failed to generate database password."

# 6. Create PostgreSQL role

log "Configuring PostgreSQL user..."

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

# 7. Apply SQL migration

log "Initializing Node Vault database..."

PGPASSWORD="$DB_PASSWORD" psql \
    -X \
    -h 127.0.0.1 \
    -p "$DB_PORT" \
    -U "$DB_USER" \
    -d "$DB_NAME" \
    -v ON_ERROR_STOP=1 \
    --single-transaction \
    -f "$MIGRATION_FILE"

# 8. Discover LAN IP

log "Detecting LAN IPv4 address..."

LAN_IP="$(
    ip -4 route get 1.1.1.1 2>/dev/null |
    awk '{for (i=1; i<=NF; i++) if ($i=="src") {print $(i+1); exit}}'
)"

if [[ -z "$LAN_IP" ]]; then
    LAN_IP="$(hostname -I | awk '{print $1}')"
fi

[[ -n "$LAN_IP" ]] ||
    fail "Could not determine LAN IPv4 address."

echo "Detected LAN IP: $LAN_IP"

# 9. Generate application secrets

JWT_KEY="$(od -An -N32 -tx1 /dev/urandom | tr -d ' \n')"
JWT_REFRESH_KEY="$(od -An -N32 -tx1 /dev/urandom | tr -d ' \n')"

# 10. Generate backend environment file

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

# 11. Generate frontend production environment

log "Generating frontend environment configuration..."

cat > "$FRONTEND_DIR/.env.production" <<'EOF'
VITE_BACKEND_URL=
VITE_VAULT_UNLOCK_TIMEOUT_MS=900000
EOF

chmod 600 "$BACKEND_DIR/.env"
chmod 600 "$FRONTEND_DIR/.env.production"

# 12. Summary

echo ""
echo "=========================================="
echo "       NODE VAULT DATABASE READY"
echo "=========================================="

echo ""
echo "Installation directory: $INSTALL_DIR"
echo "Backend:                $BACKEND_DIR"
echo "Frontend:               $FRONTEND_DIR"
echo "Database:               $DB_NAME"
echo "Database user:          $DB_USER"
echo "Database host:          127.0.0.1"
echo "Database port:          $DB_PORT"
echo ""
echo "Application URL:"
echo "https://$LAN_IP:8000"

echo ""
echo "Generated configuration:"
echo "  - backend/.env"
echo "  - frontend/.env.production"

echo ""
echo "=========================================="
