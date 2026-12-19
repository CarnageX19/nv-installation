install_system_dependencies() {
    sudo apt-get update
    sudo env DEBIAN_FRONTEND=noninteractive apt-get install -y \
        ca-certificates \
        curl \
        git \
        build-essential \
        iproute2 \
        postgresql \
        postgresql-client \
        libnss3-tools
}

initialize_postgresql() {
    # Debian-family packages create the default cluster during installation.
    :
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
