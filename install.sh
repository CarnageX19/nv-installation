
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

echo ""
echo "Open a new terminal or run:"
echo "  source ~/.bashrc"

echo ""
echo "=========================================="