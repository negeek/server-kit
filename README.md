# server-kit

`negeek.server_kit`: an Ansible collection that sets up Ubuntu servers and deploys Docker Compose projects to
them. Several projects share it, each pinned to a version.

## Neutral

Nothing in server-kit knows which project uses it. It names no project, registry, build server or proxy.
Every value comes from the project: a required variable must be given, and Ansible refuses to run without
it; a variable with a default can be changed or switched off. A project's own steps, such as reloading its
proxy, go in hooks the project writes.

It needs ansible-core 2.22 or newer on the controller and uses only Ansible's built in modules. On the server
it uses Ubuntu's own tools and the `docker` command, so nothing extra is installed there.

## The roles

| Role | What it does |
|---|---|
| [`vps_bootstrap`](roles/vps_bootstrap/README.md) | Sets a server up: Docker when there is none, a deploy user, key only SSH, a firewall, swap, security updates, Docker's log limits and networks. Safe to run again on a live server |
| [`compose_deploy`](roles/compose_deploy/README.md) | Puts a version on a server: copies the files, pulls the images, migrates, starts the services, checks health, records the release for going back |

## Installing it in a project

The repository is public, so a project installs it straight from GitHub, with no key.

`requirements.yml` in the project pins a version, a git tag:

```yaml
collections:
  - name: https://github.com/negeek/server-kit.git
    type: git
    version: v1.0.1
```

Install it:

```sh
ansible-galaxy collection install -r requirements.yml -p ./collections
```

and point Ansible at the folder, in the project's `ansible.cfg`:

```ini
[defaults]
collections_path = ./collections
```

The playbooks then use the roles by their full names, such as `negeek.server_kit.vps_bootstrap`.

## Running it

Ansible runs the same everywhere. Each place gives it the same few things:

1. ansible-core 2.22: `pip install ansible-core==2.22.*`, or `uvx --from ansible-core==2.22.0 ansible-playbook`.
2. The collection, installed as above.
3. The server's address, its host key line for `known_hosts`, and the private key of the user Ansible logs
   in as. Addresses are passed at run time, never committed.
4. The vault password, when the project keeps encrypted files.

Then:

```sh
ansible-playbook -i inventory.yml deploy.yml --vault-id production@/path/to/vault-password
```

**GitHub Actions.** Keep the server key, host key line and vault password as repository secrets. A step writes
them to files (mode 0600), runs `ansible-galaxy`, and runs `ansible-playbook`.

**Jenkins.** Keep them as credentials: an "SSH username with private key" for the server key, "secret text" for
the host key line and the vault password. Inside `withCredentials`, the same commands run in an `sh` step.

**GitLab CI.** Keep them as masked CI/CD variables, file type for the keys. A job on an image with Python
runs the same commands.

**A laptop.** Keep the inventory in a local file git ignores, use your own keys and a vault password file
outside the repository, and run the same commands.

## Upgrading

Each release is a git tag, `vX.Y.Z`, listed in [CHANGELOG.md](CHANGELOG.md) with what changed. A change made
for one project reaches another only when that project moves its pin:

1. Read the CHANGELOG entries between the two versions. A new major version says what a project must change.
2. Change `version:` in the project's `requirements.yml`.
3. Install again with `--force`, and run the bootstrap in check mode, or deploy to a test server, first.

To release: update `version` in `galaxy.yml` and add the entry to `CHANGELOG.md` in the same commit, then tag
it `vX.Y.Z`. Never move a tag that a project may already use.

## Tests

`tests/vps_bootstrap/run.sh` runs `vps_bootstrap` against a throwaway Ubuntu 24.04 server in a container.
See the top of the script for what it needs. It starts with `tests/vps_bootstrap/keys.yml`, the public key
checks, which need no server and can run on their own. `tests/compose_deploy/run.sh` runs `compose_deploy`
on the local machine against a toy project. Lint with `ansible-lint` (the production profile, set in
`.ansible-lint`).
