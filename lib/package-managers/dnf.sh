install_system_dependencies() {
    sudo dnf install -y \
        ca-certificates \
        curl \
        git \
        gcc \
        gcc-c++ \
        make \
        iproute \
        postgresql \
        postgresql-server \
        nss-tools
}

initialize_postgresql() {
    local data_dir="/var/lib/pgsql/data"
    local hba_file="$data_dir/pg_hba.conf"
    local ident_rule='^[[:space:]]*host[[:space:]]+all[[:space:]]+all[[:space:]]+127\.0\.0\.1/32[[:space:]]+ident([[:space:]]*(#.*)?)$'

    # PGDATA is normally postgres-owned with mode 0700, so inspect its marker
    # through sudo. Never attempt initdb over a non-empty partial/unknown dir.
    if sudo test -s "$data_dir/PG_VERSION"; then
        log "Existing PostgreSQL cluster detected at $data_dir; preserving it."
    else
        if sudo test -d "$data_dir"; then
            local existing_data_entry=""
            existing_data_entry="$(sudo find "$data_dir" -mindepth 1 -maxdepth 1 -print -quit)" ||
                fail "Could not inspect PostgreSQL data directory $data_dir."
            [[ -z "$existing_data_entry" ]] ||
                fail "PostgreSQL data directory $data_dir is non-empty but has no readable PG_VERSION marker. Refusing to run initdb over a partial or unknown cluster; inspect it before continuing."
        fi

        command -v postgresql-setup >/dev/null 2>&1 ||
            fail "postgresql-setup was not installed; cannot initialize PostgreSQL."
        log "Initializing a new PostgreSQL cluster at $data_dir..."
        sudo env PGSETUP_INITDB_OPTIONS='--auth-host=scram-sha-256' \
            postgresql-setup --initdb
    fi

    sudo test -f "$hba_file" ||
        fail "PostgreSQL host authentication config was not found at the expected Fedora path: $hba_file"

    # Fedora's default host rule may use ident, which cannot authenticate the
    # generated password-only Node Vault role. Change only the exact default
    # IPv4 loopback rule; preserve a copy before editing any existing cluster.
    if sudo grep -Eq "$ident_rule" "$hba_file"; then
        local backup_file="$hba_file.node-vault-backup-$(date +%Y%m%d-%H%M%S)-$$"
        sudo cp -a -- "$hba_file" "$backup_file" ||
            fail "Could not back up PostgreSQL host authentication config before updating its loopback rule."

        sudo sed -i -E \
            '/^[[:space:]]*host[[:space:]]+all[[:space:]]+all[[:space:]]+127\.0\.0\.1\/32[[:space:]]+ident([[:space:]]*(#.*)?)$/ s/^([[:space:]]*host[[:space:]]+all[[:space:]]+all[[:space:]]+127\.0\.0\.1\/32[[:space:]]+)ident([[:space:]]*(#.*)?)$/\1scram-sha-256\2/' \
            "$hba_file" || fail "Could not configure PostgreSQL password authentication for Node Vault on loopback."
        sudo chown --reference="$backup_file" "$hba_file" ||
            fail "Could not preserve PostgreSQL host authentication config ownership."
        sudo chmod --reference="$backup_file" "$hba_file" ||
            fail "Could not preserve PostgreSQL host authentication config permissions."

        if sudo grep -Eq "$ident_rule" "$hba_file"; then
            fail "The default PostgreSQL ident loopback rule remains after the attempted update."
        fi

        log "Changed PostgreSQL's exact default 127.0.0.1 ident rule to SCRAM password authentication. Previous config: $backup_file"
    fi
}

start_postgresql() {
    if command -v systemctl >/dev/null 2>&1; then
        sudo systemctl enable --now postgresql
    elif command -v service >/dev/null 2>&1; then
        sudo service postgresql start
    else
        fail "Neither systemctl nor service is available to start PostgreSQL."
    fi
}
