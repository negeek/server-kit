# Changelog

Every release of `negeek.server_kit`. A project moves to a new release by changing the version it pins
(see "Upgrading" in the README). The version follows semantic versioning: a major release can need changes
in the projects that use it, and says which below.

## 1.0.1

Fixes. Nothing to change in the projects that use it.

- `compose_deploy`: a container left created by a failed start, for example on a port another process held,
  is made again before the next start. Before, compose started that same container, and Docker ran it
  without publishing its ports. Before each start step, the project's containers that were created but never
  started are made again with `up --no-start --force-recreate --no-deps`, which keeps their anonymous volumes.
  A container beside a replica of its service that did start is removed instead, so the running replica is
  not touched. Containers in any other state are never touched, and the tasks report a change and name the
  containers only when there were some.
- `vps_bootstrap`: the operator key and the deploy keys must be well formed OpenSSH public keys: a known key
  type, then base64 that decodes to a key of that same type, which `ssh-keygen` on the controller can read,
  then an optional comment. Before, any text starting with `ssh-`, `ecdsa-` or `sk-` passed, so a placeholder
  such as `ssh-ed25519 REPLACE_WITH_YOUR_PUBLIC_KEY` would have been added to `authorized_keys`. The role now
  stops before changing anything, and names the key and what is wrong without printing it.

## 1.0.0

First release.

- `vps_bootstrap`: sets up an Ubuntu server for Docker Compose deploys, safe to run again on a server that
  already runs containers. Installs Docker only when there is none, creates the deploy user, makes SSH key
  only with fresh login checks and a rollback, turns on ufw with a safety timer, adds swap where there is
  none, turns on security updates, limits Docker's logs and turns on live-restore, and creates Docker
  networks.
- `compose_deploy`: puts a version of a Docker Compose project on a server.
