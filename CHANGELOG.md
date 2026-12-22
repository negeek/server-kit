# Changelog

Every release of `negeek.server_kit`. A project moves to a new release by changing the version it pins
(see "Upgrading" in the README). The version follows semantic versioning: a major release can need changes
in the projects that use it, and says which below.

## 1.0.0

First release.

- `vps_bootstrap`: sets up an Ubuntu server for Docker Compose deploys, safe to run again on a server that
  already runs containers. Installs Docker only when there is none, creates the deploy user, makes SSH key
  only with fresh login checks and a rollback, turns on ufw with a safety timer, adds swap where there is
  none, turns on security updates, limits Docker's logs and turns on live-restore, and creates Docker
  networks.
- `compose_deploy`: puts a version of a Docker Compose project on a server.
