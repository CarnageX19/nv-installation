detect_package_manager() {
    # /etc/os-release uses ID for the distro and ID_LIKE for compatible
    # distro families. Prefer known distro IDs, then use ID_LIKE as a fallback.
    source /etc/os-release

    case "${ID:-}" in
        debian|ubuntu|linuxmint|pop)
            PACKAGE_MANAGER="apt"
            ;;
        fedora|rhel|centos|rocky|almalinux)
            PACKAGE_MANAGER="dnf"
            ;;
        arch|manjaro|endeavouros)
            PACKAGE_MANAGER="pacman"
            ;;
        *)
            PACKAGE_MANAGER=""
            for distro_family in ${ID_LIKE:-}; do
                case "$distro_family" in
                    debian|ubuntu)
                        PACKAGE_MANAGER="apt"
                        break
                        ;;
                    fedora|rhel|centos)
                        PACKAGE_MANAGER="dnf"
                        break
                        ;;
                    arch)
                        PACKAGE_MANAGER="pacman"
                        break
                        ;;
                esac
            done
            ;;
    esac

    [[ -n "$PACKAGE_MANAGER" ]] || fail "Unsupported distribution: ${PRETTY_NAME:-${ID:-unknown}}"

    case "$PACKAGE_MANAGER" in
        apt) command -v apt-get >/dev/null 2>&1 || fail "APT was selected but apt-get is unavailable." ;;
        dnf) command -v dnf >/dev/null 2>&1 || fail "DNF was selected but dnf is unavailable." ;;
        pacman) command -v pacman >/dev/null 2>&1 || fail "pacman was selected but pacman is unavailable." ;;
    esac
}
