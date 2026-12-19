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
    # The distro package uses /var/lib/pgsql/data. Preserve an existing cluster.
    if [[ ! -s /var/lib/pgsql/data/PG_VERSION ]]; then
        command -v postgresql-setup >/dev/null 2>&1 ||
            fail "postgresql-setup was not installed; cannot initialize PostgreSQL."
        sudo postgresql-setup --initdb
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
