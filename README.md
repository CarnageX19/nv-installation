# Node Vault installer

This repository contains the Linux bootstrap installer for Node Vault. It is a Bash project that separates distribution-specific package and PostgreSQL setup from the shared application provisioning flow.

## Initial support targets

| Package manager | Distribution IDs targeted | PostgreSQL setup |
| --- | --- | --- |
| APT | Debian, Ubuntu, Linux Mint, Pop!_OS | Debian-family packages create the default cluster; the installer enables and starts `postgresql`. |
| DNF | Fedora, RHEL, CentOS Stream, Rocky Linux, AlmaLinux | Initializes `/var/lib/pgsql/data` with `postgresql-setup --initdb` if no cluster exists, then enables and starts `postgresql`. [PostgreSQL Red Hat instructions](https://www.postgresql.org/download/linux/redhat/) |
| pacman | Arch Linux, Manjaro, EndeavourOS | Initializes `/var/lib/postgres/data` with local peer and TCP SCRAM authentication if no cluster exists, then enables and starts `postgresql`. [ArchWiki PostgreSQL instructions](https://wiki.archlinux.org/title/PostgreSQL) |

The installer also uses `ID_LIKE` when it encounters an unlisted derivative. That is a best-effort compatibility fallback; it does not mean that every derivative has been validated. openSUSE and Alpine are not implemented yet. PostgreSQL installations from third-party repositories, such as PGDG packages with versioned service names, are outside the current target.

## Run

Run as a normal user with `sudo` access:

```bash
bash install.sh
```

The installer installs operating-system packages, starts PostgreSQL, installs mkcert and nvm, clones both application repositories, provisions the database, applies the initial migration, writes application environment files, installs npm dependencies, builds the frontend, creates local HTTPS certificates, and configures the backend as a systemd service.

The installer uses these hardcoded SSH repository defaults:

- Backend: `git@github.com:CarnageX19/password-manager-backend.git`
- Frontend: `git@github.com:CarnageX19/password-manager-plus.git`

Git SSH authentication must already be configured for the installing user. When the repositories become public and the installer is intended for users without GitHub SSH keys, switch these defaults to their HTTPS clone URLs.

Override them for a fork or another source:

```bash
BACKEND_REPO=https://github.com/you/backend.git \
FRONTEND_REPO=https://github.com/you/frontend.git \
bash install.sh
```

Other optional settings are `INSTALL_DIR`, `DB_NAME`, `DB_USER`, `NVM_DIR`, and `NVM_VERSION`. Database names and users are restricted to safe PostgreSQL identifiers. The installer expects PostgreSQL to listen on its default port, `5432`. Existing `.env` or `.env.production` files cause the installer to stop instead of overwriting configuration. Existing Git checkouts are reused as-is; the installer does not fetch or pull updates.

## Node.js version selection

If both application repositories have `.nvmrc` files, they must declare the same value. The installer uses that version through nvm. If one repository has a `.nvmrc`, it uses that value. If neither has one, it installs the current Node.js LTS as a temporary fallback. Add matching `.nvmrc` files after choosing and validating the Node.js version used by both apps.

## Project layout

```text
install.sh
lib/
  detection.sh
  package-managers/
    apt.sh
    dnf.sh
    pacman.sh
```

Each package-manager adapter provides the same three functions: install system dependencies, initialize PostgreSQL when needed, and start PostgreSQL. The main script handles repository cloning, Node.js, database credentials and migration, secrets, and environment files.

## Important behavior

- The installer must not run as root. It requests administrator privileges through `sudo`.
- It supports x86-64 and ARM64 for the downloaded mkcert binary.
- On Arch-based systems it runs a full `pacman -Syu` upgrade while installing dependencies, avoiding a partial package upgrade.
- The PostgreSQL role password and JWT secrets are generated from 32 random bytes each and stored in the backend environment file. The generated environment files have mode `600`.
- The backend `FRONTEND_URL` is set to the detected LAN IPv4 address on port 8000. The frontend `VITE_BACKEND_URL` remains blank for the later deployment step.
- The installer builds the frontend, generates local TLS certificates, configures and starts the backend service, and checks its HTTPS endpoint. VM validation across the listed distro targets is still required.

## Before claiming distro support

The adapters encode the package names and standard PostgreSQL setup paths for the listed targets, but this workspace has no Linux virtual machines. Test a clean install and a rerun on each distro/version in isolated VMs before describing them as verified. In particular, confirm package availability, PostgreSQL initialization/service behavior, Node.js install, migration success, and environment file permissions.

For resume or portfolio descriptions, state that this is a modular multi-distro installer and list the distributions you have actually tested. Avoid saying "supports all Linux distributions"; distro support depends on package names, service managers, PostgreSQL packaging, and architecture.

## Uninstall

Run `bash uninstall.sh` for the normal uninstall. It backs up the database and installation-specific configuration, removes the Node Vault service and application directory, and preserves the PostgreSQL database and role. Keep the backup's `backend/.env`: it contains the preserved role password and JWT secrets needed to reconnect after reinstalling. To also remove the Node Vault database, run `bash uninstall.sh --purge-data`; the script backs up the database first and asks you to type its exact configured name. PostgreSQL roles with remaining dependencies are left intact.

For non-interactive use, pass `--yes`. A non-interactive purge also requires `--confirm-database` with the exact database name. The uninstaller does not remove PostgreSQL, Node.js/nvm, mkcert, the mkcert CA, or shared system packages.
