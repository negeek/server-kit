# vps_bootstrap

Sets up an Ubuntu server for Docker Compose deploys. It is safe to run again, and safe on a server that
already runs containers: it never stops, restarts or recreates a container, and never restarts Docker unless
you ask.

Code: `roles/vps_bootstrap/`. Tests: `tests/vps_bootstrap/`.

## What it does, in order

1. **Checks** the server is Ubuntu `vps_bootstrap_min_ubuntu` or newer, and the input makes sense. It finds
   the user Ansible logs in as (the login user) and the ports SSH listens on. Every public key must be well
   formed, see [Public keys](#public-keys).
2. **Docker.** Installs Ubuntu's `docker.io` and `docker-compose-v2` only when the server has no Docker at
   all: no Docker package (`docker-ce`, `docker.io`, `moby-engine` and the like) and no `docker` command.
   An existing Docker is never replaced, because installing `docker.io` over Docker's own `docker-ce`
   removes it and stops every container. An existing Docker that does not answer stops the role: it never
   starts or restarts a Docker it did not install.
3. **Users.** Creates the deploy user in the `docker` group and adds its keys. Adds the operator key to the
   login user. Keys are only added, never removed. Creates the app folders, or gives them to the deploy
   user. Then checks, as the deploy user, that `docker compose version` works and each app folder can be
   reached and written, and stops with a clear message if not.
4. **SSH**, with the lock-out safety below.
5. **Firewall** (ufw), with its own safety timer below.
6. **Swap.** Only when `swapon --show` lists nothing and the size is above 0: checks the disk keeps 1 GB
   free after it, then creates the file, sets it up and turns it on, adds it to `/etc/fstab`, and sets
   `vm.swappiness` now and in `/etc/sysctl.d/60-server-kit-swap.conf`. Swap that exists is never changed.
7. **Security updates** with unattended-upgrades: security updates only, no automatic reboot unless you
   ask, and Docker's packages kept out, since upgrading them restarts Docker.
8. **Docker's settings** in `/etc/docker/daemon.json`: log limits and `live-restore`, merged into the file.
9. **Docker networks** created when missing.

Run it as root, or with `become: true`. A second run on the same server reports no changes.

## Using it

```yaml
# bootstrap.yml in your project
- name: Set up the servers
  hosts: all
  become: true
  serial: 1
  roles:
    - role: negeek.server_kit.vps_bootstrap
      vars:
        vps_bootstrap_operator_key: "{{ lookup('ansible.builtin.file', '~/.ssh/operator.pub') }}"
        vps_bootstrap_operator_identity_file: ~/.ssh/operator
        vps_bootstrap_deploy_keys:
          - "{{ lookup('ansible.builtin.file', '~/.ssh/deploy.pub') }}"
        vps_bootstrap_deploy_identity_file: ~/.ssh/deploy
        vps_bootstrap_app_dirs:
          - path: /srv/my-app
        vps_bootstrap_networks: [my-app]
```

Run it first in check mode, which changes nothing and shows what would change:

```sh
ansible-playbook -i inventory.yml bootstrap.yml --check --diff
```

Check mode needs the `python3-apt` package on the server, which Ubuntu's server images have. In check mode
the fresh login checks and the SSH settings check are skipped, since nothing is changed.

`serial: 1` sets up one server at a time, so a mistake stops before it reaches the next one.

## Variables

Required ones have no default; Ansible refuses to run without them.

| Variable | Default | What it does |
|---|---|---|
| `vps_bootstrap_min_ubuntu` | `"22.04"` | Oldest Ubuntu version accepted |
| `vps_bootstrap_docker_install` | `auto` | `auto` installs Ubuntu's `docker.io` and `docker-compose-v2` only when there is no Docker. `never` never installs it, and stops when there is none |
| `vps_bootstrap_deploy_user` | `deploy` | The user deploys log in as. It joins the `docker` group, which is as powerful as root. It cannot be root or the login user |
| `vps_bootstrap_deploy_keys` | required | Public keys that may log in as the deploy user |
| `vps_bootstrap_deploy_identity_file` | required | Path on the controller of the private half of one deploy key, for the deploy user's fresh login check |
| `vps_bootstrap_operator_key` | required | Your public key, added to the login user |
| `vps_bootstrap_operator_identity_file` | required | Path on the controller of its private half, for the fresh login checks |
| `vps_bootstrap_known_hosts_file` | `""` | Known hosts file the fresh login checks use. Empty means the controller's usual one |
| `vps_bootstrap_app_dirs` | `[]` | Folders created, or made owned by the deploy user. Each item is `{path, recurse}`. `recurse: true` also gives it everything inside an existing folder |
| `vps_bootstrap_ssh_key_only` | `true` | Turns off password and keyboard logins over SSH |
| `vps_bootstrap_permit_root_login` | `prohibit-password` | SSH's `PermitRootLogin`: `prohibit-password` lets root in with a key only, `no` shuts root out. Quote `"no"` in YAML |
| `vps_bootstrap_ssh_extra_lines` | `[]` | More SSH server settings for the role's file, such as `ClientAliveInterval 300` |
| `vps_bootstrap_firewall` | `true` | Turns on ufw. `false` skips the whole firewall part, for a server behind its provider's firewall |
| `vps_bootstrap_firewall_ports` | `[80, 443]` | Ports allowed in. A number means TCP; `53/udp` names the protocol. SSH's own ports are always allowed |
| `vps_bootstrap_firewall_rollback_minutes` | `5` | Minutes after which the server undoes the firewall change, unless a fresh login proved access first |
| `vps_bootstrap_swap_size_mb` | `2048` | Size of the swap file added when there is no swap. `0` adds none |
| `vps_bootstrap_swap_file` | `/swapfile` | Path of that swap file |
| `vps_bootstrap_swappiness` | `10` | `vm.swappiness`, set when the role adds swap |
| `vps_bootstrap_security_updates` | `true` | Installs security updates every day. `false` leaves the update settings alone |
| `vps_bootstrap_auto_reboot` | `false` | Lets an update that needs a reboot reboot the server |
| `vps_bootstrap_auto_reboot_time` | `"04:00"` | Time of that reboot, on the server's clock |
| `vps_bootstrap_hold_docker_packages` | `true` | Keeps Docker's packages (`docker.io`, `docker-ce`, `containerd`, `runc` and the like) out of automatic updates. Upgrade them by hand at a quiet time |
| `vps_bootstrap_docker_log_max_size` | `10m` | Largest size of one container log file |
| `vps_bootstrap_docker_log_max_file` | `3` | Log files kept per container |
| `vps_bootstrap_restart_docker` | `false` | Restarts Docker when its settings file is newer than the running Docker, so every setting applies now. With `live-restore` on, containers keep running through it |
| `vps_bootstrap_networks` | `[]` | Docker networks created when missing. One that exists is never changed or deleted |

## Public keys

`vps_bootstrap_operator_key` and each of `vps_bootstrap_deploy_keys` must be one OpenSSH public key, as in a
`.pub` file: a key type, the key itself in base64, then an optional comment. The key types accepted are
`ssh-ed25519`, `ssh-rsa`, `ecdsa-sha2-nistp256`, `ecdsa-sha2-nistp384`, `ecdsa-sha2-nistp521`,
`sk-ssh-ed25519@openssh.com` and `sk-ecdsa-sha2-nistp256@openssh.com`.

Before anything changes on the server, the role checks that the base64 is whole, that the key itself names
the same type as the one written before it, and that `ssh-keygen` on the controller can read it. So a
placeholder left in an inventory, such as `ssh-ed25519 REPLACE_WITH_YOUR_PUBLIC_KEY`, or a key cut short when
copied, stops the role. The message names the key, such as `key 2 of vps_bootstrap_deploy_keys`, and says
what is wrong, without printing the key.

## The lock-out safety

Changing SSH or the firewall on a server you reach only over SSH can shut you out. Ansible would not notice
by itself, because it reuses the connection it already has. So the role proves, with brand new connections
from the controller, that you can still get in.

**Fresh login checks.** Two connections from the controller, each new (`ControlPath=none`), with only the
given key (`IdentitiesOnly=yes`), without prompts (`BatchMode=yes`), and refusing an unknown host key
(`StrictHostKeyChecking=yes`):

- the login user with `vps_bootstrap_operator_identity_file`;
- the deploy user with `vps_bootstrap_deploy_identity_file`, running `docker info` and
  `docker compose version`.

They use the host's `ansible_host` and `ansible_port`, so the server's host key must already be in the
controller's known hosts (or in `vps_bootstrap_known_hosts_file`).

**SSH.**

1. Fresh logins are proven before anything about SSH changes. If they fail, the role stops and nothing has
   changed.
2. The main `/etc/ssh/sshd_config` must read the drop-in folder (`Include /etc/ssh/sshd_config.d/*.conf`),
   or the role stops.
3. The settings go in `/etc/ssh/sshd_config.d/00-server-kit.conf`, with a backup of the old file. The name
   starts with `00`, so it comes before other drop-ins, such as a cloud image's `50-cloud-init.conf`: the
   SSH server keeps the first value it reads.
4. `sshd -T` must succeed and show the effective settings asked for, before the SSH server reloads.
5. The SSH server reloads, which keeps open connections.
6. Fresh logins are proven again.
7. If step 4, 5 or 6 fails, the old file is put back (or the new one removed), the SSH server reloads, and
   the role stops with the reason.

The role refuses `vps_bootstrap_permit_root_login: "no"` while Ansible logs in as root, since that would
shut out the run itself. Log in as a user with sudo first.

**Firewall.**

1. SSH's real ports, read from `sshd -T` on the server, are allowed before anything else, then the listed
   ports. Adding allow rules cannot shut anyone out.
2. Turning ufw on, or changing its default to deny incoming, is risky. Before it, a timer starts on the
   server (`systemd-run --on-active=<minutes>min`) that undoes the change by itself: it switches ufw off if
   it was off, or puts the old default back. It runs even if the controller is cut off.
3. After the change, fresh logins are proven. Only then is the timer stopped.
4. If the fresh logins fail, the change is undone at once and the role stops.

A firewall that is already on and denying by default needs no timer: the role only adds allow rules.

**Docker's published ports go around ufw.** Docker writes its own firewall rules, and traffic to a port a
container publishes (`ports: "5432:5432"`) reaches it before ufw sees it. The role warns about each port
published on every address that is not in `vps_bootstrap_firewall_ports`. Publish such ports on
`127.0.0.1` only (`"127.0.0.1:5432:5432"`) when they are not meant to be public.

## Docker's settings

The role merges these keys into `/etc/docker/daemon.json` and keeps every other key:

- `log-opts`: `max-size` and `max-file`, with other log options kept;
- `live-restore: true`, which keeps containers running while Docker restarts or upgrades.

A setting Docker cannot take would stop it from starting at the next reboot. So the file is checked with
`dockerd --validate` before it is written (Docker 23 and newer), and a key is left out, with a warning,
when it would clash with the running Docker: log limits when the log driver is neither `json-file` nor
`local` or `dockerd` is started with `--log-opt`, and `live-restore` in swarm mode or when `dockerd` is
started with `--live-restore`.

After a change Docker is reloaded, not restarted. The reload applies `live-restore` at once. The log limits
apply when Docker next starts (a reboot, a Docker upgrade, or `vps_bootstrap_restart_docker: true`), and
then only to containers created after that. Containers keep their old log settings until compose recreates
them.

## What it never does

- Remove a key, a user, a network, a firewall rule or swap.
- Replace or upgrade an existing Docker, or install the Compose plugin next to one.
- Stop, restart or recreate a container.
- Restart Docker, unless `vps_bootstrap_restart_docker` is true.
