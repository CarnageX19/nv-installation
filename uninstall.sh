#!/usr/bin/env bash

set -Eeuo pipefail

SERVICE_NAME="node-vault.service"
SERVICE_FILE="/etc/systemd/system/$SERVICE_NAME"
WANTS_LINK="/etc/systemd/system/multi-user.target.wants/$SERVICE_NAME"
SYSTEM_ENV_DIR="/etc/node-vault"
SYSTEM_ENV_FILE="$SYSTEM_ENV_DIR/backend.env"
SERVICE_NODE_BIN="/usr/local/bin/node-vault-node"

PURGE_DATA=false
ASSUME_YES=false
CONFIRM_DATABASE_ARGUMENT=""
REQUESTED_DB_NAME="${DB_NAME:-}"
REQUESTED_DB_USER="${DB_USER:-}"

SERVICE_RESULT="not processed"
AUTOSTART_RESULT="not processed"
APP_RESULT="not removed"
DATABASE_RESULT="preserved (not modified)"
ROLE_RESULT="preserved (not modified)"
BACKUP_RESULT="not created"
BACKUP_DIR=""
SERVICE_WAS_ACTIVE=false
SERVICE_STOPPED_FOR_BACKUP=false
SERVICE_REMOVAL_STARTED=false
SERVICE_ENV_FILE_CONFIG=""
SYSTEM_ENV_FILE_MANAGED=false
SYSTEM_ENV_RESULT="not present"
SERVICE_NODE_RUNTIME_MANAGED=false
SERVICE_NODE_RUNTIME_RESULT="not present or not used by this unit"
UNINSTALL_FAILED=false
FAILURE_NOTES=()

log() {
    printf '\n[INFO] %s\n' "$1"
}

warn() {
    printf '\n[WARN] %s\n' "$1" >&2
}

print_shared_dependencies() {
    printf '\nShared dependencies deliberately kept:\n'
    printf '  PostgreSQL server/client, Node.js and nvm, mkcert and its CA, Git, curl, build tools, NSS tools, and system CA packages.\n'
    printf '\nIf you later choose to remove package-managed tools, review these commands and the package manager proposed removals first:\n'
    printf '  APT:    sudo apt remove git curl build-essential iproute2 libnss3-tools\n'
    printf '  DNF:    sudo dnf remove git curl gcc gcc-c++ make iproute nss-tools\n'
    printf '  pacman: sudo pacman -Rns git curl base-devel iproute2 nss\n'
    printf '\nPostgreSQL packages are intentionally omitted because the server may contain other databases. Only if you have verified that no other databases or applications use PostgreSQL, you can remove its packages separately:\n'
    printf '  APT:    sudo apt remove postgresql postgresql-client\n'
    printf '  DNF:    sudo dnf remove postgresql postgresql-server\n'
    printf '  pacman: sudo pacman -Rns postgresql\n'
    printf 'Only remove nvm or mkcert if no other projects use them:\n'
    printf '  nvm:    rm -rf -- %q\n' "${NVM_DIR:-${HOME:-unknown}/.nvm}"
    printf '  mkcert: sudo rm -f -- /usr/local/bin/mkcert\n'
    printf 'The local CA trust entry is also left alone; remove it manually with mkcert -uninstall only after checking its other uses.\n'
}

print_summary() {
    printf '\n==========================================\n'
    printf '          NODE VAULT UNINSTALL REPORT\n'
    printf '==========================================\n'
    printf 'Service stopped/removed: %s\n' "$SERVICE_RESULT"
    printf 'Automatic startup:       %s\n' "$AUTOSTART_RESULT"
    printf 'System service env file: %s\n' "$SYSTEM_ENV_RESULT"
    printf 'Dedicated service Node:  %s\n' "$SERVICE_NODE_RUNTIME_RESULT"
    printf 'Application files:       %s\n' "$APP_RESULT"
    printf 'PostgreSQL database:     %s\n' "$DATABASE_RESULT"
    printf 'PostgreSQL role:         %s\n' "$ROLE_RESULT"
    printf 'Backup:                  %s\n' "$BACKUP_RESULT"
    if [[ -n "$BACKUP_DIR" ]]; then
        printf 'Backup location:         %s\n' "$BACKUP_DIR"
    fi
    if [[ "$PURGE_DATA" != true && "$BACKUP_RESULT" == "complete and verified" ]]; then
        printf 'Reinstall note:          keep backend/.env from the backup; it holds the preserved database password and JWT secrets.\n'
    fi
    if ((${#FAILURE_NOTES[@]} > 0)); then
        printf '\nComponents needing attention:\n'
        for note in "${FAILURE_NOTES[@]}"; do
            printf '  - %s\n' "$note"
        done
    fi
    print_shared_dependencies
    printf '\n'
}

restore_service_after_backup_failure() {
    if [[ "$SERVICE_STOPPED_FOR_BACKUP" == true && "$SERVICE_REMOVAL_STARTED" == false ]]; then
        if [[ "$SERVICE_WAS_ACTIVE" == true ]]; then
            if sudo systemctl start "$SERVICE_NAME"; then
                SERVICE_RESULT="restarted; uninstall aborted before service removal"
            else
                SERVICE_RESULT="backup failed; service restart also failed"
                FAILURE_NOTES+=("The previously active Node Vault service could not be restarted after backup failure.")
                UNINSTALL_FAILED=true
            fi
        fi
        SERVICE_STOPPED_FOR_BACKUP=false
    fi
}

on_error() {
    local status=$?
    trap - ERR
    printf '\n[ERROR] Unexpected command failure at uninstall.sh line %s (exit %s).\n' "$LINENO" "$status" >&2
    FAILURE_NOTES+=("An unexpected command failed; review the state and backup shown below.")
    restore_service_after_backup_failure
    print_summary
    exit "$status"
}
trap on_error ERR

fail() {
    printf '\n[ERROR] %s\n' "$1" >&2
    restore_service_after_backup_failure
    print_summary
    exit 1
}

usage() {
    cat <<'USAGE'
Usage:
  bash uninstall.sh [--yes]
  bash uninstall.sh --purge-data
  bash uninstall.sh --purge-data --yes --confirm-database DATABASE_NAME

Options:
  --purge-data              Also delete the configured Node Vault database.
  --yes                     Confirm application removal without the normal prompt.
  --confirm-database NAME   Explicit database-name confirmation for non-interactive purge.
  --help                    Show this help.

Interactive purge always asks you to type the exact configured database name.
In non-interactive use, --yes is required; purge also requires
--confirm-database with that exact name.
USAGE
}

while (($# > 0)); do
    case "$1" in
        --purge-data)
            PURGE_DATA=true
            shift
            ;;
        --yes)
            ASSUME_YES=true
            shift
            ;;
        --confirm-database)
            (($# >= 2)) || fail "--confirm-database requires a database name."
            CONFIRM_DATABASE_ARGUMENT="$2"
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

[[ "$PURGE_DATA" == true || -z "$CONFIRM_DATABASE_ARGUMENT" ]] ||
    fail "--confirm-database is only valid together with --purge-data."

[[ "$(uname -s)" == Linux ]] || fail "This uninstaller supports Linux only."
[[ "$EUID" -ne 0 ]] || fail "Do not run this script as root; run it as the installation user."
command -v sudo >/dev/null 2>&1 || fail "sudo is required for PostgreSQL and systemd administration."
command -v realpath >/dev/null 2>&1 || fail "realpath is required for safe installation path validation."
[[ -n "${HOME:-}" && -d "$HOME" ]] || fail "The current user's home directory could not be identified."

INSTALL_DIR_INPUT="${INSTALL_DIR:-$HOME/node-vault}"
[[ "$INSTALL_DIR_INPUT" == /* ]] || fail "INSTALL_DIR must be an absolute path. Pass the same absolute INSTALL_DIR used during installation."

INSTALL_LINK_CHECK="$INSTALL_DIR_INPUT"
while [[ "$INSTALL_LINK_CHECK" != / && "$INSTALL_LINK_CHECK" == */ ]]; do
    INSTALL_LINK_CHECK="${INSTALL_LINK_CHECK%/}"
done
[[ ! -L "$INSTALL_LINK_CHECK" ]] || fail "INSTALL_DIR is a symlink. Refusing to follow or remove it."

HOME_CANON="$(realpath -e -- "$HOME")" || fail "Could not canonicalize the current user's home directory."
INSTALL_DIR_CANON="$(realpath -m -- "$INSTALL_DIR_INPUT")" || fail "Could not canonicalize INSTALL_DIR."
INSTALL_DIR_LEXICAL="$(realpath -m -s -- "$INSTALL_DIR_INPUT")" || fail "Could not normalize INSTALL_DIR."
[[ "$INSTALL_DIR_LEXICAL" == "$INSTALL_DIR_CANON" ]] ||
    fail "INSTALL_DIR traverses a symlink. Pass its canonical absolute path explicitly before uninstalling."

[[ "$INSTALL_DIR_CANON" != / ]] || fail "Refusing to remove the filesystem root."
[[ "$INSTALL_DIR_CANON" != "$HOME_CANON" ]] || fail "Refusing to remove the current user's home directory."
[[ "$HOME_CANON" != "$INSTALL_DIR_CANON/"* ]] || fail "Refusing to remove a directory that contains the current user's home."
case "$INSTALL_DIR_CANON" in
    /tmp|/var/tmp|/var|/usr|/etc|/opt|/home|/root|/mnt|/media|/dev|/proc|/sys)
        fail "Refusing to treat a shared system directory as the Node Vault installation."
        ;;
esac

NVM_DIR_INPUT="${NVM_DIR:-$HOME/.nvm}"
NVM_DIR_CANON="$(realpath -m -- "$NVM_DIR_INPUT")" || fail "Could not canonicalize NVM_DIR."
if [[ "$NVM_DIR_CANON" == "$INSTALL_DIR_CANON" || "$NVM_DIR_CANON" == "$INSTALL_DIR_CANON/"* ]]; then
    fail "NVM_DIR is inside INSTALL_DIR. Refusing to remove shared Node.js versions with the application directory."
fi

BACKEND_DIR="$INSTALL_DIR_CANON/backend"
FRONTEND_DIR="$INSTALL_DIR_CANON/frontend"
BACKEND_ENV="$BACKEND_DIR/.env"
FRONTEND_ENV="$FRONTEND_DIR/.env.production"

for child_dir in "$BACKEND_DIR" "$FRONTEND_DIR"; do
    [[ ! -L "$child_dir" ]] || fail "$child_dir is a symlink. Refusing to inspect or remove the installation."
done
[[ ! -L "$BACKEND_ENV" ]] || fail "$BACKEND_ENV is a symlink; refusing to read configuration through it."

if [[ -d "$INSTALL_DIR_CANON" ]]; then
    ROOT_CA_KEY_PATH="$(find "$INSTALL_DIR_CANON" -name rootCA-key.pem -print -quit)"
    [[ -z "$ROOT_CA_KEY_PATH" ]] || fail "A mkcert rootCA-key.pem exists inside INSTALL_DIR at $ROOT_CA_KEY_PATH. Refusing to delete it; move the CA directory outside INSTALL_DIR first."

    if command -v mkcert >/dev/null 2>&1; then
        MKCERT_CAROOT="$(mkcert -CAROOT 2>/dev/null)" || fail "Could not identify mkcert's CA directory. Refusing to remove application files."
        [[ -n "$MKCERT_CAROOT" ]] || fail "mkcert returned an empty CA directory. Refusing to remove application files."
        MKCERT_CAROOT_CANON="$(realpath -m -- "$MKCERT_CAROOT")" || fail "Could not canonicalize mkcert's CA directory."
        if [[ "$MKCERT_CAROOT_CANON" == "$INSTALL_DIR_CANON" || "$MKCERT_CAROOT_CANON" == "$INSTALL_DIR_CANON/"* ]]; then
            fail "mkcert's CA directory is inside INSTALL_DIR. Refusing to delete the CA or its private key."
        fi
    fi
fi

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
    fail "DB_NAME does not match backend/.env. Refusing to use an environment override for a different database."
fi
if [[ -n "$ENV_DB_USER" && -n "$REQUESTED_DB_USER" && "$ENV_DB_USER" != "$REQUESTED_DB_USER" ]]; then
    fail "DB_USER does not match backend/.env. Refusing to use an environment override for a different role."
fi

DB_NAME="${ENV_DB_NAME:-$REQUESTED_DB_NAME}"
DB_USER="${ENV_DB_USER:-$REQUESTED_DB_USER}"
DB_PORT="${ENV_DB_PORT:-5432}"
if [[ -n "$DB_NAME" ]]; then
    [[ "$DB_NAME" =~ ^[A-Za-z_][A-Za-z0-9_]{0,62}$ ]] || fail "The configured database name is not a safe PostgreSQL identifier."
    case "$DB_NAME" in
        postgres|template0|template1) fail "Refusing to treat a PostgreSQL system database as Node Vault data." ;;
    esac
fi
if [[ -n "$DB_USER" ]]; then
    [[ "$DB_USER" =~ ^[A-Za-z_][A-Za-z0-9_]{0,62}$ ]] || fail "The configured database role is not a safe PostgreSQL identifier."
    [[ "$DB_USER" != postgres ]] || fail "Refusing to treat the PostgreSQL administrator role as the Node Vault role."
fi
[[ "$DB_PORT" =~ ^[1-9][0-9]{0,4}$ ]] && ((10#$DB_PORT <= 65535)) || fail "The configured PostgreSQL port is invalid."

repo_origin_matches() {
    local repository_dir="$1"
    local configured_url="$2"
    local ssh_url="$3"
    local https_url="$4"
    local remote_url=""

    [[ -d "$repository_dir" && ( -d "$repository_dir/.git" || -f "$repository_dir/.git" ) ]] || return 1
    command -v git >/dev/null 2>&1 || return 1
    remote_url="$(git -C "$repository_dir" remote get-url origin 2>/dev/null)" || return 1

    [[ "$remote_url" == "$configured_url" || "$remote_url" == "$ssh_url" || "$remote_url" == "$https_url" ]]
}

BACKEND_REPO="git@github.com:CarnageX19/password-manager-backend.git"
FRONTEND_REPO="git@github.com:CarnageX19/password-manager-plus.git"
BACKEND_REPO_MATCH=false
FRONTEND_REPO_MATCH=false
if repo_origin_matches "$BACKEND_DIR" "$BACKEND_REPO" \
    git@github.com:CarnageX19/password-manager-backend.git \
    https://github.com/CarnageX19/password-manager-backend.git; then
    BACKEND_REPO_MATCH=true
fi
if repo_origin_matches "$FRONTEND_DIR" "$FRONTEND_REPO" \
    git@github.com:CarnageX19/password-manager-plus.git \
    https://github.com/CarnageX19/password-manager-plus.git; then
    FRONTEND_REPO_MATCH=true
fi

read_unit_value() {
    local key="$1"
    awk -v wanted="$key" 'index($0, wanted "=") == 1 { print substr($0, length(wanted) + 2); exit }' "$SERVICE_FILE"
}

strip_systemd_outer_quotes() {
    local value="$1"
    value="${value%$'\r'}"
    if [[ ${#value} -ge 2 && "${value:0:1}" == '"' && "${value: -1}" == '"' ]]; then
        value="${value:1:${#value}-2}"
    fi
    printf '%s' "$value"
}

service_matches_install_dir() {
    local work_dir=""
    local env_file=""

    [[ -f "$SERVICE_FILE" && ! -L "$SERVICE_FILE" ]] || return 1
    grep -Fqx -- 'Description=Node Vault Password Manager' "$SERVICE_FILE" || return 1

    work_dir="$(strip_systemd_outer_quotes "$(read_unit_value WorkingDirectory)")"
    env_file="$(strip_systemd_outer_quotes "$(read_unit_value EnvironmentFile)")"
    [[ "$work_dir" == "$BACKEND_DIR" && ( "$env_file" == "$BACKEND_ENV" || "$env_file" == "$SYSTEM_ENV_FILE" ) ]]
}

SERVICE_FILE_PRESENT=false
SERVICE_MATCHES_INSTALL=false
SERVICE_LINK_PRESENT=false
if [[ -e "$SERVICE_FILE" || -L "$SERVICE_FILE" ]]; then
    [[ ! -L "$SERVICE_FILE" ]] || fail "$SERVICE_FILE is a symlink. Refusing to remove an indirectly referenced unit."
    [[ -f "$SERVICE_FILE" ]] || fail "$SERVICE_FILE exists but is not a regular file."
    SERVICE_FILE_PRESENT=true
    SERVICE_RESULT="unit found; identity check pending"
    command -v systemctl >/dev/null 2>&1 || fail "systemctl is unavailable, so the existing Node Vault service cannot be managed safely."
    service_matches_install_dir || fail "The systemd unit does not identify this INSTALL_DIR as Node Vault. Refusing to remove it."
    SERVICE_MATCHES_INSTALL=true
    SERVICE_ENV_FILE_CONFIG="$(strip_systemd_outer_quotes "$(read_unit_value EnvironmentFile)")"
    if [[ "$SERVICE_ENV_FILE_CONFIG" == "$SYSTEM_ENV_FILE" ]]; then
        [[ ! -L "$SYSTEM_ENV_FILE" ]] || fail "$SYSTEM_ENV_FILE is a symlink. Refusing to back up or remove it."
        if [[ -e "$SYSTEM_ENV_FILE" ]]; then
            [[ -f "$SYSTEM_ENV_FILE" ]] || fail "$SYSTEM_ENV_FILE is not a regular file. Refusing to remove it."
            SYSTEM_ENV_OWNER="$(sudo stat -c '%u' -- "$SYSTEM_ENV_FILE")" || fail "Could not inspect ownership of $SYSTEM_ENV_FILE."
            [[ "$SYSTEM_ENV_OWNER" == 0 ]] || fail "$SYSTEM_ENV_FILE is not root-owned. Refusing to remove it."
            SYSTEM_ENV_FILE_MANAGED=true
            SYSTEM_ENV_RESULT="present; will be backed up and removed"
        else
            SYSTEM_ENV_RESULT="referenced by service but absent"
        fi
    else
        SYSTEM_ENV_RESULT="legacy EnvironmentFile inside the application directory"
    fi
    SERVICE_EXEC_START="$(strip_systemd_outer_quotes "$(read_unit_value ExecStart)")"
    if [[ "$SERVICE_EXEC_START" == *"$INSTALL_DIR_CANON/"* ]]; then
        fail "The Node Vault service executable is inside INSTALL_DIR. Refusing to remove a Node.js runtime with the application."
    fi
    SERVICE_EXEC_PROGRAM="${SERVICE_EXEC_START%%[[:space:]]*}"
    SERVICE_EXEC_PROGRAM="${SERVICE_EXEC_PROGRAM#-}"
    if [[ "$SERVICE_EXEC_PROGRAM" == "$SERVICE_NODE_BIN" ]]; then
        if [[ -L "$SERVICE_NODE_BIN" ]]; then
            fail "$SERVICE_NODE_BIN is a symlink. Refusing to remove an indirectly referenced executable."
        elif [[ -e "$SERVICE_NODE_BIN" ]]; then
            [[ -f "$SERVICE_NODE_BIN" ]] || fail "$SERVICE_NODE_BIN is not a regular file."
            SERVICE_NODE_OWNER="$(sudo stat -c '%u' -- "$SERVICE_NODE_BIN")" || fail "Could not inspect the dedicated Node.js runtime owner."
            [[ "$SERVICE_NODE_OWNER" == 0 ]] || fail "$SERVICE_NODE_BIN is not root-owned. Refusing to remove it."
            SERVICE_NODE_RUNTIME_MANAGED=true
            SERVICE_NODE_RUNTIME_RESULT="present; will remove after service removal"
        else
            SERVICE_NODE_RUNTIME_RESULT="referenced by service but absent"
        fi
    fi
    if [[ "$SERVICE_EXEC_PROGRAM" == /* ]]; then
        SERVICE_EXEC_CANON="$(realpath -m -- "$SERVICE_EXEC_PROGRAM")" || fail "Could not validate the Node Vault service executable path."
        if [[ "$SERVICE_EXEC_CANON" == "$INSTALL_DIR_CANON" || "$SERVICE_EXEC_CANON" == "$INSTALL_DIR_CANON/"* ]]; then
            fail "The Node Vault service executable is inside INSTALL_DIR. Refusing to remove a Node.js runtime with the application."
        fi
    fi
    [[ -d /run/systemd/system ]] || fail "systemd is not running; the Node Vault unit cannot be stopped safely."
fi

if [[ -e "$WANTS_LINK" || -L "$WANTS_LINK" ]]; then
    [[ -L "$WANTS_LINK" ]] || fail "$WANTS_LINK exists but is not a symlink. Refusing to remove an unexpected file."
    command -v systemctl >/dev/null 2>&1 || fail "systemctl is unavailable, so the startup link cannot be removed safely."
    [[ -d /run/systemd/system ]] || fail "systemd is not running; the Node Vault startup link cannot be removed safely."
    LINK_TARGET="$(realpath -m -- "$WANTS_LINK")"
    [[ "$LINK_TARGET" == "$SERVICE_FILE" ]] || fail "The Node Vault startup link points somewhere unexpected."
    SERVICE_LINK_PRESENT=true
fi
if [[ "$SERVICE_FILE_PRESENT" == false && "$SERVICE_LINK_PRESENT" == false ]]; then
    SERVICE_RESULT="not present"
    AUTOSTART_RESULT="not present"
fi
if [[ "$SERVICE_FILE_PRESENT" == false ]] && command -v systemctl >/dev/null 2>&1; then
    REGISTERED_FRAGMENT="$(systemctl show -p FragmentPath --value "$SERVICE_NAME" 2>/dev/null)" ||
        fail "Could not inspect systemd registration for $SERVICE_NAME. Refusing to remove application files."
    if [[ "$REGISTERED_FRAGMENT" == "$SERVICE_FILE" ]]; then
        SERVICE_RESULT="still loaded from a missing unit file"
        fail "systemd still has $SERVICE_NAME loaded from the missing $SERVICE_FILE. Stop it and run 'sudo systemctl daemon-reload', then rerun 'bash uninstall.sh'."
    elif [[ "$REGISTERED_FRAGMENT" == /dev/null ]]; then
        SERVICE_RESULT="masked by a separate systemd entry"
        fail "systemd has $SERVICE_NAME masked by /dev/null. Refusing to alter that entry or remove application files."
    elif [[ -n "$REGISTERED_FRAGMENT" ]]; then
        fail "A unit named $SERVICE_NAME is registered from $REGISTERED_FRAGMENT, not the installer-managed path. Refusing to alter it or remove its application files."
    fi
fi
if [[ "$SERVICE_FILE_PRESENT" == false && "$SERVICE_LINK_PRESENT" == false ]]; then
    SERVICE_RESULT="not present"
    AUTOSTART_RESULT="not present"
elif [[ "$SERVICE_FILE_PRESENT" == false ]]; then
    SERVICE_RESULT="unit file absent; stale startup link found"
    AUTOSTART_RESULT="startup link found"
fi

APP_MARKER=false
if [[ -f "$BACKEND_DIR/package.json" && -f "$FRONTEND_DIR/package.json" && -f "$BACKEND_ENV" && -f "$FRONTEND_ENV" ]] &&
    grep -q '^POSTGRES_DB_NAME=' "$BACKEND_ENV" &&
    grep -q '^POSTGRES_DB_USER=' "$BACKEND_ENV" &&
    grep -q '^JWT_KEY=' "$BACKEND_ENV" &&
    grep -q '^VITE_BACKEND_URL=' "$FRONTEND_ENV"; then
    APP_MARKER=true
fi

INSTALL_DIR_PRESENT=false
if [[ -e "$INSTALL_DIR_CANON" || -L "$INSTALL_DIR_CANON" ]]; then
    [[ ! -L "$INSTALL_DIR_CANON" ]] || fail "The canonical INSTALL_DIR unexpectedly resolves to a symlink."
    [[ -d "$INSTALL_DIR_CANON" ]] || fail "INSTALL_DIR exists but is not a directory."
    INSTALL_DIR_PRESENT=true
    INSTALL_OWNER="$(stat -c '%u' -- "$INSTALL_DIR_CANON")"
    [[ "$INSTALL_OWNER" == "$EUID" ]] || fail "INSTALL_DIR is not owned by the current user; refusing to use elevated deletion."
fi

validate_install_mounts() {
    local mounted_target=""
    local mount_targets=""

    [[ "$INSTALL_DIR_PRESENT" == true ]] || return 0
    command -v findmnt >/dev/null 2>&1 || fail "findmnt is required to check for mounted filesystems inside INSTALL_DIR."
    mount_targets="$(findmnt --submounts --noheadings --raw --output TARGET --target "$INSTALL_DIR_CANON")" ||
        fail "Could not inspect filesystems mounted at or below INSTALL_DIR."
    while IFS= read -r mounted_target; do
        [[ -n "$mounted_target" ]] || continue
        if [[ "$mounted_target" == "$INSTALL_DIR_CANON" || "$mounted_target" == "$INSTALL_DIR_CANON/"* ]]; then
            fail "A filesystem is mounted at or below INSTALL_DIR ($mounted_target). Unmount it before uninstalling."
        fi
    done <<< "$mount_targets"
}

validate_install_mounts

INSTALL_VERIFIED=false
if [[ ( "$BACKEND_REPO_MATCH" == true && "$FRONTEND_REPO_MATCH" == true ) || "$APP_MARKER" == true || "$SERVICE_MATCHES_INSTALL" == true ]]; then
    INSTALL_VERIFIED=true
fi

if [[ "$INSTALL_DIR_PRESENT" == true ]]; then
    APP_RESULT="directory present; identity check pending"
else
    APP_RESULT="directory absent"
fi

if [[ "$INSTALL_VERIFIED" != true ]]; then
    if [[ "$INSTALL_DIR_PRESENT" == false && "$SERVICE_FILE_PRESENT" == false && "$SERVICE_LINK_PRESENT" == false ]]; then
        SERVICE_RESULT="already absent"
        AUTOSTART_RESULT="already absent"
        APP_RESULT="already absent"
        DATABASE_RESULT="not inspected; left untouched"
        ROLE_RESULT="not inspected; left untouched"
        BACKUP_RESULT="not needed (no Node Vault components found)"
        log "No Node Vault files or service were found at the configured location. Nothing was changed."
        print_summary
        exit 0
    fi
    fail "Could not verify this directory as Node Vault from repository remotes, configuration markers, or the service unit. Nothing was changed."
fi

if [[ "$INSTALL_VERIFIED" == true ]]; then
    APP_RESULT="verified as Node Vault; not yet removed"
    if [[ "$SERVICE_MATCHES_INSTALL" == true ]]; then
        SERVICE_RESULT="verified Node Vault unit found; not yet removed"
        AUTOSTART_RESULT="$([[ "$SERVICE_LINK_PRESENT" == true ]] && printf 'startup link found' || printf 'not enabled')"
    fi
    if [[ -n "$DB_NAME" ]]; then
        DATABASE_RESULT="configured database identified; not yet modified"
    else
        DATABASE_RESULT="database name unavailable"
    fi
    if [[ -n "$DB_USER" ]]; then
        ROLE_RESULT="configured role identified; not yet modified"
    else
        ROLE_RESULT="role name unavailable"
    fi
fi

[[ -n "$DB_NAME" ]] || fail "The installation is identified, but its database name is unavailable. Set DB_NAME explicitly or restore backend/.env; no components were changed."

if [[ "$PURGE_DATA" == true && ( -z "$ENV_DB_NAME" || -z "$ENV_DB_USER" ) ]]; then
    fail "Purge requires the database name and role in backend/.env so both targets can be verified. No components were changed."
fi

if [[ -n "$DB_NAME" && -z "$DB_USER" ]]; then
    warn "The database name is identified, but the role is not. Normal uninstall can preserve it; purge will be refused."
fi

if [[ "$PURGE_DATA" == true && -n "$CONFIRM_DATABASE_ARGUMENT" && "$CONFIRM_DATABASE_ARGUMENT" != "$DB_NAME" ]]; then
    fail "--confirm-database does not exactly match the configured database name."
fi

if [[ -t 0 ]]; then
    if [[ "$PURGE_DATA" == true ]]; then
        printf '\nPURGE WARNING: this permanently deletes database "%s" and its stored user data. A backup will be created first.\n' "$DB_NAME"
        printf 'Type the exact database name to confirm purge: '
        IFS= read -r typed_database || fail "Could not read the purge confirmation."
        [[ "$typed_database" == "$DB_NAME" ]] || fail "Database name did not match; nothing was changed."
    elif [[ "$ASSUME_YES" != true ]]; then
        printf '\nThis removes the Node Vault service and application files. The PostgreSQL database and role will be preserved.\n'
        printf 'Type uninstall to continue: '
        IFS= read -r typed_confirmation || fail "Could not read the uninstall confirmation."
        [[ "$typed_confirmation" == uninstall ]] || fail "Confirmation did not match; nothing was changed."
    fi
else
    [[ "$ASSUME_YES" == true ]] || fail "Non-interactive uninstall requires --yes. Nothing was changed."
    if [[ "$PURGE_DATA" == true ]]; then
        [[ -n "$CONFIRM_DATABASE_ARGUMENT" ]] || fail "Non-interactive purge also requires --confirm-database with the exact database name."
        [[ "$CONFIRM_DATABASE_ARGUMENT" == "$DB_NAME" ]] || fail "--confirm-database does not exactly match the configured database name."
    fi
fi

if [[ -n "$DB_NAME" || "$SERVICE_FILE_PRESENT" == true || "$SERVICE_LINK_PRESENT" == true ]]; then
    sudo -v || fail "Administrator authentication failed. Nothing was changed."
fi

DATABASE_EXISTS=false
ROLE_EXISTS=false
ROLE_HAS_MEMBERSHIPS=false
if [[ -n "$DB_NAME" ]]; then
    command -v pg_isready >/dev/null 2>&1 || fail "pg_isready is unavailable; cannot verify PostgreSQL before backup."
    command -v psql >/dev/null 2>&1 || fail "psql is unavailable; cannot verify PostgreSQL before backup."
    command -v pg_dump >/dev/null 2>&1 || fail "pg_dump is unavailable; mandatory database backup cannot be made."

    if ! sudo -u postgres pg_isready -q -p "$DB_PORT"; then
        fail "PostgreSQL is unavailable on port $DB_PORT. No service, application, or database changes were made."
    fi

    DATABASE_QUERY="$(sudo -u postgres psql -X -qAt -v ON_ERROR_STOP=1 -p "$DB_PORT" --dbname=postgres -c "SELECT 1 FROM pg_database WHERE datname = '$DB_NAME';")" ||
        fail "Could not inspect PostgreSQL databases. No destructive changes were made."
    [[ "$DATABASE_QUERY" == 1 ]] && DATABASE_EXISTS=true

    if [[ -n "$DB_USER" ]]; then
        ROLE_QUERY="$(sudo -u postgres psql -X -qAt -v ON_ERROR_STOP=1 -p "$DB_PORT" --dbname=postgres -c "SELECT 1 FROM pg_roles WHERE rolname = '$DB_USER';")" ||
            fail "Could not inspect PostgreSQL roles. No destructive changes were made."
        [[ "$ROLE_QUERY" == 1 ]] && ROLE_EXISTS=true
        if [[ "$ROLE_EXISTS" == true ]]; then
            ROLE_MEMBERSHIP_QUERY="$(sudo -u postgres psql -X -qAt -v ON_ERROR_STOP=1 -p "$DB_PORT" --dbname=postgres -c "SELECT 1 FROM pg_auth_members WHERE roleid = (SELECT oid FROM pg_roles WHERE rolname = '$DB_USER') OR member = (SELECT oid FROM pg_roles WHERE rolname = '$DB_USER') LIMIT 1;")" ||
                fail "Could not inspect PostgreSQL role memberships. No destructive changes were made."
            [[ "$ROLE_MEMBERSHIP_QUERY" != 1 ]] || ROLE_HAS_MEMBERSHIPS=true
        fi
    fi
fi

BACKUP_ROOT="$HOME_CANON/node-vault-backups"
[[ ! -L "$BACKUP_ROOT" ]] || fail "$BACKUP_ROOT is a symlink. Refusing to write a backup through it."
BACKUP_ROOT_CANON="$(realpath -m -- "$BACKUP_ROOT")" || fail "Could not canonicalize the backup directory."
if [[ "$BACKUP_ROOT_CANON" == "$INSTALL_DIR_CANON" || "$BACKUP_ROOT_CANON" == "$INSTALL_DIR_CANON/"* ]]; then
    fail "The backup directory would be inside INSTALL_DIR. Choose another INSTALL_DIR so the backup survives removal."
fi
if [[ -e "$BACKUP_ROOT_CANON" && ! -d "$BACKUP_ROOT_CANON" ]]; then
    fail "$BACKUP_ROOT_CANON exists but is not a directory."
fi

umask 077
mkdir -p -- "$BACKUP_ROOT_CANON" || fail "Could not create the backup directory."
chmod 0700 -- "$BACKUP_ROOT_CANON" || fail "Could not secure the backup directory permissions."

BACKUP_TIMESTAMP="$(date +%Y%m%d-%H%M%S)"
BACKUP_DIR="$BACKUP_ROOT_CANON/uninstall-$BACKUP_TIMESTAMP"
suffix=0
while [[ -e "$BACKUP_DIR" || -L "$BACKUP_DIR" ]]; do
    suffix=$((suffix + 1))
    BACKUP_DIR="$BACKUP_ROOT_CANON/uninstall-$BACKUP_TIMESTAMP-$suffix"
done
mkdir -m 0700 -- "$BACKUP_DIR" || fail "Could not create a timestamped backup directory."
BACKUP_RESULT="created; backup still in progress"

backup_file() {
    local source_file="$1"
    local relative_path="$2"
    local destination="$BACKUP_DIR/$relative_path"
    local destination_dir="$(dirname -- "$destination")"
    local source_real=""

    if [[ -L "$source_file" ]]; then
        fail "Refusing to back up symlinked installation file: $source_file"
    fi
    if [[ ! -e "$source_file" ]]; then
        log "Not present; skipped backup of $relative_path."
        return 0
    fi
    [[ -f "$source_file" ]] || fail "Expected a regular configuration file at $source_file."
    source_real="$(realpath -e -- "$source_file")" || fail "Could not canonicalize $source_file before backup."
    case "$source_real" in
        "$INSTALL_DIR_CANON"/*) ;;
        *) fail "Refusing to back up a file whose resolved path is outside INSTALL_DIR: $source_file" ;;
    esac

    mkdir -p -- "$destination_dir" || fail "Could not create a backup subdirectory."
    chmod 0700 -- "$destination_dir" || fail "Could not secure a backup subdirectory."
    install -m 0600 -- "$source_file" "$destination" || fail "Could not back up $relative_path. Uninstallation stopped before deletion."
    [[ -f "$destination" && ! -L "$destination" ]] || fail "Backup verification failed for $relative_path."
    chmod 0600 -- "$destination" || fail "Could not secure backup file $relative_path."
}

backup_service_file() {
    local destination="$BACKUP_DIR/systemd/node-vault.service"

    [[ -f "$SERVICE_FILE" && ! -L "$SERVICE_FILE" ]] || fail "The Node Vault systemd service file changed before backup."
    mkdir -p -- "$(dirname -- "$destination")" || fail "Could not create the systemd backup subdirectory."
    chmod 0700 -- "$(dirname -- "$destination")" || fail "Could not secure the systemd backup subdirectory."
    install -m 0600 -- "$SERVICE_FILE" "$destination" || fail "Could not back up the Node Vault systemd unit."
    [[ -s "$destination" && ! -L "$destination" ]] || fail "Backup verification failed for the Node Vault systemd unit."
    chmod 0600 -- "$destination" || fail "Could not secure the systemd backup file."
}

backup_system_environment_file() {
    local destination="$BACKUP_DIR/systemd/backend.env"
    local destination_dir="$(dirname -- "$destination")"

    [[ "$SYSTEM_ENV_FILE_MANAGED" == true ]] || return 0
    [[ -f "$SYSTEM_ENV_FILE" && ! -L "$SYSTEM_ENV_FILE" ]] ||
        fail "The systemd environment file changed before backup."
    mkdir -p -- "$destination_dir" || fail "Could not create the systemd environment backup directory."
    chmod 0700 -- "$destination_dir" || fail "Could not secure the systemd environment backup directory."
    sudo install -o "$EUID" -g "$(id -g)" -m 0600 -- "$SYSTEM_ENV_FILE" "$destination" ||
        fail "Could not back up the protected systemd environment file."
    [[ -s "$destination" && ! -L "$destination" ]] ||
        fail "Backup verification failed for the systemd environment file."
    chmod 0600 -- "$destination" || fail "Could not secure the systemd environment backup."
}

stop_service_for_backup() {
    local current_state=""

    [[ "$SERVICE_FILE_PRESENT" == true ]] || return 0

    if sudo systemctl is-active --quiet "$SERVICE_NAME"; then
        SERVICE_WAS_ACTIVE=true
        SERVICE_STOPPED_FOR_BACKUP=true
        sudo systemctl stop "$SERVICE_NAME" || fail "Could not stop Node Vault before creating a consistent backup. Nothing was deleted."
        SERVICE_RESULT="stopped temporarily for backup"
    else
        current_state="$(sudo systemctl show -p ActiveState --value "$SERVICE_NAME" 2>/dev/null || true)"
        case "$current_state" in
            inactive|failed|not-found)
                SERVICE_RESULT="already inactive before backup"
                ;;
            deactivating)
                SERVICE_WAS_ACTIVE=true
                SERVICE_STOPPED_FOR_BACKUP=true
                sudo systemctl stop "$SERVICE_NAME" || fail "Could not finish stopping Node Vault before backup. Nothing was deleted."
                SERVICE_RESULT="stopped temporarily for backup"
                ;;
            *)
                fail "Could not verify Node Vault was stopped before backup (state: ${current_state:-unknown}). Nothing was deleted."
                ;;
        esac
    fi
}

stop_service_for_backup

if [[ "$DATABASE_EXISTS" == true ]]; then
    DATABASE_DUMP="$BACKUP_DIR/database.dump"
    log "Backing up PostgreSQL database $DB_NAME..."
    if ! sudo -u postgres pg_dump -p "$DB_PORT" --format=custom --dbname="$DB_NAME" > "$DATABASE_DUMP"; then
        fail "The PostgreSQL backup failed. No service, application, or database deletion was attempted."
    fi
    [[ -s "$DATABASE_DUMP" ]] || fail "The PostgreSQL dump is empty. No service, application, or database deletion was attempted."
    chmod 0600 -- "$DATABASE_DUMP" || fail "Could not secure the PostgreSQL dump."
    DATABASE_RESULT="present; backup verified; will be preserved unless purge was requested"
else
    DATABASE_RESULT="not present in PostgreSQL; no dump was needed"
fi

backup_file "$BACKEND_ENV" backend/.env
backup_file "$FRONTEND_ENV" frontend/.env.production
backup_file "$BACKEND_DIR/keys/localhost+2.pem" backend/keys/localhost+2.pem
backup_file "$BACKEND_DIR/keys/localhost+2-key.pem" backend/keys/localhost+2-key.pem
backup_file "$FRONTEND_DIR/keys/localhost+2.pem" frontend/keys/localhost+2.pem
backup_file "$FRONTEND_DIR/keys/localhost+2-key.pem" frontend/keys/localhost+2-key.pem
backup_file "$INSTALL_DIR_CANON/certificates/rootCA.pem" certificates/rootCA.pem
if [[ "$SERVICE_FILE_PRESENT" == true ]]; then
    backup_service_file
    backup_system_environment_file
fi

cat > "$BACKUP_DIR/manifest.txt" <<EOF
Node Vault uninstall backup
Created: $(date --iso-8601=seconds)
Installation directory: $INSTALL_DIR_CANON
Mode: $([[ "$PURGE_DATA" == true ]] && printf 'complete purge requested' || printf 'normal uninstall; database and role preserved')
Database: ${DB_NAME:-not identified}
Database dump: $([[ "$DATABASE_EXISTS" == true ]] && printf 'database.dump (verified)' || printf 'not created because database was absent')
Systemd environment backup: $([[ "$SYSTEM_ENV_FILE_MANAGED" == true ]] && printf 'systemd/backend.env (verified)' || printf 'not present or not used by this unit')
Dedicated Node runtime: $([[ "$SERVICE_NODE_RUNTIME_MANAGED" == true ]] && printf 'verified at /usr/local/bin/node-vault-node' || printf 'not managed by this unit')
EOF
chmod 0600 -- "$BACKUP_DIR/manifest.txt" || fail "Could not secure the backup manifest."
BACKUP_RESULT="complete and verified"

remove_service() {
    local disable_failed=false
    local current_state=""
    local link_target=""

    if [[ "$SERVICE_FILE_PRESENT" == false && "$SERVICE_LINK_PRESENT" == false ]]; then
        SERVICE_RESULT="already absent"
        AUTOSTART_RESULT="already absent"
        return 0
    fi

    SERVICE_REMOVAL_STARTED=true

    if [[ "$SERVICE_FILE_PRESENT" == true ]]; then
        if sudo systemctl is-active --quiet "$SERVICE_NAME"; then
            sudo systemctl stop "$SERVICE_NAME" || fail "Could not stop the Node Vault service. Application files were preserved."
        else
            current_state="$(sudo systemctl show -p ActiveState --value "$SERVICE_NAME" 2>/dev/null || true)"
            case "$current_state" in
                inactive|failed|deactivating|maintenance|not-found) ;;
                *) fail "Could not verify the Node Vault service is stopped (state: ${current_state:-unknown}). Application files were preserved." ;;
            esac
        fi

        if ! sudo systemctl disable --now "$SERVICE_NAME"; then
            disable_failed=true
        fi
    fi

    if [[ -L "$WANTS_LINK" ]]; then
        link_target="$(realpath -m -- "$WANTS_LINK")"
        [[ "$link_target" == "$SERVICE_FILE" ]] || fail "The service startup link changed during uninstall; refusing to remove it."
        sudo rm -f -- "$WANTS_LINK" || fail "Could not remove the verified Node Vault startup link."
    elif [[ -e "$WANTS_LINK" ]]; then
        fail "The Node Vault startup path is no longer a symlink; refusing to remove it."
    fi

    if [[ "$SERVICE_FILE_PRESENT" == true ]]; then
        sudo rm -f -- "$SERVICE_FILE" || fail "Could not remove the verified Node Vault service file."
    fi

    sudo systemctl daemon-reload || fail "systemd could not reload after removing the Node Vault unit."

    if [[ "$SYSTEM_ENV_FILE_MANAGED" == true ]]; then
        [[ ! -L "$SYSTEM_ENV_FILE" ]] || fail "$SYSTEM_ENV_FILE became a symlink during uninstall."
        if [[ -e "$SYSTEM_ENV_FILE" ]]; then
            sudo rm -f -- "$SYSTEM_ENV_FILE" || fail "Could not remove the verified Node Vault systemd environment file."
        fi
        [[ ! -e "$SYSTEM_ENV_FILE" && ! -L "$SYSTEM_ENV_FILE" ]] ||
            fail "The Node Vault systemd environment file remains after removal."
        SYSTEM_ENV_RESULT="removed after verified backup"
    fi

    if [[ "$SERVICE_NODE_RUNTIME_MANAGED" == true ]]; then
        [[ ! -L "$SERVICE_NODE_BIN" ]] || fail "$SERVICE_NODE_BIN became a symlink during uninstall."
        sudo rm -f -- "$SERVICE_NODE_BIN" || fail "Could not remove the verified Node Vault service runtime."
        [[ ! -e "$SERVICE_NODE_BIN" && ! -L "$SERVICE_NODE_BIN" ]] ||
            fail "The dedicated Node Vault service runtime remains after removal."
        SERVICE_NODE_RUNTIME_RESULT="removed; shared nvm installation was preserved"
    fi

    # daemon-reload unloads the deleted unit. reset-failed can return an error
    # for that now-unknown unit, so verify removal directly below instead.

    [[ ! -e "$SERVICE_FILE" && ! -L "$SERVICE_FILE" ]] || fail "The Node Vault service file still exists after removal."
    [[ ! -e "$WANTS_LINK" && ! -L "$WANTS_LINK" ]] || fail "The automatic startup link still exists after removal."
    if sudo systemctl is-active --quiet "$SERVICE_NAME"; then
        fail "The Node Vault service is still active after removal."
    fi
    if sudo systemctl is-enabled --quiet "$SERVICE_NAME"; then
        fail "The Node Vault service is still enabled after removal."
    fi
    current_state="$(sudo systemctl show -p FragmentPath --value "$SERVICE_NAME" 2>/dev/null)" ||
        fail "Could not verify systemd registration was removed."
    [[ -z "$current_state" || "$current_state" == /dev/null ]] ||
        fail "A systemd unit named $SERVICE_NAME is still registered at $current_state."

    SERVICE_RESULT="stopped or already inactive; unit removed"
    AUTOSTART_RESULT="disabled; startup link removed"
    if [[ "$disable_failed" == true ]]; then
        warn "systemctl disable --now returned an error, but the verified Node Vault unit and startup link were removed and systemd reports it inactive and disabled."
    fi
}

remove_service

if [[ "$PURGE_DATA" == true ]]; then
    if [[ "$DATABASE_EXISTS" == true ]]; then
        DROP_DATABASE_LOG="$BACKUP_DIR/database-drop.log"
        log "Dropping the confirmed Node Vault database $DB_NAME..."
        if ! sudo -u postgres psql -X -v ON_ERROR_STOP=1 -v db_name="$DB_NAME" -p "$DB_PORT" --dbname=postgres > "$DROP_DATABASE_LOG" 2>&1 <<'SQL'
SELECT format('DROP DATABASE %I', :'db_name')
WHERE EXISTS (
    SELECT 1 FROM pg_database WHERE datname = :'db_name'
)
\gexec
SQL
        then
            chmod 0600 -- "$DROP_DATABASE_LOG" || fail "Could not secure the database-drop log."
            DATABASE_RESULT="preserved; database drop failed; see protected backup log"
            fail "PostgreSQL refused to drop the database. Application files were preserved; backup is available."
        fi
        chmod 0600 -- "$DROP_DATABASE_LOG" || fail "Could not secure the database-drop log."
        DATABASE_REMAINS="$(sudo -u postgres psql -X -qAt -v ON_ERROR_STOP=1 -p "$DB_PORT" --dbname=postgres -c "SELECT 1 FROM pg_database WHERE datname = '$DB_NAME';")" ||
            fail "Could not verify database removal. The application directory was preserved."
        [[ -z "$DATABASE_REMAINS" ]] || fail "The Node Vault database still exists after the drop request. Application files were preserved."
        DATABASE_RESULT="deleted after verified backup"
    else
        DATABASE_RESULT="already absent; no database was deleted"
    fi

    if [[ "$ROLE_EXISTS" == true && "$ROLE_HAS_MEMBERSHIPS" == true ]]; then
        ROLE_RESULT="preserved; it participates in PostgreSQL role memberships"
        warn "The database role was left intact because it is a member of, or grants membership to, another PostgreSQL role."
    elif [[ "$ROLE_EXISTS" == true ]]; then
        DROP_ROLE_LOG="$BACKUP_DIR/role-drop.log"
        log "Attempting to remove the configured Node Vault role without CASCADE..."
        if sudo -u postgres psql -X -v ON_ERROR_STOP=1 -v db_user="$DB_USER" -p "$DB_PORT" --dbname=postgres > "$DROP_ROLE_LOG" 2>&1 <<'SQL'
SELECT format('DROP ROLE %I', :'db_user')
WHERE EXISTS (
    SELECT 1 FROM pg_roles WHERE rolname = :'db_user'
)
\gexec
SQL
        then
            chmod 0600 -- "$DROP_ROLE_LOG" || fail "Could not secure the role-drop log."
            ROLE_REMAINS="$(sudo -u postgres psql -X -qAt -v ON_ERROR_STOP=1 -p "$DB_PORT" --dbname=postgres -c "SELECT 1 FROM pg_roles WHERE rolname = '$DB_USER';")" ||
                fail "Could not verify role removal. The application directory was preserved."
            if [[ -z "$ROLE_REMAINS" ]]; then
                ROLE_RESULT="deleted after PostgreSQL found no remaining dependencies"
            else
                ROLE_RESULT="still present after PostgreSQL reported success"
                FAILURE_NOTES+=("The configured role still exists after the drop request.")
                UNINSTALL_FAILED=true
            fi
        else
            chmod 0600 -- "$DROP_ROLE_LOG" || fail "Could not secure the role-drop log."
            if grep -Eqi 'cannot be dropped because some objects depend on it|dependent objects' "$DROP_ROLE_LOG"; then
                ROLE_RESULT="preserved; PostgreSQL reported remaining dependencies or ownership elsewhere"
                warn "The role was left intact because PostgreSQL reports dependencies. Details are in the protected backup log."
            else
                ROLE_RESULT="not removed; PostgreSQL reported an unexpected error (see protected backup log)"
                FAILURE_NOTES+=("Database role removal failed unexpectedly; the role was left intact.")
                UNINSTALL_FAILED=true
            fi
        fi
    else
        ROLE_RESULT="already absent; no role was deleted"
    fi
fi

if [[ "$INSTALL_DIR_PRESENT" == true ]]; then
    [[ ! -L "$INSTALL_DIR_CANON" ]] || fail "INSTALL_DIR became a symlink before deletion."
    CURRENT_INSTALL_PATH="$(realpath -e -- "$INSTALL_DIR_CANON")" || fail "INSTALL_DIR disappeared or became inaccessible before deletion."
    [[ "$CURRENT_INSTALL_PATH" == "$INSTALL_DIR_CANON" ]] || fail "INSTALL_DIR resolved somewhere else before deletion."
    validate_install_mounts
    rm -rf -- "$INSTALL_DIR_CANON" || fail "Could not remove the verified Node Vault installation directory."
    [[ ! -e "$INSTALL_DIR_CANON" && ! -L "$INSTALL_DIR_CANON" ]] || fail "The Node Vault installation directory remains after deletion."
    APP_RESULT="verified installation directory removed"
else
    APP_RESULT="already absent"
fi

if [[ "$PURGE_DATA" != true ]]; then
    if [[ "$DATABASE_EXISTS" == true ]]; then
        DATABASE_RESULT="preserved; verified backup is available"
    else
        DATABASE_RESULT="already absent; no database was deleted"
    fi
    if [[ "$ROLE_EXISTS" == true ]]; then
        ROLE_RESULT="preserved; credentials are in the protected backend/.env backup when present"
    elif [[ -n "$DB_USER" ]]; then
        ROLE_RESULT="already absent; no role was deleted"
    else
        ROLE_RESULT="not identified; untouched"
    fi
fi

if [[ "$UNINSTALL_FAILED" == true ]]; then
    print_summary
    exit 1
fi

log "Node Vault uninstallation completed."
print_summary
