#!/usr/bin/env bash

set -Eeuo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
UNINSTALL_SCRIPT="$SCRIPT_DIR/uninstall.sh"

PURGE_DATA=false
ASSUME_YES=false
INSTALL_DIR_INPUT="${INSTALL_DIR:-${HOME:-}/node-vault}"
REQUESTED_DB_NAME="${DB_NAME:-}"
REQUESTED_DB_USER="${DB_USER:-}"
DB_PORT="${DB_PORT:-5432}"
CONFIRM_DATABASE=""
CONFIRM_ROLE=""

log() {
    printf '\n[INFO] %s\n' "$1"
}

warn() {
    printf '\n[WARN] %s\n' "$1" >&2
}

fail() {
    printf '\n[ERROR] %s\n' "$1" >&2
    exit 1
}

usage() {
    cat <<'USAGE'
Usage:
  bash fix-broken-installation.sh [options]

Options:
  --install-dir PATH          Installation directory (default: ~/node-vault).
  --database NAME             Database name. Uses backend/.env or DB_NAME when
                              available; otherwise pass the installer's value.
  --role NAME                 Database role. Uses backend/.env or DB_USER when
                              available; required explicitly for a data purge.
  --purge-data                After a verified backup, also remove the database
                              and try to remove the role without CASCADE.
  --yes                       Skip the normal cleanup prompt.
  --confirm-database NAME     Exact database confirmation for non-interactive purge.
  --confirm-role NAME         Exact role confirmation for non-interactive purge.
  --help                      Show this help.

Normal cleanup removes the verified Node Vault service and application directory,
and preserves the PostgreSQL database and role. Shared system packages, PostgreSQL,
nvm, mkcert, and the local CA are always preserved.
USAGE
}

while (($# > 0)); do
    case "$1" in
        --install-dir)
            (($# >= 2)) || fail "--install-dir requires a path."
            INSTALL_DIR_INPUT="$2"
            shift 2
            ;;
        --database)
            (($# >= 2)) || fail "--database requires a name."
            REQUESTED_DB_NAME="$2"
            shift 2
            ;;
        --role)
            (($# >= 2)) || fail "--role requires a name."
            REQUESTED_DB_USER="$2"
            shift 2
            ;;
        --purge-data)
            PURGE_DATA=true
            shift
            ;;
        --yes)
            ASSUME_YES=true
            shift
            ;;
        --confirm-database)
            (($# >= 2)) || fail "--confirm-database requires a name."
            CONFIRM_DATABASE="$2"
            shift 2
            ;;
        --confirm-role)
            (($# >= 2)) || fail "--confirm-role requires a name."
            CONFIRM_ROLE="$2"
            shift 2
            ;;
        --help|-h)
            usage
            exit 0
            ;;
        *)
            fail "Unknown option: $1"
            ;;
    esac
done

[[ "$PURGE_DATA" == true || ( -z "$CONFIRM_DATABASE" && -z "$CONFIRM_ROLE" ) ]] ||
    fail "--confirm-database and --confirm-role are only valid together with --purge-data."

[[ "$(uname -s)" == Linux ]] || fail "This recovery script supports Linux only."
[[ "$EUID" -ne 0 ]] || fail "Do not run this script as root; run it as the installation user."
[[ -n "${HOME:-}" && -d "$HOME" ]] || fail "The current user's home directory could not be identified."
command -v sudo >/dev/null 2>&1 || fail "sudo is required for systemd and PostgreSQL administration."
command -v realpath >/dev/null 2>&1 || fail "realpath is required for safe installation path validation."
[[ -f "$UNINSTALL_SCRIPT" ]] || fail "The matching uninstall.sh was not found beside this script."

[[ "$INSTALL_DIR_INPUT" == /* ]] || fail "INSTALL_DIR must be an absolute path."
INSTALL_LINK_CHECK="$INSTALL_DIR_INPUT"
while [[ "$INSTALL_LINK_CHECK" != / && "$INSTALL_LINK_CHECK" == */ ]]; do
    INSTALL_LINK_CHECK="${INSTALL_LINK_CHECK%/}"
done
[[ ! -L "$INSTALL_LINK_CHECK" ]] || fail "INSTALL_DIR is a symlink. Refusing to follow or remove it."
INSTALL_DIR_CANON="$(realpath -m -- "$INSTALL_DIR_INPUT")" || fail "Could not canonicalize INSTALL_DIR."
INSTALL_DIR_LEXICAL="$(realpath -m -s -- "$INSTALL_DIR_INPUT")" || fail "Could not normalize INSTALL_DIR."
[[ "$INSTALL_DIR_CANON" == "$INSTALL_DIR_LEXICAL" ]] ||
    fail "INSTALL_DIR traverses a symlink. Pass its canonical absolute path."
HOME_CANON="$(realpath -e -- "$HOME")" || fail "Could not canonicalize the current user's home directory."
[[ "$INSTALL_DIR_CANON" != / && "$INSTALL_DIR_CANON" != "$HOME_CANON" ]] ||
    fail "Refusing to treat the filesystem root or home directory as the Node Vault installation."
[[ "$HOME_CANON" != "$INSTALL_DIR_CANON/"* ]] ||
    fail "Refusing to remove an installation directory that contains the current user's home."
case "$INSTALL_DIR_CANON" in
    /tmp|/var/tmp|/var|/usr|/etc|/opt|/home|/root|/mnt|/media|/dev|/proc|/sys)
        fail "Refusing to treat a shared system directory as the Node Vault installation."
        ;;
esac

BACKEND_DIR="$INSTALL_DIR_CANON/backend"
FRONTEND_DIR="$INSTALL_DIR_CANON/frontend"
BACKEND_ENV="$BACKEND_DIR/.env"
FRONTEND_ENV="$FRONTEND_DIR/.env.production"

read_dotenv_value() {
    local file="$1"
    local key="$2"
    local value=""

    [[ -f "$file" && ! -L "$file" ]] || return 0
    value="$(awk -F= -v wanted="$key" '$1 == wanted { sub(/^[^=]*=/, ""); print; exit }' "$file")"
    value="${value%$'\r'}"
    if [[ ${#value} -ge 2 && "${value:0:1}" == "'" && "${value: -1}" == "'" ]]; then
        value="${value:1:${#value}-2}"
    elif [[ ${#value} -ge 2 && "${value:0:1}" == '"' && "${value: -1}" == '"' ]]; then
        value="${value:1:${#value}-2}"
    fi
    printf '%s' "$value"
}

ENV_DB_NAME="$(read_dotenv_value "$BACKEND_ENV" POSTGRES_DB_NAME)"
ENV_DB_USER="$(read_dotenv_value "$BACKEND_ENV" POSTGRES_DB_USER)"
ENV_DB_PORT="$(read_dotenv_value "$BACKEND_ENV" POSTGRES_DB_PORT)"

if [[ -n "$ENV_DB_NAME" && -n "$REQUESTED_DB_NAME" && "$ENV_DB_NAME" != "$REQUESTED_DB_NAME" ]]; then
    fail "The requested database name does not match backend/.env. Nothing was changed."
fi
if [[ -n "$ENV_DB_USER" && -n "$REQUESTED_DB_USER" && "$ENV_DB_USER" != "$REQUESTED_DB_USER" ]]; then
    fail "The requested database role does not match backend/.env. Nothing was changed."
fi

DB_NAME="${ENV_DB_NAME:-$REQUESTED_DB_NAME}"
DB_USER="${ENV_DB_USER:-$REQUESTED_DB_USER}"
DB_PORT="${ENV_DB_PORT:-$DB_PORT}"
if [[ -n "$DB_NAME" ]]; then
    [[ "$DB_NAME" =~ ^[A-Za-z_][A-Za-z0-9_]{0,62}$ ]] || fail "Database name is not a safe PostgreSQL identifier."
fi
if [[ -n "$DB_USER" ]]; then
    [[ "$DB_USER" =~ ^[A-Za-z_][A-Za-z0-9_]{0,62}$ && "$DB_USER" != postgres ]] ||
        fail "Database role is not a safe, dedicated PostgreSQL role name."
    [[ "$DB_USER" != pg_* ]] || fail "Refusing to treat a PostgreSQL system role as the Node Vault role."
fi
[[ "$DB_PORT" =~ ^[1-9][0-9]{0,4}$ ]] && ((10#$DB_PORT <= 65535)) || fail "PostgreSQL port is invalid."

repo_origin_matches() {
    local repository_dir="$1"
    local expected_ssh_url="$2"
    local expected_https_url="$3"
    local remote_url=""

    [[ -d "$repository_dir" && ( -d "$repository_dir/.git" || -f "$repository_dir/.git" ) ]] || return 1
    command -v git >/dev/null 2>&1 || return 1
    remote_url="$(git -C "$repository_dir" remote get-url origin 2>/dev/null)" || return 1
    [[ "$remote_url" == "$expected_ssh_url" || "$remote_url" == "$expected_https_url" ]]
}

BACKEND_MATCH=false
FRONTEND_MATCH=false
repo_origin_matches "$BACKEND_DIR" \
    'git@github.com:CarnageX19/password-manager-backend.git' \
    'https://github.com/CarnageX19/password-manager-backend.git' && BACKEND_MATCH=true
repo_origin_matches "$FRONTEND_DIR" \
    'git@github.com:CarnageX19/password-manager-plus.git' \
    'https://github.com/CarnageX19/password-manager-plus.git' && FRONTEND_MATCH=true

APP_MARKER=false
if [[ -f "$BACKEND_DIR/package.json" && -f "$FRONTEND_DIR/package.json" && -f "$BACKEND_ENV" && -f "$FRONTEND_ENV" ]] &&
    grep -q '^POSTGRES_DB_NAME=' "$BACKEND_ENV" &&
    grep -q '^POSTGRES_DB_USER=' "$BACKEND_ENV" &&
    grep -q '^JWT_KEY=' "$BACKEND_ENV" &&
    grep -q '^VITE_BACKEND_URL=' "$FRONTEND_ENV"; then
    APP_MARKER=true
fi

SERVICE_FILE="/etc/systemd/system/node-vault.service"
SYSTEM_ENV_FILE="/etc/node-vault/backend.env"
SERVICE_MATCH=false
if [[ -f "$SERVICE_FILE" && ! -L "$SERVICE_FILE" ]] &&
    grep -Fqx 'Description=Node Vault Password Manager' "$SERVICE_FILE"; then
    SERVICE_WORKING_DIR="$(awk -F= '$1 == "WorkingDirectory" { print substr($0, index($0, "=") + 1); exit }' "$SERVICE_FILE")"
    SERVICE_ENV_CONFIG_PATH="$(awk -F= '$1 == "EnvironmentFile" { print substr($0, index($0, "=") + 1); exit }' "$SERVICE_FILE")"
    [[ "$SERVICE_WORKING_DIR" == "$BACKEND_DIR" && ( "$SERVICE_ENV_CONFIG_PATH" == "$BACKEND_ENV" || "$SERVICE_ENV_CONFIG_PATH" == "$SYSTEM_ENV_FILE" ) ]] && SERVICE_MATCH=true
fi

if [[ "$BACKEND_MATCH" != true || "$FRONTEND_MATCH" != true ]] && [[ "$APP_MARKER" != true && "$SERVICE_MATCH" != true ]]; then
    printf '[INFO] No verified Node Vault installation was found at %s.\n' "$INSTALL_DIR_CANON"
    if [[ "$BACKEND_MATCH" == true || "$FRONTEND_MATCH" == true ]]; then
        printf '[WARN] A single matching repository was found, but the installer does not record whether it existed before the failed run.\n' >&2
        printf '[WARN] Nothing was removed. Inspect that checkout manually; shared system dependencies and PostgreSQL were left untouched.\n' >&2
    else
        printf '[INFO] Nothing was removed. Shared system dependencies and PostgreSQL were left untouched.\n'
    fi
    exit 0
fi

[[ -n "$DB_NAME" ]] ||
    fail "backend/.env is not available. Pass --database with the exact DB_NAME used for this install so the uninstaller can back up the right database."

if [[ "$PURGE_DATA" == true ]]; then
    [[ -n "$DB_USER" ]] || fail "backend/.env is not available. Pass --role with the exact DB_USER used for this install before purging data."
    [[ -z "$CONFIRM_DATABASE" || "$CONFIRM_DATABASE" == "$DB_NAME" ]] ||
        fail "--confirm-database does not exactly match the selected database."
    [[ -z "$CONFIRM_ROLE" || "$CONFIRM_ROLE" == "$DB_USER" ]] ||
        fail "--confirm-role does not exactly match the selected role."
    if [[ ! -t 0 ]]; then
        [[ "$ASSUME_YES" == true && "$CONFIRM_DATABASE" == "$DB_NAME" && "$CONFIRM_ROLE" == "$DB_USER" ]] ||
            fail "Non-interactive purge requires --yes and exact --confirm-database and --confirm-role values."
    fi
fi

if [[ -t 0 ]]; then
    if [[ "$PURGE_DATA" == true ]]; then
        printf '\nPURGE WARNING: after the uninstall backup succeeds, this will permanently delete database "%s" and try to remove role "%s".\n' "$DB_NAME" "$DB_USER"
        printf 'Type the exact database name: '
        IFS= read -r typed_database || fail "Could not read database confirmation."
        [[ "$typed_database" == "$DB_NAME" ]] || fail "Database name did not match; nothing was changed."
        printf 'Type the exact role name: '
        IFS= read -r typed_role || fail "Could not read role confirmation."
        [[ "$typed_role" == "$DB_USER" ]] || fail "Role name did not match; nothing was changed."
    elif [[ "$ASSUME_YES" != true ]]; then
        printf '\nThis removes the verified Node Vault application and service. PostgreSQL data and role will be preserved.\n'
        printf 'Type cleanup to continue: '
        IFS= read -r typed_confirmation || fail "Could not read cleanup confirmation."
        [[ "$typed_confirmation" == cleanup ]] || fail "Confirmation did not match; nothing was changed."
    fi
fi

if [[ "$PURGE_DATA" == true ]]; then
    command -v psql >/dev/null 2>&1 || fail "psql is required to verify the purge target."
    sudo -v || fail "Administrator authentication failed; nothing was changed."
    DATABASE_OWNER="$(sudo -u postgres psql -X -qAt -v ON_ERROR_STOP=1 -p "$DB_PORT" --dbname=postgres \
        -v db_name="$DB_NAME" <<'SQL'
SELECT r.rolname
FROM pg_database AS d
JOIN pg_roles AS r ON r.oid = d.datdba
WHERE d.datname = :'db_name';
SQL
)" || fail "Could not verify the database owner; nothing was changed."
    if [[ -n "$DATABASE_OWNER" && "$DATABASE_OWNER" != "$DB_USER" ]]; then
        fail "Database '$DB_NAME' is owned by '$DATABASE_OWNER', not '$DB_USER'. Refusing to purge a database not created as this Node Vault role."
    fi
fi

log "Running the safe Node Vault uninstaller. It creates and verifies a backup before removing application files."
INSTALL_DIR="$INSTALL_DIR_CANON" DB_NAME="$DB_NAME" DB_USER="$DB_USER" DB_PORT="$DB_PORT" \
    bash "$UNINSTALL_SCRIPT" --yes

if [[ "$PURGE_DATA" == true ]]; then
    log "Removing the explicitly confirmed Node Vault database, if it still exists..."
    if ! sudo -u postgres psql -X -v ON_ERROR_STOP=1 -p "$DB_PORT" --dbname=postgres \
        -v db_name="$DB_NAME" <<'SQL'
SELECT format('DROP DATABASE %I', :'db_name')
WHERE EXISTS (SELECT 1 FROM pg_database WHERE datname = :'db_name')
\gexec
SQL
    then
        fail "The application was removed and backed up, but the database could not be dropped. Check active connections and PostgreSQL output; the database remains."
    fi

    log "Attempting to remove the explicitly confirmed role without CASCADE..."
    if sudo -u postgres psql -X -v ON_ERROR_STOP=1 -p "$DB_PORT" --dbname=postgres \
        -v db_user="$DB_USER" <<'SQL'
SELECT format('DROP ROLE %I', :'db_user')
WHERE EXISTS (SELECT 1 FROM pg_roles WHERE rolname = :'db_user')
\gexec
SQL
    then
        log "The configured role was removed, or was already absent."
    else
        warn "The database is gone, but the role remains because PostgreSQL reports dependencies. No CASCADE or DROP OWNED was used."
    fi
fi

printf '\n==========================================\n'
printf '      NODE VAULT RECOVERY SUMMARY\n'
printf '==========================================\n'
printf 'Application/service: removed by uninstall.sh after its backup checks\n'
if [[ "$PURGE_DATA" == true ]]; then
    printf 'Database:            purge requested for %s\n' "$DB_NAME"
    printf 'Role:                purge attempted without CASCADE for %s\n' "$DB_USER"
else
    printf 'Database:            preserved (%s)\n' "$DB_NAME"
    printf 'Role:                preserved (%s)\n' "$DB_USER"
fi
printf 'PostgreSQL cluster, packages, nvm, mkcert, and the local CA: preserved\n'
printf 'PostgreSQL pg_hba.conf and any Node Vault backup copies: preserved\n'
printf '\nReview the uninstaller backup location printed above before reinstalling.\n'
