# Node Vault installer

This repository contains the Linux bootstrap installer for Node Vault. It is a Bash project that separates distribution-specific package and PostgreSQL setup from the shared application provisioning flow.

## Initial support targets

| Package manager | Distribution IDs targeted | PostgreSQL setup |
| --- | --- | --- |
| APT | Debian, Ubuntu, Linux Mint, Pop!_OS | Debian-family packages create the default cluster; the installer enables and starts `postgresql`. |
| DNF | Fedora, RHEL, CentOS Stream, Rocky Linux, AlmaLinux | Checks `/var/lib/pgsql/data/PG_VERSION` with administrator access because PostgreSQL normally restricts the data directory to its service account. It initializes only a missing or empty cluster directory using SCRAM host authentication, then enables and starts `postgresql`. A non-empty directory without a readable version marker is left untouched and reported for manual inspection. If an existing cluster has Fedora's exact default IPv4 loopback `ident` rule, changes only that rule to SCRAM and saves a timestamped copy of `pg_hba.conf`. [PostgreSQL Red Hat instructions](https://www.postgresql.org/download/linux/redhat/) |
| pacman | Arch Linux, Manjaro, EndeavourOS | Initializes `/var/lib/postgres/data` with local peer and TCP SCRAM authentication if no cluster exists, then enables and starts `postgresql`. [ArchWiki PostgreSQL instructions](https://wiki.archlinux.org/title/PostgreSQL) |

The installer also uses `ID_LIKE` when it encounters an unlisted derivative. That is a best-effort compatibility fallback; it does not mean that every derivative has been validated. openSUSE and Alpine are not implemented yet. PostgreSQL installations from third-party repositories, such as PGDG packages with versioned service names, are outside the current target.

## Run

Run as a normal user with `sudo` access:

```bash
bash install.sh
```

The installer installs operating-system packages, starts PostgreSQL, installs mkcert and nvm, clones both application repositories, provisions the database, applies the initial migration, writes application environment files, installs npm dependencies, builds the frontend, creates local HTTPS certificates, and configures the backend as a systemd service.

Each installer and updater run saves the complete terminal output in a private log under `~/node-vault-logs/`. Backend command output is also saved to `backend.log`; frontend dependency and build output is saved to `frontend.log` in the run's `.components` directory. The scripts print both log locations on success and failure. The updater appends Node Vault's systemd status and journal output when its HTTPS check fails. The log directory and component-log directory are mode `700`, and log files are mode `600` because service logs can contain user-specific information.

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
- The systemd unit reads a root-owned, mode `600` copy at `/etc/node-vault/backend.env`. Keeping this copy outside the user's home lets Fedora's SELinux system manager read the environment file while the application-owned `backend/.env` remains in the repository for local tools. The unit also executes a root-owned copy of the selected Node.js binary at `/usr/local/bin/node-vault-node`, which avoids launching the service executable directly from a home-labeled nvm directory. The uninstaller removes that dedicated copy while preserving the shared nvm installation.
- The backend `FRONTEND_URL` is set to the detected LAN IPv4 address on port 8000. The frontend `VITE_BACKEND_URL` remains blank for the later deployment step.
- The installer builds the frontend, generates local TLS certificates, configures and starts the backend service, and checks its HTTPS endpoint. VM validation across the listed distro targets is still required.

## Before claiming distro support

The adapters encode the package names and standard PostgreSQL setup paths for the listed targets, but this workspace has no Linux virtual machines. Test a clean install and a rerun on each distro/version in isolated VMs before describing them as verified. In particular, confirm package availability, PostgreSQL initialization/service behavior, Node.js install, migration success, and environment file permissions.

For resume or portfolio descriptions, state that this is a modular multi-distro installer and list the distributions you have actually tested. Avoid saying "supports all Linux distributions"; distro support depends on package names, service managers, PostgreSQL packaging, and architecture.

## Update

Run `bash update.sh` from a Linux installation. The updater requires the installer-managed systemd service, clean backend and frontend Git checkouts with `origin` upstreams, the existing environment and TLS files, and the Node.js executable configured in the service. It uses fast-forward-only Git updates and `npm ci` from each committed lockfile.

Before changing the application, it creates a protected PostgreSQL dump and backs up the environment files, TLS certificate/key files, copied root CA certificate, and service unit under `~/node-vault-backups/update-*`. It does not regenerate credentials or certificates, alter PostgreSQL roles, or restore the database automatically.

The initial installer has only `001_initial_schema.sql` and no migration history table. On the first update, the updater checks the known 001 checksum and verifies the existing three-table schema, then records 001 as the baseline without rerunning it. Future forward migrations must use contiguous, unique `NNN_name.sql` files (`002_...`, then `003_...`, and so on). The updater records each filename and checksum in `public.schema_migrations`, applies each new migration in a transaction, and refuses destructive SQL. If the database does not match the known baseline or its migration history is inconsistent, it stops for manual review.

Keep new migrations compatible with the previous application release. If an update fails after a migration succeeds, the updater can restore the previous application source and build, but it deliberately leaves the database at its newer schema.

If the new application fails its HTTPS health check, the updater attempts to restore the previous source commits and build without changing the database back. A repository that was advanced during the failed update may be left detached at its prior commit. On the next run, the updater reattaches it automatically only when the checkout is clean and exactly one matching local branch tracks `origin`; otherwise it stops for manual review.

## Uninstall

Run `bash uninstall.sh` for the normal uninstall. It backs up the database and installation-specific configuration, removes the Node Vault service and application directory, and preserves the PostgreSQL database and role. Keep the backup's `backend/.env`: it contains the preserved role password and JWT secrets needed to reconnect after reinstalling. To also remove the Node Vault database, run `bash uninstall.sh --purge-data`; the script backs up the database first and asks you to type its exact configured name. PostgreSQL roles with remaining dependencies are left intact.

For non-interactive use, pass `--yes`. A non-interactive purge also requires `--confirm-database` with the exact database name. The uninstaller does not remove PostgreSQL, Node.js/nvm, mkcert, the mkcert CA, or shared system packages.

## Recover from an incomplete installation

Run `bash fix-broken-installation.sh` after an installer failure. It verifies the configured installation using both repository remotes, application configuration markers, or the matching systemd unit, then delegates backup and application/service removal to `uninstall.sh`. The default mode preserves the PostgreSQL database and role. If the failed run stopped before writing `backend/.env`, pass the exact database name with `--database`; for example, the installer defaults are `--database nodevault --role nodevault_user`.

To remove the database as well, add `--purge-data`. The script requires exact database and role confirmation, lets the uninstaller create and verify its backup first, and only then drops the database. It tries to drop the role without `CASCADE`; roles with other dependencies remain. Never use purge when the target database or role may belong to another application.

The recovery script preserves PostgreSQL itself and its cluster, package-manager dependencies, nvm, mkcert, the local CA, and PostgreSQL authentication configuration. The installer does not yet record a complete ownership journal, so a lone matching repository is reported and left untouched because it may have existed before the failed run. Earlier failures that left no verified Node Vault app or service are reported as having nothing identifiable to remove.
