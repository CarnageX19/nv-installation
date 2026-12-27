load_repository_config() {
    local script_dir="$1"
    local config_file="$script_dir/repositories.conf"

    BACKEND_REPO_URL='https://github.com/CarnageX19/password-manager-backend.git'
    BACKEND_REPO_HTTPS='https://github.com/CarnageX19/password-manager-backend.git'
    FRONTEND_REPO_URL='https://github.com/CarnageX19/password-manager-plus.git'
    FRONTEND_REPO_HTTPS='https://github.com/CarnageX19/password-manager-plus.git'

    if [[ -e "$config_file" || -L "$config_file" ]]; then
        [[ -f "$config_file" && ! -L "$config_file" && -r "$config_file" ]] ||
            fail "$config_file must be a readable regular file, not a symlink."
        # This is a trusted local Bash config file; keep it to quoted assignments.
        # shellcheck disable=SC1090
        source "$config_file"
    fi

    [[ -n "$BACKEND_REPO_URL" && -n "$BACKEND_REPO_HTTPS" ]] ||
        fail "Both backend repository URLs must be set in repositories.conf."
    [[ -n "$FRONTEND_REPO_URL" && -n "$FRONTEND_REPO_HTTPS" ]] ||
        fail "Both frontend repository URLs must be set in repositories.conf."
}
