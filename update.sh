#!/usr/bin/env bash

set -Eeuo pipefail

RUN_LOG_FILE=""
RUN_LOG_COMPONENT_DIR=""
RUN_STARTED_AT=""
SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"

SERVICE_NAME="node-vault.service"
SERVICE_FILE="/etc/systemd/system/$SERVICE_NAME"
SYSTEM_ENV_FILE="/etc/node-vault/backend.env"
POSTGRES_SERVICE="postgresql.service"
INITIAL_MIGRATION="001_initial_schema.sql"
INITIAL_MIGRATION_SHA256=""

INSTALL_DIR_INPUT="${INSTALL_DIR:-${HOME:-}/node-vault}"
BACKEND_REPO_URL="git@github.com:CarnageX19/password-manager-backend.git"
BACKEND_REPO_HTTPS="https://github.com/CarnageX19/password-manager-backend.git"
FRONTEND_REPO_URL="git@github.com:CarnageX19/password-manager-plus.git"
FRONTEND_REPO_HTTPS="https://github.com/CarnageX19/password-manager-plus.git"

BACKEND_RESULT="not started"
FRONTEND_RESULT="not started"
BACKEND_NPM_RESULT="not started"
FRONTEND_NPM_RESULT="not started"
BUILD_RESULT="not started"
MIGRATION_RESULT="not started"
SERVICE_RESULT="not started"
DATABASE_CONNECTIVITY_RESULT="not checked"
AUTOSTART_RESULT="not checked"
HEALTH_RESULT="not checked"
BACKUP_RESULT="not created"
BACKUP_DIR=""
ROLLBACK_RESULT="not needed"
FAILURE_MESSAGE=""

BACKEND_COMMIT_BEFORE="not recorded"
FRONTEND_COMMIT_BEFORE="not recorded"
BACKEND_COMMIT_TARGET="not recorded"
FRONTEND_COMMIT_TARGET="not recorded"

SERVICE_STOPPED_BY_UPDATE=false
RECOVERY_ATTEMPTED=false
UPDATE_FINISHED=false
APP_PORT="8000"
DB_NAME=""
DB_USER=""
DB_PASSWORD=""
DB_HOST=""
DB_PORT=""
NODE_BIN=""
NODE_VERSION=""
NODE_BIN_DIR=""
NODE_TOOL_BIN=""
BACKEND_BRANCH=""
FRONTEND_BRANCH=""
REPOSITORY_BRANCH=""
REPOSITORY_UPSTREAM=""
REPOSITORY_COMMIT=""

declare -A BACKEND_ENV_KEYS=()
declare -A FRONTEND_ENV_KEYS=()

log() {
    printf '\n[INFO] %s\n' "$1"
}

warn() {
    printf '\n[WARN] %s\n' "$1" >&2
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

print_report() {
    printf '\n==========================================\n'
    printf '          NODE VAULT UPDATE REPORT\n'
    printf '==========================================\n'
    printf 'Backend commits:          %s -> %s\n' "$BACKEND_COMMIT_BEFORE" "$BACKEND_COMMIT_TARGET"
    printf 'Backend branch:           %s\n' "${BACKEND_BRANCH:-not identified}"
    printf 'Backend result:           %s\n' "$BACKEND_RESULT"
    printf 'Backend dependencies:     %s\n' "$BACKEND_NPM_RESULT"
    printf 'Frontend commits:         %s -> %s\n' "$FRONTEND_COMMIT_BEFORE" "$FRONTEND_COMMIT_TARGET"
    printf 'Frontend branch:          %s\n' "${FRONTEND_BRANCH:-not identified}"
    printf 'Frontend result:          %s\n' "$FRONTEND_RESULT"
    printf 'Frontend dependencies:    %s\n' "$FRONTEND_NPM_RESULT"
    printf 'Frontend production build: %s\n' "$BUILD_RESULT"
    printf 'Database backup:          %s\n' "$BACKUP_RESULT"
    if [[ -n "$BACKUP_DIR" ]]; then
        printf 'Backup location:          %s\n' "$BACKUP_DIR"
    fi
    printf 'Migrations:               %s\n' "$MIGRATION_RESULT"
    printf 'Service:                  %s\n' "$SERVICE_RESULT"
    printf 'Automatic startup:        %s\n' "$AUTOSTART_RESULT"
    printf 'PostgreSQL connectivity:  %s\n' "$DATABASE_CONNECTIVITY_RESULT"
    printf 'HTTPS health check:       %s\n' "$HEALTH_RESULT"
    printf 'Rollback:                 %s\n' "$ROLLBACK_RESULT"
    if [[ -n "$RUN_LOG_FILE" ]]; then
        printf 'Run log:                  %s\n' "$RUN_LOG_FILE"
        printf 'Backend/frontend logs:    %s\n' "$RUN_LOG_COMPONENT_DIR"
    else
        printf 'Run log:                  not created (failure happened before log setup)\n'
    fi
    if [[ -n "$FAILURE_MESSAGE" ]]; then
        printf '\nFailed stage: %s\n' "$FAILURE_MESSAGE"
    fi
    printf '\nThe updater does not remove or replace the PostgreSQL data directory, environment files, TLS keys, root CA, or database backups.\n'
}

on_error() {
    local status=$?
    local error_line="$LINENO"

    trap - ERR
    FAILURE_MESSAGE="unexpected command failure at update.sh line $error_line (exit $status)"
    if [[ "$SERVICE_STOPPED_BY_UPDATE" == true && "$UPDATE_FINISHED" != true ]]; then
        attempt_recovery || true
    fi
    print_report
    exit "$status"
}
trap on_error ERR

fail() {
    FAILURE_MESSAGE="$1"
    printf '\n[ERROR] %s\n' "$FAILURE_MESSAGE" >&2
    if [[ "$SERVICE_STOPPED_BY_UPDATE" == true && "$UPDATE_FINISHED" != true ]]; then
        attempt_recovery || true
    fi
    print_report
    exit 1
}

source "$SCRIPT_DIR/lib/repository-config.sh"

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

load_env_keys() {
    local file="$1"
    local key=""

    while IFS= read -r key; do
        [[ -n "$key" ]] || continue
        if [[ "$file" == "$BACKEND_ENV" ]]; then
            BACKEND_ENV_KEYS["$key"]=1
        else
            FRONTEND_ENV_KEYS["$key"]=1
        fi
    done < <(awk '
        /^[[:space:]]*#/ || index($0, "=") == 0 { next }
        {
            line = $0
            sub(/^[[:space:]]*/, "", line)
            key = line
            sub(/=.*/, "", key)
            if (key ~ /^[A-Za-z_][A-Za-z0-9_]*$/) print key
        }
    ' "$file")
}

read_unit_value() {
    local key="$1"
    awk -v wanted="$key" 'index($0, wanted "=") == 1 { print substr($0, length(wanted) + 2); exit }' "$SERVICE_FILE"
}

strip_systemd_quotes() {
    local value="$1"
    value="${value%$'\r'}"
    if [[ ${#value} -ge 2 && "${value:0:1}" == '"' && "${value: -1}" == '"' ]]; then
        value="${value:1:${#value}-2}"
    fi
    printf '%s' "$value"
}

repo_origin_is_expected() {
    local repository_dir="$1"
    local expected_ssh="$2"
    local expected_https="$3"
    local origin=""

    origin="$(git -C "$repository_dir" remote get-url origin 2>/dev/null)" || return 1
    [[ "$origin" == "$expected_ssh" || "$origin" == "$expected_https" ]]
}

validate_repository() {
    local repository_dir="$1"
    local label="$2"
    local expected_ssh="$3"
    local expected_https="$4"
    local status=""
    local detached_commit=""
    local branch=""
    local upstream=""
    local branch_commit=""
    local upstream_commit=""
    local current_commit=""
    local -a matching_branches=()

    [[ -d "$repository_dir" && ! -L "$repository_dir" ]] || fail "$label repository directory is missing or is a symlink."
    git -C "$repository_dir" rev-parse --is-inside-work-tree >/dev/null 2>&1 || fail "$label is not a valid Git repository."
    repo_origin_is_expected "$repository_dir" "$expected_ssh" "$expected_https" ||
        fail "$label origin is not the expected Node Vault repository."

    REPOSITORY_PREVIOUS_COMMIT=""
    if ! REPOSITORY_BRANCH="$(git -C "$repository_dir" symbolic-ref --quiet --short HEAD)"; then
        detached_commit="$(git -C "$repository_dir" rev-parse HEAD)" || fail "Could not read detached $label commit."
        status="$(git -C "$repository_dir" status --porcelain --untracked-files=all)" || fail "Could not inspect detached $label Git status."
        [[ -z "$status" ]] || fail "$label is detached and has local changes. Resolve them before updating."

        while IFS=' ' read -r branch upstream; do
            [[ -n "$branch" && "$upstream" == origin/* ]] || continue
            branch_commit="$(git -C "$repository_dir" rev-parse "$branch" 2>/dev/null)" || continue
            upstream_commit="$(git -C "$repository_dir" rev-parse "$upstream" 2>/dev/null)" || continue
            [[ "$branch_commit" == "$detached_commit" || "$branch_commit" == "$upstream_commit" ]] || continue
            git -C "$repository_dir" merge-base --is-ancestor "$detached_commit" "$branch_commit" || continue
            matching_branches+=("$branch")
        done < <(git -C "$repository_dir" for-each-ref --format='%(refname:short) %(upstream:short)' refs/heads)

        ((${#matching_branches[@]} == 1)) ||
            fail "$label is detached, and there is no single clean local branch tracking origin that can be safely restored. Attach it to the intended branch manually."
        REPOSITORY_BRANCH="${matching_branches[0]}"
        log "$label was left detached by a previous update attempt; restoring its clean checkout to branch '$REPOSITORY_BRANCH'."
        git -c core.hooksPath=/dev/null -C "$repository_dir" switch --quiet "$REPOSITORY_BRANCH" ||
            fail "Could not restore detached $label checkout to branch '$REPOSITORY_BRANCH'."
        REPOSITORY_PREVIOUS_COMMIT="$detached_commit"
    fi
    REPOSITORY_UPSTREAM="$(git -C "$repository_dir" rev-parse --abbrev-ref --symbolic-full-name '@{u}')" ||
        fail "$label branch '$REPOSITORY_BRANCH' has no configured upstream."
    [[ "$REPOSITORY_UPSTREAM" == origin/* ]] || fail "$label upstream '$REPOSITORY_UPSTREAM' is not on origin."

    status="$(git -C "$repository_dir" status --porcelain --untracked-files=all)" || fail "Could not inspect $label Git status."
    [[ -z "$status" ]] || fail "$label has uncommitted or untracked files. Commit or move those files before updating."
    git -C "$repository_dir" cat-file -e 'HEAD:package-lock.json' 2>/dev/null ||
        fail "$label package-lock.json is not committed. Refusing to run npm ci."

    current_commit="$(git -C "$repository_dir" rev-parse HEAD)" || fail "Could not read $label's current commit."
    REPOSITORY_COMMIT="${REPOSITORY_PREVIOUS_COMMIT:-$current_commit}"
}

assert_install_files_untracked() {
    local repository_dir="$1"
    local commit="$2"
    local label="$3"
    shift 3
    local path=""
    local tracked=""

    for path in "$@"; do
        tracked="$(git -C "$repository_dir" ls-tree -r --name-only "$commit" -- "$path")" ||
            fail "Could not inspect $label commit $commit for installation-specific files."
        [[ -z "$tracked" ]] || fail "$label commit $commit tracks installation-specific path '$path'. Refusing to overwrite configuration, TLS files, or generated builds."
    done
}

check_backend_references() {
    local commit="$1"
    local references=""
    local reference=""
    local key=""
    local missing=()
    local value=""

    references="$(git -C "$BACKEND_DIR" grep -h -o -E 'process\.env\.[A-Za-z_][A-Za-z0-9_]*' "$commit" -- '*.js' '*.jsx' '*.cjs' '*.mjs' '*.ts' 2>/dev/null || true)"
    while IFS= read -r reference; do
        [[ -n "$reference" ]] || continue
        key="${reference##*.}"
        case "$key" in
            PORT|HOST) continue ;;
        esac
        if [[ -z "${BACKEND_ENV_KEYS[$key]:-}" ]]; then
            missing+=("$key")
        else
            value="$(read_dotenv_value "$BACKEND_ENV" "$key")"
            [[ -n "$value" ]] || missing+=("$key")
        fi
    done <<< "$references"

    if ((${#missing[@]} > 0)); then
        printf 'Missing backend environment keys in backend/.env: %s\n' "$(printf '%s\n' "${missing[@]}" | LC_ALL=C sort -u | paste -sd ', ' -)" >&2
        fail "The fetched backend release requires configuration that is not present. Add the listed values manually, then rerun the updater."
    fi
}

check_frontend_references() {
    local commit="$1"
    local references=""
    local reference=""
    local key=""
    local missing=()
    local value=""

    references="$(git -C "$FRONTEND_DIR" grep -h -o -E 'import\.meta\.env\.VITE_[A-Za-z0-9_]+' "$commit" -- '*.js' '*.jsx' '*.ts' '*.tsx' 2>/dev/null || true)"
    while IFS= read -r reference; do
        [[ -n "$reference" ]] || continue
        key="${reference##*.}"
        if [[ -z "${FRONTEND_ENV_KEYS[$key]:-}" ]]; then
            missing+=("$key")
        elif [[ "$key" != VITE_BACKEND_URL ]]; then
            value="$(read_dotenv_value "$FRONTEND_ENV" "$key")"
            [[ -n "$value" ]] || missing+=("$key")
        fi
    done <<< "$references"

    if ((${#missing[@]} > 0)); then
        printf 'Missing frontend environment keys in frontend/.env.production: %s\n' "$(printf '%s\n' "${missing[@]}" | LC_ALL=C sort -u | paste -sd ', ' -)" >&2
        fail "The fetched frontend release requires configuration that is not present. Add the listed values manually, then rerun the updater."
    fi
}

read_commit_nvmrc() {
    local repository_dir="$1"
    local commit="$2"
    local value=""

    if git -C "$repository_dir" cat-file -e "$commit:.nvmrc" 2>/dev/null; then
        value="$(git -C "$repository_dir" show "$commit:.nvmrc")" || fail "Could not read .nvmrc from commit $commit."
        value="${value%%$'\n'*}"
        value="${value//$'\r'/}"
        value="${value#${value%%[![:space:]]*}}"
        value="${value%${value##*[![:space:]]}}"
        [[ "$value" =~ ^v?[0-9]+\.[0-9]+\.[0-9]+$ ]] ||
            fail "$repository_dir .nvmrc must declare an exact Node.js version matching the installed service runtime."
        printf '%s' "${value#v}"
    fi
}

check_commit_node_version() {
    local backend_version=""
    local frontend_version=""

    backend_version="$(read_commit_nvmrc "$BACKEND_DIR" "$BACKEND_COMMIT_TARGET")"
    frontend_version="$(read_commit_nvmrc "$FRONTEND_DIR" "$FRONTEND_COMMIT_TARGET")"
    if [[ -n "$backend_version" && -n "$frontend_version" && "$backend_version" != "$frontend_version" ]]; then
        fail "Backend and frontend .nvmrc files declare different Node.js versions."
    fi
    if [[ -n "$backend_version" && "$backend_version" != "${NODE_VERSION#v}" ]]; then
        fail "The fetched backend .nvmrc requires Node.js $backend_version, but node-vault.service uses $NODE_VERSION. Update the service runtime manually first."
    fi
    if [[ -n "$frontend_version" && "$frontend_version" != "${NODE_VERSION#v}" ]]; then
        fail "The fetched frontend .nvmrc requires Node.js $frontend_version, but node-vault.service uses $NODE_VERSION. Update the service runtime manually first."
    fi
}

db_psql() {
    PGPASSWORD="$DB_PASSWORD" psql \
        -X \
        -h "$DB_HOST" \
        -p "$DB_PORT" \
        -U "$DB_USER" \
        -d "$DB_NAME" \
        -v ON_ERROR_STOP=1 \
        "$@"
}

run_npm() {
    env \
        -u PGPASSWORD \
        -u POSTGRES_DB_NAME \
        -u POSTGRES_DB_USER \
        -u POSTGRES_DB_PORT \
        -u POSTGRES_HOSTNAME \
        -u POSTGRES_PASSWORD \
        -u DB_PASSWORD \
        -u JWT_KEY \
        -u JWT_REFRESH_KEY \
        -u JWT_EXPIRES_IN \
        -u JWT_REFRESH_EXPIRES_IN \
        -u FRONTEND_URL \
        npm "$@"
}

db_baseline_schema_matches() {
    local result=""

    result="$(db_psql -qAt <<'SQL'
WITH expected(table_name, column_name, data_type, is_nullable, is_identity) AS (
    VALUES
        ('userlogin_details', 'username', 'character varying', 'NO', 'NO'),
        ('userlogin_details', 'password', 'character varying', 'NO', 'NO'),
        ('userlogin_details', 'recovery_key', 'text', 'NO', 'NO'),
        ('userlogin_details', 'time_created', 'timestamp with time zone', 'NO', 'NO'),
        ('master_key_table', 'id', 'bigint', 'NO', 'YES'),
        ('master_key_table', 'username', 'character varying', 'YES', 'NO'),
        ('master_key_table', 'master_key', 'text', 'YES', 'NO'),
        ('master_key_table', 'master_pin', 'text', 'NO', 'NO'),
        ('master_key_table', 'master_key_iv', 'text', 'NO', 'NO'),
        ('master_key_table', 'salt', 'text', 'NO', 'NO'),
        ('credentials_table', 'id', 'text', 'NO', 'NO'),
        ('credentials_table', 'username', 'text', 'NO', 'NO'),
        ('credentials_table', 'url', 'text', 'YES', 'NO'),
        ('credentials_table', 'web_username', 'text', 'YES', 'NO'),
        ('credentials_table', 'pass', 'text', 'YES', 'NO'),
        ('credentials_table', 'iv', 'text', 'YES', 'NO'),
        ('credentials_table', 'created_at', 'timestamp with time zone', 'NO', 'NO')
), expected_primary_keys(table_name, constraint_name) AS (
    VALUES
        ('userlogin_details', 'creds_pkey'),
        ('master_key_table', 'master_pkey'),
        ('credentials_table', 'mass_table_pkey')
), expected_foreign_keys(table_name, constraint_name, referenced_table) AS (
    VALUES
        ('master_key_table', 'master_username_fkey1', 'userlogin_details'),
        ('credentials_table', 'mass_table_username_fkey', 'userlogin_details')
)
SELECT CASE
    WHEN NOT EXISTS (
        SELECT 1
        FROM expected e
        LEFT JOIN information_schema.columns c
          ON c.table_schema = 'public'
         AND c.table_name = e.table_name
         AND c.column_name = e.column_name
        WHERE c.column_name IS NULL
           OR c.data_type <> e.data_type
           OR c.is_nullable <> e.is_nullable
           OR c.is_identity <> e.is_identity
    )
    AND NOT EXISTS (
        SELECT 1
        FROM expected_primary_keys e
        LEFT JOIN pg_constraint c
          ON c.conname = e.constraint_name
         AND c.contype = 'p'
         AND c.conrelid = to_regclass('public.' || e.table_name)
        WHERE c.oid IS NULL
    )
    AND (SELECT count(*) = 17 FROM information_schema.columns
         WHERE table_schema = 'public'
           AND table_name IN ('userlogin_details', 'master_key_table', 'credentials_table'))
    AND NOT EXISTS (
        SELECT 1
        FROM expected_foreign_keys e
        LEFT JOIN pg_constraint c
          ON c.conname = e.constraint_name
         AND c.contype = 'f'
         AND c.conrelid = to_regclass('public.' || e.table_name)
         AND c.confrelid = to_regclass('public.' || e.referenced_table)
        WHERE c.oid IS NULL
    )
    -- PostgreSQL 18 exposes NOT NULL constraints in pg_constraint, so count
    -- only the key constraints that define the original migration schema.
    AND (SELECT count(*) = 3 FROM pg_constraint
         WHERE contype = 'p'
           AND conrelid IN (to_regclass('public.userlogin_details'),
                            to_regclass('public.master_key_table'),
                            to_regclass('public.credentials_table')))
    AND (SELECT count(*) = 2 FROM pg_constraint
         WHERE contype = 'f'
           AND conrelid IN (to_regclass('public.userlogin_details'),
                            to_regclass('public.master_key_table'),
                            to_regclass('public.credentials_table')))
    -- Some PostgreSQL versions retain the redundant UNIQUE from 001 while
    -- others fold it into the primary key. Accept either representation.
    AND (SELECT count(*) <= 1 FROM pg_constraint
         WHERE contype = 'u'
           AND conrelid IN (to_regclass('public.userlogin_details'),
                            to_regclass('public.master_key_table'),
                            to_regclass('public.credentials_table')))
    AND NOT EXISTS (
        SELECT 1 FROM pg_constraint c
        WHERE c.contype = 'u'
          AND c.conrelid IN (to_regclass('public.userlogin_details'),
                             to_regclass('public.master_key_table'),
                             to_regclass('public.credentials_table'))
          AND NOT (
              c.conrelid = to_regclass('public.userlogin_details')
              AND c.conname = 'userlogin_details_username_key'
              AND c.conkey = ARRAY[(SELECT attnum FROM pg_attribute
                                    WHERE attrelid = c.conrelid AND attname = 'username')]
          )
    )
    AND NOT EXISTS (
        SELECT 1 FROM pg_constraint c
        WHERE c.conrelid IN (to_regclass('public.userlogin_details'),
                             to_regclass('public.master_key_table'),
                             to_regclass('public.credentials_table'))
          AND c.contype NOT IN ('n', 'p', 'f', 'u')
    )
    THEN 'yes'
    ELSE 'no'
END;
SQL
)" || return 1
    [[ "$result" == yes ]]
}

migration_table_is_valid() {
    local result=""

    result="$(db_psql -qAt -c "
        SELECT CASE WHEN
            (SELECT count(*) = 3 FROM information_schema.columns
             WHERE table_schema = 'public' AND table_name = 'schema_migrations'
               AND ((column_name = 'version' AND data_type = 'text' AND is_nullable = 'NO')
                 OR (column_name = 'checksum' AND data_type = 'text' AND is_nullable = 'NO')
                 OR (column_name = 'applied_at' AND data_type = 'timestamp with time zone' AND is_nullable = 'NO')))
            AND EXISTS (
                SELECT 1 FROM pg_constraint c
                WHERE c.conrelid = to_regclass('public.schema_migrations')
                  AND c.contype = 'p'
                  AND c.conkey = ARRAY[(SELECT attnum FROM pg_attribute
                                        WHERE attrelid = c.conrelid AND attname = 'version')]
            )
        THEN 'yes' ELSE 'no' END;
    ")" || return 1
    [[ "$result" == yes ]]
}

record_baseline_migration() {
    local migration_name="$1"
    local checksum="$2"

    db_psql --single-transaction -q -c "
        CREATE TABLE IF NOT EXISTS public.schema_migrations (
            version text PRIMARY KEY,
            checksum text NOT NULL,
            applied_at timestamp with time zone NOT NULL DEFAULT now()
        );
        INSERT INTO public.schema_migrations(version, checksum)
        VALUES ('$migration_name', '$checksum');
    " >/dev/null
}

validate_migration_sql() {
    local migration_file="$1"
    local migration_name="$(basename -- "$migration_file")"

    [[ "$migration_name" =~ ^[0-9]{3}_[A-Za-z0-9._-]+\.sql$ ]] ||
        fail "Migration filename '$migration_name' does not follow the required NNN_name.sql format."
    if tr '\n' ' ' < "$migration_file" | grep -Eiq 'DROP[[:space:]]+|DELETE[[:space:]]+FROM|TRUNCATE([[:space:]]|;)|GRANT[[:space:]]+|REVOKE[[:space:]]+|(CREATE|ALTER)[[:space:]]+(ROLE|USER|DATABASE)'; then
        fail "Migration '$migration_name' contains a destructive SQL operation. Review it manually; the updater will not apply it."
    fi
    if [[ "$migration_name" =~ (down|rollback|revert|downgrade) ]]; then
        fail "Migration '$migration_name' is named as a rollback or downgrade. The updater applies forward migrations only."
    fi
    if grep -Eiq '^[[:space:]]*\\|^[[:space:]]*(BEGIN|START[[:space:]]+TRANSACTION|COMMIT|END|ROLLBACK|ABORT|SAVEPOINT|RELEASE([[:space:]]+SAVEPOINT)?|PREPARE[[:space:]]+TRANSACTION)([[:space:];]|$)' "$migration_file"; then
        fail "Migration '$migration_name' must contain plain SQL without psql commands or transaction-control statements."
    fi
}

apply_database_migrations() {
    local migration_file=""
    local migration_name=""
    local checksum=""
    local table_exists=""
    local rows=""
    local tracked_name=""
    local tracked_checksum=""
    local wrapper=""
    local sequence=""
    local applied_names=()
    local -A migration_checksums=()
    local -A tracked_checksums=()
    local -A sequence_seen=()
    local migration_files=()
    local expected_sequence=1
    local pending_migration_seen=false

    shopt -s nullglob
    migration_files=("$MIGRATION_DIR"/*.sql)
    shopt -u nullglob
    ((${#migration_files[@]} > 0)) || fail "No SQL migrations were found in $MIGRATION_DIR."
    mapfile -t migration_files < <(printf '%s\n' "${migration_files[@]}" | LC_ALL=C sort)

    for migration_file in "${migration_files[@]}"; do
        [[ -f "$migration_file" && ! -L "$migration_file" ]] || fail "Migration path is not a regular file: $migration_file"
        validate_migration_sql "$migration_file"
        migration_name="$(basename -- "$migration_file")"
        sequence="${migration_name:0:3}"
        (( 10#$sequence == expected_sequence )) ||
            fail "Database migration sequence is not contiguous at '$migration_name'; expected $(printf '%03d' "$expected_sequence"). Manual review is required."
        expected_sequence=$((expected_sequence + 1))
        [[ -z "${sequence_seen[$sequence]:-}" ]] || fail "Multiple migrations use sequence number $sequence."
        sequence_seen["$sequence"]=1
        checksum="$(git -C "$BACKEND_DIR" show "HEAD:database/migrations/$migration_name" | sha256sum | awk '{print $1}')" ||
            fail "Could not checksum committed migration $migration_name."
        migration_checksums["$migration_name"]="$checksum"
        [[ "$migration_name" != "$INITIAL_MIGRATION" || "$checksum" == "$INITIAL_MIGRATION_SHA256" ]] ||
            fail "The initial migration has changed from the installer baseline. Manual schema review is required."
    done

    [[ -n "${migration_checksums[$INITIAL_MIGRATION]:-}" ]] || fail "The initial migration $INITIAL_MIGRATION is missing."
    table_exists="$(db_psql -qAt -c "SELECT to_regclass('public.schema_migrations') IS NOT NULL;")" ||
        fail "Could not inspect the database migration tracking table."

    if [[ "$table_exists" != t ]]; then
        db_baseline_schema_matches || fail "The existing database does not match the known 001 schema. No migration tracking changes were made."
        record_baseline_migration "$INITIAL_MIGRATION" "${migration_checksums[$INITIAL_MIGRATION]}" ||
            fail "Could not safely initialize schema_migrations."
        MIGRATION_RESULT="recorded verified 001 baseline; checking for new migrations"
    else
        migration_table_is_valid || fail "public.schema_migrations exists but has an unexpected structure. Manual review is required."
    fi

    rows="$(db_psql -qAt -F '|' -c 'SELECT version, checksum FROM public.schema_migrations ORDER BY version;')" ||
        fail "Could not read applied migration history."
    while IFS='|' read -r tracked_name tracked_checksum; do
        [[ -n "$tracked_name" ]] || continue
        [[ -n "${migration_checksums[$tracked_name]:-}" ]] || fail "Database tracks '$tracked_name', but that migration is absent from this release."
        [[ "$tracked_checksum" == "${migration_checksums[$tracked_name]}" ]] ||
            fail "Applied migration '$tracked_name' has a different checksum. Manual review is required."
        tracked_checksums["$tracked_name"]="$tracked_checksum"
    done <<< "$rows"

    for migration_file in "${migration_files[@]}"; do
        migration_name="$(basename -- "$migration_file")"
        if [[ -z "${tracked_checksums[$migration_name]:-}" ]]; then
            pending_migration_seen=true
        elif [[ "$pending_migration_seen" == true ]]; then
            fail "Database migration history skips an earlier migration before an already applied migration. Manual review is required."
        fi
    done

    if [[ -z "${tracked_checksums[$INITIAL_MIGRATION]:-}" ]]; then
        db_baseline_schema_matches || fail "The database has no tracked 001 migration and does not match the known initial schema."
        record_baseline_migration "$INITIAL_MIGRATION" "${migration_checksums[$INITIAL_MIGRATION]}" ||
            fail "Could not record the verified 001 baseline."
        tracked_checksums["$INITIAL_MIGRATION"]="${migration_checksums[$INITIAL_MIGRATION]}"
        MIGRATION_RESULT="recorded verified 001 baseline"
    fi
    for migration_file in "${migration_files[@]}"; do
        migration_name="$(basename -- "$migration_file")"
        checksum="${migration_checksums[$migration_name]}"
        if [[ -n "${tracked_checksums[$migration_name]:-}" ]]; then
            continue
        fi

        if [[ "$migration_name" == "$INITIAL_MIGRATION" ]]; then
            db_baseline_schema_matches || fail "The database schema does not match the initial migration; refusing to run 001."
            record_baseline_migration "$migration_name" "$checksum" || fail "Could not record the verified 001 baseline."
            tracked_checksums["$migration_name"]="$checksum"
            continue
        fi

        wrapper="$TEMP_DIR/migration-$migration_name"
        cat -- "$migration_file" > "$wrapper" || fail "Could not prepare migration $migration_name."
        printf '\nINSERT INTO public.schema_migrations(version, checksum) VALUES (\x27%s\x27, \x27%s\x27);\n' \
            "$migration_name" "$checksum" >> "$wrapper" || fail "Could not prepare migration tracking for $migration_name."
        chmod 0600 -- "$wrapper" || fail "Could not secure temporary migration input."
        log "Applying database migration $migration_name..."
        if ! db_psql --single-transaction -q --file "$wrapper"; then
            MIGRATION_RESULT="failed at $migration_name; earlier successful migrations remain applied; database backup is available"
            fail "Migration $migration_name failed. The updater stopped without restoring or downgrading the database."
        fi
        tracked_checksums["$migration_name"]="$checksum"
        applied_names+=("$migration_name")
    done

    if ((${#applied_names[@]} > 0)); then
        MIGRATION_RESULT="verified 001 baseline; applied ${applied_names[*]}"
    elif [[ "$MIGRATION_RESULT" == "recorded verified 001 baseline; checking for new migrations" ]]; then
        MIGRATION_RESULT="recorded verified 001 baseline; no new migrations"
    else
        MIGRATION_RESULT="verified tracked migration history; no new migrations"
    fi
}

backup_file() {
    local source_file="$1"
    local relative_path="$2"
    local destination="$BACKUP_DIR/$relative_path"
    local destination_dir="$(dirname -- "$destination")"
    local source_real=""

    [[ -f "$source_file" && ! -L "$source_file" ]] || fail "Required backup file is missing or symlinked: $relative_path"
    source_real="$(realpath -e -- "$source_file")" || fail "Could not canonicalize $relative_path."
    case "$source_real" in
        "$INSTALL_DIR_CANON"/*) ;;
        *) fail "Refusing to back up a file outside INSTALL_DIR: $relative_path" ;;
    esac
    mkdir -p -- "$destination_dir" || fail "Could not create a protected backup subdirectory."
    chmod 0700 -- "$destination_dir" || fail "Could not secure a backup subdirectory."
    install -m 0600 -- "$source_file" "$destination" || fail "Could not back up $relative_path."
    [[ -s "$destination" && ! -L "$destination" ]] || fail "Backup verification failed for $relative_path."
    chmod 0600 -- "$destination" || fail "Could not secure backup file $relative_path."
}

backup_system_environment_file() {
    local destination="$BACKUP_DIR/systemd/backend.env"

    [[ "$UNIT_ENV_FILE" == "$SYSTEM_ENV_FILE" ]] || return 0
    sudo test -f "$SYSTEM_ENV_FILE" && ! sudo test -L "$SYSTEM_ENV_FILE" ||
        fail "The systemd environment file is missing or symlinked."
    install -d -m 0700 -- "$BACKUP_DIR/systemd" || fail "Could not create the systemd backup directory."
    sudo install -o "$EUID" -g "$(id -g)" -m 0600 -- "$SYSTEM_ENV_FILE" "$destination" ||
        fail "Could not back up the systemd environment file."
    [[ -s "$destination" && ! -L "$destination" ]] || fail "Systemd environment backup verification failed."
    chmod 0600 -- "$destination" || fail "Could not secure the systemd environment backup."
}

wait_for_health() {
    local attempt=0
    local health_url="https://localhost:$APP_PORT/test"

    for attempt in {1..20}; do
        if curl --resolve "localhost:$APP_PORT:127.0.0.1" --cacert "$ROOT_CA_COPY" --connect-timeout 2 --max-time 5 --fail --silent --output /dev/null "$health_url" 2>/dev/null; then
            return 0
        fi
        sleep 1
    done
    return 1
}

capture_service_diagnostics() {
    log "Final HTTPS probe output:"
    curl --resolve "localhost:$APP_PORT:127.0.0.1" --cacert "$ROOT_CA_COPY" --connect-timeout 2 --max-time 5 --fail --silent --show-error --output /dev/null "https://localhost:$APP_PORT/test" || true
    log "Saving Node Vault systemd status and journal output to the run log..."
    sudo systemctl --no-pager --full status "$SERVICE_NAME" || true
    sudo journalctl -u "$SERVICE_NAME" --since "$RUN_STARTED_AT" --no-pager -n 120 || true
}

restore_repository_commit() {
    local repository_dir="$1"
    local old_commit="$2"
    local label="$3"
    local current_commit=""
    local status=""

    current_commit="$(git -C "$repository_dir" rev-parse HEAD)" || return 1
    [[ "$current_commit" == "$old_commit" ]] && return 0
    status="$(git -C "$repository_dir" status --porcelain --untracked-files=all)" || return 1
    [[ -z "$status" ]] || {
        warn "$label has local changes after the failed update; preserving them and not checking out the old commit."
        return 1
    }
    if ! git -c core.hooksPath=/dev/null -C "$repository_dir" switch --detach "$old_commit"; then
        warn "Could not restore the previous $label commit $old_commit."
        return 1
    fi
    return 0
}

attempt_recovery() {
    local backend_restored=true
    local frontend_restored=true

    [[ "$RECOVERY_ATTEMPTED" == false ]] || return 0
    RECOVERY_ATTEMPTED=true
    ROLLBACK_RESULT="attempting previous application source and build"
    log "Attempting to restore the previous application version. Database changes will not be reverted."

    if sudo systemctl is-active --quiet "$SERVICE_NAME"; then
        if ! sudo systemctl stop "$SERVICE_NAME"; then
            ROLLBACK_RESULT="failed: could not stop the new service"
            SERVICE_RESULT="failed during update; restart needs manual attention"
            return 1
        fi
    fi

    if ! restore_repository_commit "$BACKEND_DIR" "$BACKEND_COMMIT_BEFORE" "backend"; then
        backend_restored=false
    fi
    if ! restore_repository_commit "$FRONTEND_DIR" "$FRONTEND_COMMIT_BEFORE" "frontend"; then
        frontend_restored=false
    fi
    if [[ "$backend_restored" != true || "$frontend_restored" != true ]]; then
        ROLLBACK_RESULT="partial or failed; repository state needs manual review"
        SERVICE_RESULT="stopped; previous source restoration was incomplete"
        return 1
    fi

    if ! run_project_command backend "$BACKEND_DIR" run_npm ci; then
        ROLLBACK_RESULT="previous commits restored, but backend npm ci failed"
        SERVICE_RESULT="stopped; previous backend dependencies could not be restored"
        return 1
    fi
    if ! run_project_command frontend "$FRONTEND_DIR" run_npm ci; then
        ROLLBACK_RESULT="previous commits restored, but frontend npm ci failed"
        SERVICE_RESULT="stopped; previous frontend dependencies could not be restored"
        return 1
    fi
    if ! run_project_command frontend "$FRONTEND_DIR" run_npm run build || [[ ! -s "$FRONTEND_DIR/dist/index.html" ]]; then
        ROLLBACK_RESULT="previous commits restored, but the previous frontend build failed"
        BUILD_RESULT="rollback build failed"
        SERVICE_RESULT="stopped; previous frontend build could not be restored"
        return 1
    fi

    if ! sudo systemctl start "$SERVICE_NAME"; then
        capture_service_diagnostics
        ROLLBACK_RESULT="previous source/build restored, but the old service failed to start"
        SERVICE_RESULT="failed to start after rollback"
        return 1
    fi
    if ! wait_for_health; then
        capture_service_diagnostics
        ROLLBACK_RESULT="previous source/build restored, but the old service health check failed"
        SERVICE_RESULT="started after rollback; unhealthy"
        HEALTH_RESULT="failed after rollback"
        return 1
    fi

    ROLLBACK_RESULT="previous source/build restored and HTTPS health check passed; any repository advanced by this run is detached at its previous commit"
    BACKEND_RESULT="rolled back to previous commit"
    FRONTEND_RESULT="rolled back to previous commit"
    BACKEND_NPM_RESULT="old lockfile reinstalled"
    FRONTEND_NPM_RESULT="old lockfile reinstalled"
    BUILD_RESULT="previous production build restored"
    SERVICE_RESULT="old application active after rollback"
    HEALTH_RESULT="passed after rollback"
    return 0
}

[[ "$(uname -s)" == Linux ]] || fail "This updater supports Linux only."
[[ "$EUID" -ne 0 ]] || fail "Do not run this updater as root; run it as the installation user."
[[ -n "${HOME:-}" && -d "$HOME" ]] || fail "The installation user's home directory could not be identified."
[[ "$INSTALL_DIR_INPUT" == /* ]] || fail "INSTALL_DIR must be an absolute path."

for required_command in sudo realpath git systemctl findmnt pg_isready psql pg_dump pg_restore sha256sum curl stat install chmod mktemp date awk grep find tr paste sort id uname sleep basename dirname cat tee; do
    command -v "$required_command" >/dev/null 2>&1 || fail "Required command '$required_command' is unavailable."
done
command -v env >/dev/null 2>&1 || fail "Required command 'env' is unavailable."

setup_run_logging update

load_repository_config "$SCRIPT_DIR"
BACKEND_REPO_URL="${BACKEND_REPO:-$BACKEND_REPO_URL}"
FRONTEND_REPO_URL="${FRONTEND_REPO:-$FRONTEND_REPO_URL}"

INSTALL_LINK_CHECK="$INSTALL_DIR_INPUT"
while [[ "$INSTALL_LINK_CHECK" != / && "$INSTALL_LINK_CHECK" == */ ]]; do
    INSTALL_LINK_CHECK="${INSTALL_LINK_CHECK%/}"
done
[[ ! -L "$INSTALL_LINK_CHECK" ]] || fail "INSTALL_DIR is a symlink. Pass its canonical absolute path."
HOME_CANON="$(realpath -e -- "$HOME")" || fail "Could not canonicalize the installation user's home directory."
INSTALL_DIR_CANON="$(realpath -e -- "$INSTALL_DIR_INPUT")" || fail "INSTALL_DIR does not exist or cannot be canonicalized."
INSTALL_DIR_LEXICAL="$(realpath -m -s -- "$INSTALL_DIR_INPUT")" || fail "Could not normalize INSTALL_DIR."
[[ "$INSTALL_DIR_LEXICAL" == "$INSTALL_DIR_CANON" ]] || fail "INSTALL_DIR traverses a symlink. Pass its canonical path explicitly."
[[ "$INSTALL_DIR_CANON" != / && "$INSTALL_DIR_CANON" != "$HOME_CANON" ]] || fail "Refusing to update the filesystem root or home directory."
case "$INSTALL_DIR_CANON" in
    /tmp|/var/tmp|/var|/usr|/etc|/opt|/home|/root|/mnt|/media|/dev|/proc|/sys)
        fail "INSTALL_DIR points at a shared system directory."
        ;;
esac

BACKEND_DIR="$INSTALL_DIR_CANON/backend"
FRONTEND_DIR="$INSTALL_DIR_CANON/frontend"
BACKEND_ENV="$BACKEND_DIR/.env"
FRONTEND_ENV="$FRONTEND_DIR/.env.production"
BACKEND_CERT="$BACKEND_DIR/keys/localhost+2.pem"
BACKEND_KEY="$BACKEND_DIR/keys/localhost+2-key.pem"
FRONTEND_CERT="$FRONTEND_DIR/keys/localhost+2.pem"
FRONTEND_KEY="$FRONTEND_DIR/keys/localhost+2-key.pem"
ROOT_CA_COPY="$INSTALL_DIR_CANON/certificates/rootCA.pem"
MIGRATION_DIR="$BACKEND_DIR/database/migrations"

for directory in "$BACKEND_DIR" "$FRONTEND_DIR"; do
    [[ -d "$directory" && ! -L "$directory" ]] || fail "Required application directory is missing or symlinked: $directory"
    owner="$(stat -c '%u' -- "$directory")" || fail "Could not inspect application directory ownership."
    [[ "$owner" == "$EUID" ]] || fail "Application directory '$directory' is not owned by the current user."
    mounted_targets="$(findmnt --submounts --noheadings --raw --output TARGET --target "$directory")" ||
        fail "Could not inspect mounted filesystems inside $directory."
    while IFS= read -r mounted_target; do
        [[ -n "$mounted_target" ]] || continue
        if [[ "$mounted_target" == "$directory" || "$mounted_target" == "$directory/"* ]]; then
            fail "A filesystem is mounted at or below $directory ($mounted_target). Unmount it before updating."
        fi
    done <<< "$mounted_targets"
done

for required_file in "$BACKEND_ENV" "$FRONTEND_ENV" "$BACKEND_CERT" "$BACKEND_KEY" "$FRONTEND_CERT" "$FRONTEND_KEY" "$ROOT_CA_COPY"; do
    [[ -f "$required_file" && ! -L "$required_file" && -s "$required_file" ]] || fail "Required configuration or TLS file is missing, empty, or symlinked: $required_file"
done
for private_file in "$BACKEND_ENV" "$FRONTEND_ENV" "$BACKEND_KEY" "$FRONTEND_KEY"; do
    private_mode="$(stat -c '%a' -- "$private_file")" || fail "Could not inspect permissions on a private installation file."
    (( (8#$private_mode & 077) == 0 )) || fail "Private installation file '$private_file' is accessible to group or other users. Restrict its permissions before updating."
done

[[ -d "$MIGRATION_DIR" && ! -L "$MIGRATION_DIR" ]] || fail "Backend database/migrations directory is missing or symlinked."
[[ -f "$SERVICE_FILE" && ! -L "$SERVICE_FILE" ]] || fail "The dedicated systemd service file $SERVICE_FILE is missing or symlinked."
[[ -d /run/systemd/system ]] || fail "systemd is not running on this machine."

validate_repository "$BACKEND_DIR" backend "$BACKEND_REPO_URL" "$BACKEND_REPO_HTTPS"
BACKEND_BRANCH="$REPOSITORY_BRANCH"
BACKEND_UPSTREAM="$REPOSITORY_UPSTREAM"
BACKEND_COMMIT_BEFORE="$REPOSITORY_COMMIT"
assert_install_files_untracked "$BACKEND_DIR" "$BACKEND_COMMIT_BEFORE" backend .env keys/
git -C "$BACKEND_DIR" cat-file -e "$BACKEND_COMMIT_BEFORE:database/migrations/$INITIAL_MIGRATION" 2>/dev/null ||
    fail "The installed backend commit is missing $INITIAL_MIGRATION."
INITIAL_MIGRATION_SHA256="$(git -C "$BACKEND_DIR" show "$BACKEND_COMMIT_BEFORE:database/migrations/$INITIAL_MIGRATION" | sha256sum | awk '{print $1}')" ||
    fail "Could not checksum the installed initial migration."

validate_repository "$FRONTEND_DIR" frontend "$FRONTEND_REPO_URL" "$FRONTEND_REPO_HTTPS"
FRONTEND_BRANCH="$REPOSITORY_BRANCH"
FRONTEND_UPSTREAM="$REPOSITORY_UPSTREAM"
FRONTEND_COMMIT_BEFORE="$REPOSITORY_COMMIT"
assert_install_files_untracked "$FRONTEND_DIR" "$FRONTEND_COMMIT_BEFORE" frontend .env.production keys/ dist/

DB_NAME="$(read_dotenv_value "$BACKEND_ENV" POSTGRES_DB_NAME)"
DB_USER="$(read_dotenv_value "$BACKEND_ENV" POSTGRES_DB_USER)"
DB_PASSWORD="$(read_dotenv_value "$BACKEND_ENV" POSTGRES_PASSWORD)"
export -n DB_PASSWORD
DB_HOST="$(read_dotenv_value "$BACKEND_ENV" POSTGRES_HOSTNAME)"
DB_PORT="$(read_dotenv_value "$BACKEND_ENV" POSTGRES_DB_PORT)"
DB_PORT="${DB_PORT:-5432}"
export -n DB_NAME DB_USER DB_HOST DB_PORT DB_PASSWORD

[[ "$DB_NAME" =~ ^[A-Za-z_][A-Za-z0-9_]{0,62}$ ]] || fail "backend/.env has a missing or invalid POSTGRES_DB_NAME."
case "$DB_NAME" in
    postgres|template0|template1) fail "Refusing to update a PostgreSQL system database." ;;
esac
[[ "$DB_USER" =~ ^[A-Za-z_][A-Za-z0-9_]{0,62}$ ]] || fail "backend/.env has a missing or invalid POSTGRES_DB_USER."
[[ "$DB_USER" != postgres ]] || fail "Refusing to use the PostgreSQL administrator role for application migrations."
[[ -n "$DB_PASSWORD" ]] || fail "backend/.env has no POSTGRES_PASSWORD."
[[ "$DB_HOST" =~ ^[A-Za-z0-9.:-]+$ ]] || fail "backend/.env has a missing or invalid POSTGRES_HOSTNAME."
[[ "$DB_PORT" =~ ^[1-9][0-9]{0,4}$ ]] && ((10#$DB_PORT <= 65535)) || fail "backend/.env has an invalid POSTGRES_DB_PORT."

for required_key in POSTGRES_DB_NAME POSTGRES_DB_USER POSTGRES_PASSWORD POSTGRES_HOSTNAME POSTGRES_DB_PORT JWT_KEY JWT_REFRESH_KEY JWT_EXPIRES_IN JWT_REFRESH_EXPIRES_IN FRONTEND_URL; do
    [[ -n "$(read_dotenv_value "$BACKEND_ENV" "$required_key")" ]] || fail "Required backend environment variable '$required_key' is missing or empty."
done
load_env_keys "$BACKEND_ENV"
load_env_keys "$FRONTEND_ENV"
for required_key in VITE_BACKEND_URL VITE_VAULT_UNLOCK_TIMEOUT_MS; do
    [[ -n "${FRONTEND_ENV_KEYS[$required_key]:-}" ]] || fail "Required frontend environment variable '$required_key' is missing from frontend/.env.production."
done

if [[ -n "$(read_dotenv_value "$BACKEND_ENV" PORT)" ]]; then
    APP_PORT="$(read_dotenv_value "$BACKEND_ENV" PORT)"
fi
[[ "$APP_PORT" =~ ^[1-9][0-9]{0,4}$ ]] && ((10#$APP_PORT <= 65535)) || fail "backend/.env has an invalid PORT."

grep -Fqx -- 'Description=Node Vault Password Manager' "$SERVICE_FILE" || fail "The systemd unit is not the expected Node Vault service."
UNIT_WORK_DIR="$(strip_systemd_quotes "$(read_unit_value WorkingDirectory)")"
UNIT_ENV_FILE="$(strip_systemd_quotes "$(read_unit_value EnvironmentFile)")"
UNIT_EXEC_START="$(strip_systemd_quotes "$(read_unit_value ExecStart)")"
UNIT_USER="$(strip_systemd_quotes "$(read_unit_value User)")"
[[ "$UNIT_WORK_DIR" == "$BACKEND_DIR" ]] ||
    fail "The systemd unit does not point to this installation's backend directory."
case "$UNIT_ENV_FILE" in
    "$BACKEND_ENV")
        ;;
    "$SYSTEM_ENV_FILE")
        sudo -v || fail "Administrator authentication failed while inspecting the protected service environment file."
        sudo test -f "$SYSTEM_ENV_FILE" && ! sudo test -L "$SYSTEM_ENV_FILE" ||
            fail "The protected systemd environment file is missing or symlinked."
        SYSTEM_ENV_OWNER="$(sudo stat -c '%u' -- "$SYSTEM_ENV_FILE")" || fail "Could not inspect systemd environment file ownership."
        SYSTEM_ENV_MODE="$(sudo stat -c '%a' -- "$SYSTEM_ENV_FILE")" || fail "Could not inspect systemd environment file permissions."
        [[ "$SYSTEM_ENV_OWNER" == 0 && "$SYSTEM_ENV_MODE" == 600 ]] ||
            fail "The protected systemd environment file must be root-owned with mode 600."
        BACKEND_ENV_SHA256="$(sha256sum -- "$BACKEND_ENV" | awk '{print $1}')" || fail "Could not checksum backend/.env."
        SYSTEM_ENV_SHA256="$(sudo sha256sum -- "$SYSTEM_ENV_FILE" | awk '{print $1}')" || fail "Could not checksum the protected systemd environment file."
        [[ "$BACKEND_ENV_SHA256" == "$SYSTEM_ENV_SHA256" ]] ||
            fail "The protected systemd environment copy differs from backend/.env. Reconcile them manually before updating."
        ;;
    *)
        fail "The systemd unit points to an unexpected environment file."
        ;;
esac
[[ "$UNIT_USER" == "$(id -un)" ]] || fail "The systemd service runs as a different user; refusing to update this installation."
IFS=' ' read -r NODE_BIN SERVER_ENTRY _ <<< "$UNIT_EXEC_START"
[[ "$NODE_BIN" == /* && "$SERVER_ENTRY" == server.js ]] || fail "The systemd ExecStart is not the installer's expected absolute Node server.js command."
[[ -x "$NODE_BIN" ]] || fail "The Node.js executable configured in systemd is unavailable."
NODE_BIN="$(realpath -e -- "$NODE_BIN")" || fail "Could not canonicalize the Node.js executable configured in systemd."
NODE_VERSION="$("$NODE_BIN" --version)" || fail "The Node.js executable configured in systemd cannot run."
[[ "$NODE_VERSION" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || fail "The service Node.js executable returned an unexpected version string."
NVM_DIR_INPUT="${NVM_DIR:-$HOME/.nvm}"
UNIT_NVM_BIN="$(awk -F '"' '$2 ~ /^NODE_VAULT_NVM_BIN=/ { sub(/^NODE_VAULT_NVM_BIN=/, "", $2); print $2; exit }' "$SERVICE_FILE")"
NODE_BIN_DIR="${UNIT_NVM_BIN:-$NVM_DIR_INPUT/versions/node/$NODE_VERSION/bin}"
[[ "$NODE_BIN_DIR" == */versions/node/"$NODE_VERSION"/bin ]] ||
    fail "The service's nvm tool directory does not match Node.js $NODE_VERSION."
NODE_TOOL_BIN="$NODE_BIN_DIR/node"
NPM_BIN="$NODE_BIN_DIR/npm"
[[ -x "$NODE_TOOL_BIN" && -x "$NPM_BIN" ]] ||
    fail "Node.js $NODE_VERSION is available to systemd, but its matching nvm node/npm tools are missing from $NODE_BIN_DIR."
[[ "$("$NODE_TOOL_BIN" --version)" == "$NODE_VERSION" ]] ||
    fail "The nvm Node.js tools do not match the runtime used by node-vault.service."
export PATH="$NODE_BIN_DIR:$PATH"

sudo -v || fail "Administrator authentication failed."
UNIT_FRAGMENT="$(sudo systemctl show -p FragmentPath --value "$SERVICE_NAME")" || fail "Could not inspect the registered Node Vault service."
[[ "$UNIT_FRAGMENT" == "$SERVICE_FILE" ]] || fail "systemd does not register Node Vault from the installer-managed service file."
UNIT_DROP_INS="$(sudo systemctl show -p DropInPaths --value "$SERVICE_NAME")" || fail "Could not inspect Node Vault systemd drop-ins."
IFS=' ' read -r -a UNIT_DROP_IN_PATHS <<< "$UNIT_DROP_INS"
for drop_in_path in "${UNIT_DROP_IN_PATHS[@]}"; do
    case "$drop_in_path" in
        /usr/lib/systemd/system/service.d/10-timeout-abort.conf)
            log "Allowing Fedora's packaged global service timeout drop-in: $drop_in_path"
            ;;
        *)
            fail "Node Vault has a nonstandard systemd drop-in ($drop_in_path). Review it before updating."
            ;;
    esac
done

sudo systemctl is-active --quiet "$POSTGRES_SERVICE" || fail "PostgreSQL service $POSTGRES_SERVICE is not active."
pg_isready -q -h "$DB_HOST" -p "$DB_PORT" -d "$DB_NAME" -U "$DB_USER" || fail "PostgreSQL is not accepting connections for the configured database."
DB_CONNECT_RESULT="$(db_psql -qAt -F '|' -c "SELECT current_database(), current_user, pg_get_userbyid(datdba) FROM pg_database WHERE datname = current_database();")" ||
    fail "Could not connect to the configured PostgreSQL database with backend/.env credentials."
[[ "$DB_CONNECT_RESULT" == "$DB_NAME|$DB_USER|$DB_USER" ]] || fail "The configured PostgreSQL database is not owned by the database role in backend/.env."
DATABASE_CONNECTIVITY_RESULT="verified before update"
TRACKING_EXISTS_BEFORE="$(db_psql -qAt -c "SELECT to_regclass('public.schema_migrations') IS NOT NULL;")" ||
    fail "Could not inspect database migration history."
if [[ "$TRACKING_EXISTS_BEFORE" != t ]]; then
    CURRENT_SQL_MIGRATIONS=()
    while IFS= read -r migration_path; do
        [[ "$migration_path" == *.sql ]] && CURRENT_SQL_MIGRATIONS+=("$migration_path")
    done < <(git -C "$BACKEND_DIR" ls-tree -r --name-only "$BACKEND_COMMIT_BEFORE" -- database/migrations)
    ((${#CURRENT_SQL_MIGRATIONS[@]} == 1)) &&
        [[ "${CURRENT_SQL_MIGRATIONS[0]}" == "database/migrations/$INITIAL_MIGRATION" ]] ||
        fail "The installed database has no schema_migrations table, but the backend commit contains more than the known initial migration. Manual migration history is required."
fi

if sudo systemctl is-enabled --quiet "$SERVICE_NAME"; then
    AUTOSTART_RESULT="enabled"
else
    SERVICE_ENABLE_STATE="$(sudo systemctl is-enabled "$SERVICE_NAME" 2>/dev/null || true)"
    case "$SERVICE_ENABLE_STATE" in
        disabled|static|indirect|generated|transient) AUTOSTART_RESULT="$SERVICE_ENABLE_STATE" ;;
        *) fail "Could not determine whether Node Vault is enabled at startup." ;;
    esac
fi

log "Fetching backend and frontend upstreams..."
git -c core.hooksPath=/dev/null -C "$BACKEND_DIR" fetch --no-tags origin || fail "Could not fetch the backend upstream."
git -c core.hooksPath=/dev/null -C "$FRONTEND_DIR" fetch --no-tags origin || fail "Could not fetch the frontend upstream."
BACKEND_COMMIT_TARGET="$(git -C "$BACKEND_DIR" rev-parse "$BACKEND_UPSTREAM")" || fail "Could not resolve the backend upstream commit."
FRONTEND_COMMIT_TARGET="$(git -C "$FRONTEND_DIR" rev-parse "$FRONTEND_UPSTREAM")" || fail "Could not resolve the frontend upstream commit."
assert_install_files_untracked "$BACKEND_DIR" "$BACKEND_COMMIT_TARGET" backend .env keys/
assert_install_files_untracked "$FRONTEND_DIR" "$FRONTEND_COMMIT_TARGET" frontend .env.production keys/ dist/
git -C "$BACKEND_DIR" merge-base --is-ancestor "$BACKEND_COMMIT_BEFORE" "$BACKEND_COMMIT_TARGET" ||
    fail "Backend upstream is not a fast-forward from the installed commit. Resolve the branch divergence manually."
git -C "$FRONTEND_DIR" merge-base --is-ancestor "$FRONTEND_COMMIT_BEFORE" "$FRONTEND_COMMIT_TARGET" ||
    fail "Frontend upstream is not a fast-forward from the installed commit. Resolve the branch divergence manually."

git -C "$BACKEND_DIR" cat-file -e "$BACKEND_COMMIT_TARGET:package-lock.json" 2>/dev/null || fail "The fetched backend commit has no package-lock.json."
git -C "$FRONTEND_DIR" cat-file -e "$FRONTEND_COMMIT_TARGET:package-lock.json" 2>/dev/null || fail "The fetched frontend commit has no package-lock.json."
git -C "$BACKEND_DIR" cat-file -e "$BACKEND_COMMIT_TARGET:database/migrations/$INITIAL_MIGRATION" 2>/dev/null ||
    fail "The fetched backend release is missing the initial migration file."
UPSTREAM_INITIAL_SHA="$(git -C "$BACKEND_DIR" show "$BACKEND_COMMIT_TARGET:database/migrations/$INITIAL_MIGRATION" | sha256sum | awk '{print $1}')" ||
    fail "Could not verify the fetched initial migration checksum."
[[ "$UPSTREAM_INITIAL_SHA" == "$INITIAL_MIGRATION_SHA256" ]] ||
    fail "The fetched release changed 001_initial_schema.sql. Manual schema review is required before updating."

check_backend_references "$BACKEND_COMMIT_TARGET"
check_frontend_references "$FRONTEND_COMMIT_TARGET"
check_commit_node_version

log "Checking service state..."
SERVICE_ACTIVE_BEFORE=false
if sudo systemctl is-active --quiet "$SERVICE_NAME"; then
    SERVICE_ACTIVE_BEFORE=true
else
    SERVICE_PREVIOUS_STATE="$(sudo systemctl show -p ActiveState --value "$SERVICE_NAME")" || fail "Could not inspect Node Vault service state."
    case "$SERVICE_PREVIOUS_STATE" in
        inactive|failed) SERVICE_ACTIVE_BEFORE=false ;;
        *) fail "Node Vault is in state '${SERVICE_PREVIOUS_STATE:-unknown}'; refusing to update while its state is unclear." ;;
    esac
fi

BACKUP_ROOT="$HOME_CANON/node-vault-backups"
[[ ! -L "$BACKUP_ROOT" ]] || fail "The update backup directory is a symlink."
BACKUP_ROOT_CANON="$(realpath -m -- "$BACKUP_ROOT")" || fail "Could not canonicalize the backup directory."
if [[ "$BACKUP_ROOT_CANON" == "$INSTALL_DIR_CANON" || "$BACKUP_ROOT_CANON" == "$INSTALL_DIR_CANON/"* ]]; then
    fail "The update backup directory would be inside INSTALL_DIR."
fi
if [[ -e "$BACKUP_ROOT_CANON" && ! -d "$BACKUP_ROOT_CANON" ]]; then
    fail "The update backup path exists but is not a directory."
fi

umask 077
mkdir -p -- "$BACKUP_ROOT_CANON" || fail "Could not create the update backup root."
chmod 0700 -- "$BACKUP_ROOT_CANON" || fail "Could not secure the update backup root."
BACKUP_STAMP="$(date +%Y%m%d-%H%M%S)"
BACKUP_DIR="$BACKUP_ROOT_CANON/update-$BACKUP_STAMP"
backup_suffix=0
while [[ -e "$BACKUP_DIR" || -L "$BACKUP_DIR" ]]; do
    backup_suffix=$((backup_suffix + 1))
    BACKUP_DIR="$BACKUP_ROOT_CANON/update-$BACKUP_STAMP-$backup_suffix"
done
mkdir -m 0700 -- "$BACKUP_DIR" || fail "Could not create the timestamped update backup."
BACKUP_RESULT="created; database dump in progress"

log "Backing up PostgreSQL database $DB_NAME..."
DATABASE_DUMP="$BACKUP_DIR/database.dump"
if ! PGPASSWORD="$DB_PASSWORD" pg_dump -h "$DB_HOST" -p "$DB_PORT" -U "$DB_USER" --format=custom --dbname="$DB_NAME" > "$DATABASE_DUMP"; then
    fail "The mandatory PostgreSQL backup failed. No source, dependency, or database changes were made."
fi
[[ -s "$DATABASE_DUMP" ]] || fail "The PostgreSQL backup is empty. No update changes were made."
if ! pg_restore --list "$DATABASE_DUMP" >/dev/null 2>&1; then
    fail "The PostgreSQL backup could not be verified. No update changes were made."
fi
chmod 0600 -- "$DATABASE_DUMP" || fail "Could not secure the PostgreSQL backup."

backup_file "$BACKEND_ENV" backend/.env
backup_file "$FRONTEND_ENV" frontend/.env.production
backup_file "$BACKEND_CERT" backend/keys/localhost+2.pem
backup_file "$BACKEND_KEY" backend/keys/localhost+2-key.pem
backup_file "$FRONTEND_CERT" frontend/keys/localhost+2.pem
backup_file "$FRONTEND_KEY" frontend/keys/localhost+2-key.pem
backup_file "$ROOT_CA_COPY" certificates/rootCA.pem
backup_system_environment_file

install -d -m 0700 -- "$BACKUP_DIR/systemd" || fail "Could not create the systemd backup directory."
install -m 0600 -- "$SERVICE_FILE" "$BACKUP_DIR/systemd/node-vault.service" || fail "Could not back up the Node Vault systemd service."
cat > "$BACKUP_DIR/manifest.txt" <<EOF
Node Vault update backup
Created: $(date --iso-8601=seconds)
Installation directory: $INSTALL_DIR_CANON
Database: $DB_NAME
Backend previous commit: $BACKEND_COMMIT_BEFORE
Backend target commit: $BACKEND_COMMIT_TARGET
Frontend previous commit: $FRONTEND_COMMIT_BEFORE
Frontend target commit: $FRONTEND_COMMIT_TARGET
EOF
chmod 0600 -- "$BACKUP_DIR/manifest.txt" || fail "Could not secure the update backup manifest."
BACKUP_RESULT="complete and verified"

TEMP_DIR="$(mktemp -d "$BACKUP_DIR/work.XXXXXX")" || fail "Could not create a protected update work directory."
chmod 0700 -- "$TEMP_DIR" || fail "Could not secure the update work directory."

log "Stopping Node Vault gracefully..."
SERVICE_STOPPED_BY_UPDATE=true
if [[ "$SERVICE_ACTIVE_BEFORE" == true ]]; then
    sudo systemctl stop "$SERVICE_NAME" || fail "Could not stop Node Vault gracefully. No repositories were changed."
fi
SERVICE_STATE_AFTER_STOP="$(sudo systemctl show -p ActiveState --value "$SERVICE_NAME")" || fail "Could not verify the Node Vault service stopped."
case "$SERVICE_STATE_AFTER_STOP" in
    inactive|failed) ;;
    *) fail "Node Vault did not stop cleanly (state: ${SERVICE_STATE_AFTER_STOP:-unknown})." ;;
esac
SERVICE_RESULT="stopped for update"

if [[ "$BACKEND_COMMIT_TARGET" != "$BACKEND_COMMIT_BEFORE" ]]; then
    log "Fast-forwarding backend to $BACKEND_COMMIT_TARGET..."
    git -c core.hooksPath=/dev/null -C "$BACKEND_DIR" merge --ff-only "$BACKEND_COMMIT_TARGET" || fail "Backend fast-forward failed."
fi
BACKEND_RESULT="$BACKEND_COMMIT_BEFORE -> $BACKEND_COMMIT_TARGET"

if [[ "$FRONTEND_COMMIT_TARGET" != "$FRONTEND_COMMIT_BEFORE" ]]; then
    log "Fast-forwarding frontend to $FRONTEND_COMMIT_TARGET..."
    git -c core.hooksPath=/dev/null -C "$FRONTEND_DIR" merge --ff-only "$FRONTEND_COMMIT_TARGET" || fail "Frontend fast-forward failed."
fi
FRONTEND_RESULT="$FRONTEND_COMMIT_BEFORE -> $FRONTEND_COMMIT_TARGET"

[[ "$(git -C "$BACKEND_DIR" rev-parse HEAD)" == "$BACKEND_COMMIT_TARGET" ]] || fail "Backend did not reach the fetched target commit."
[[ "$(git -C "$FRONTEND_DIR" rev-parse HEAD)" == "$FRONTEND_COMMIT_TARGET" ]] || fail "Frontend did not reach the fetched target commit."

MIGRATION_DIR="$BACKEND_DIR/database/migrations"
log "Installing backend dependencies from package-lock.json..."
if ! run_project_command backend "$BACKEND_DIR" run_npm ci; then
    BACKEND_NPM_RESULT="failed"
    fail "Backend npm ci failed."
fi
BACKEND_NPM_RESULT="completed"

log "Installing frontend dependencies from package-lock.json..."
if ! run_project_command frontend "$FRONTEND_DIR" run_npm ci; then
    FRONTEND_NPM_RESULT="failed"
    fail "Frontend npm ci failed."
fi
FRONTEND_NPM_RESULT="completed"

log "Building the frontend..."
if ! run_project_command frontend "$FRONTEND_DIR" run_npm run build; then
    BUILD_RESULT="failed"
    fail "Frontend production build failed."
fi
[[ -s "$FRONTEND_DIR/dist/index.html" ]] || {
    BUILD_RESULT="failed; dist/index.html is missing"
    fail "Frontend production build did not create dist/index.html."
}
BUILD_RESULT="completed; frontend/dist/index.html verified"

log "Applying verified, forward-only database migrations..."
MIGRATION_RESULT="checking migration history"
apply_database_migrations

BACKEND_POST_BUILD_STATUS="$(git -C "$BACKEND_DIR" status --porcelain --untracked-files=all)" || fail "Could not verify backend Git status after npm ci."
FRONTEND_POST_BUILD_STATUS="$(git -C "$FRONTEND_DIR" status --porcelain --untracked-files=all)" || fail "Could not verify frontend Git status after build."
[[ -z "$BACKEND_POST_BUILD_STATUS" ]] || fail "Backend update/build modified tracked or untracked Git files. Review the repository before proceeding."
[[ -z "$FRONTEND_POST_BUILD_STATUS" ]] || fail "Frontend update/build modified tracked or untracked Git files. Review the repository before proceeding."

log "Starting and checking Node Vault..."
if ! sudo systemctl start "$SERVICE_NAME"; then
    SERVICE_RESULT="failed to start updated service"
    capture_service_diagnostics
    fail "The updated Node Vault service did not start."
fi
if ! SERVICE_ACTIVE_AFTER="$(sudo systemctl is-active "$SERVICE_NAME")"; then
    capture_service_diagnostics
    fail "Could not read updated service state."
fi
[[ "$SERVICE_ACTIVE_AFTER" == active ]] || fail "The updated Node Vault service is not active."
SERVICE_RESULT="active"

if ! db_psql -qAt -c 'SELECT 1;' >/dev/null; then
    DATABASE_CONNECTIVITY_RESULT="failed after update"
    fail "PostgreSQL connectivity check failed after the update."
fi
DATABASE_CONNECTIVITY_RESULT="verified after update"
if ! wait_for_health; then
    HEALTH_RESULT="failed; systemd status and journal saved in the run log"
    capture_service_diagnostics
    fail "Node Vault did not pass its HTTPS health check after the update."
fi
HEALTH_RESULT="passed at https://localhost:$APP_PORT/test"

BACKEND_COMMIT_TARGET="$(git -C "$BACKEND_DIR" rev-parse HEAD)"
FRONTEND_COMMIT_TARGET="$(git -C "$FRONTEND_DIR" rev-parse HEAD)"
SERVICE_STOPPED_BY_UPDATE=false
UPDATE_FINISHED=true
log "Node Vault update completed successfully."
print_report
