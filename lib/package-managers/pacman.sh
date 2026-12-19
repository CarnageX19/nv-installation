install_system_dependencies() {
    sudo pacman -Syu --needed --noconfirm \
        ca-certificates \
        curl \
        git \
        base-devel \
        iproute2 \
        postgresql \
        nss
}

initialize_postgresql() {
    local data_dir="/var/lib/postgres/data"

    # Arch installs PostgreSQL without an initialized cluster. Never initialize
    # over an existing directory whose contents are not a PostgreSQL cluster.
    if [[ ! -s "$data_dir/PG_VERSION" ]]; then
        if sudo test -d "$data_dir" &&
            [[ -n "$(sudo find "$data_dir" -mindepth 1 -maxdepth 1 -print -quit)" ]]; then
            fail "$data_dir contains files but no PostgreSQL cluster marker; inspect it before continuing."
        fi

        sudo -u postgres initdb \
            -D "$data_dir" \
            --auth-local=peer \
            --auth-host=scram-sha-256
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
