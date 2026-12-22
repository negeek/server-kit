# compose_deploy

Puts a version of a Docker Compose project on a server. The role knows only the order of a deploy. The project
gives everything else: the folder, the files, the images, the services, the hooks.

It uses Ansible's built in modules and the `docker` command line, so nothing extra is installed on the server.
Tested with ansible-core 2.22.0, Docker 29 and Compose 5.0.1. The Compose plugin must support `up --wait
--wait-timeout` and `run --pull`.

## The order of a deploy

1. **Checks.** The variables are checked before anything changes. A missing required variable, an image not given
   by digest, or a hook file that does not exist stops the deploy here.
2. **Lock.** The deploy folder is made if missing, then the lock folder `<path>/.deploy-lock` is made with `mkdir`,
   which fails when it exists. The lock holds a file, `owner`, saying who took it and when.
3. **Going back only:** the record of the last release that worked is read, and its images and env file are used.
   See [Going back](#going-back).
4. **Files.** Each item of `compose_deploy_files` is copied, then the env file (mode 0600). `<path>/.env` is written
   with the images and the compose variables. `docker compose config --quiet` checks the result.
5. **Hook `before_pull`.**
6. **Sign in.** A throwaway Docker folder is made with `mktemp -d`, the user's `~/.docker/cli-plugins` is linked into
   it when it exists, and each registry is signed in to there with `--password-stdin`. None when the list is empty.
7. **Pull.** `docker compose pull`, for `compose_deploy_pull_services` or every service. Then the throwaway folder,
   with the credentials, is removed.
8. **Hook `before_start`.**
9. **Data services.** `compose_deploy_data_services` are started with `up --detach --wait`, when given, after
   the project's containers left by a failed start are made again (see
   [Containers a failed start left behind](#containers-a-failed-start-left-behind)).
10. **Migrate.** `docker compose run --rm --no-deps` runs the migrate command once, with the new image, while the old
    version still serves. Skipped when going back.
11. **Hook `after_migrate`.** Skipped when going back.
12. **Start.** The containers left by a failed start are made again, as in step 9. Then `compose_deploy_services`
    are started with `up --detach --wait --wait-timeout`, and compose waits until they run and report healthy.
13. **Hook `switch_traffic`.**
14. **Health.** Each of `compose_deploy_health_urls` is checked from the controller until it answers 200.
15. **Hook `after_healthy`.**
16. **Record.** The release is written to `<path>/.releases/`, and only the newest `compose_deploy_keep_releases`
    are kept.
17. **Prune.** Unused images matching `compose_deploy_prune_filters` are removed, when filters are given.
18. **Unlock**, whatever happened from step 3 on. The throwaway Docker folder is removed too, if still there.

Every compose command runs in the deploy folder with `-p <compose_deploy_project_name>` and a `-f` for each of
`compose_deploy_compose_files`. Nothing is pulled or built when starting (`--pull never --no-build`), and no
service outside the lists is started, stopped or removed. The one exception is a container that was created
but never started, which is made again whatever its service, as described below.

## Containers a failed start left behind

When Docker cannot start a container, for example because another process holds one of its ports, compose
leaves the container created but not started, and the deploy fails. Once the port is free, the next `up`
would start that same container, and Docker would run it without publishing any of its ports: it looks
healthy, but nothing reaches it.

So before each start step (the data services and the services, when deploying and when going back), the
role lists the project's containers that were created but never started, leaving out those of one off
`run` commands, and makes them again before compose starts anything:

- When all of a service's containers are in that state, the role runs `up --no-start --force-recreate
  --no-deps` for the service. Compose makes the containers again from the old ones, so their anonymous
  volumes, and the data in them, are kept. The task names the containers, such as `Make again, keeping
  their volumes, shop-nginx-1`.
- When a service also has a container that did start, such as another replica, making the service again
  would stop that one too. So only its containers that never started are removed with `docker rm`, one
  task line each, and compose creates them anew. Their anonymous volumes are not deleted.
- A container of a service that is no longer in the compose files is left alone, as compose leaves it.

Containers in any other state are never touched. These tasks report a change only when they made or
removed a container.

## When a deploy fails

If any step from 3 on fails, the role:

1. writes the marker `<path>/.releases/failed`, naming the release, the step that failed and the time, when the
   failure came at the files step or later, since the server may have changed from there on,
2. runs the `on_failure` hook (if that hook fails too, it warns and carries on),
3. prints the last `compose_deploy_logs_tail` lines of the services that stopped or are not healthy, when a service
   was started, or of every listed service when none looks broken,
4. unlocks,
5. fails, naming the step that failed and why.

Nothing is rolled back automatically. The containers stay as the failed step left them. Fix the problem and deploy
again, or go back. A container that could not start is made again by that next deploy (see
[Containers a failed start left behind](#containers-a-failed-start-left-behind)).

If the lock is held, the deploy stops at step 2, says who holds the lock, and changes nothing. **The lock is never
removed automatically.** When no deploy is running, for example after a build server lost its connection, remove it
by hand: `rm -r <path>/.deploy-lock`.

## Hooks

A hook is a task file of the project, run with `include_tasks` on the server at a fixed point. Give each one as an
absolute path, such as `"{{ playbook_dir }}/hooks/switch_traffic.yml"`. An empty value skips it.

| Hook | Runs | Typical use |
|---|---|---|
| `compose_deploy_hook_before_pull` | After the files are copied, before signing in | Prepare a folder or a setting the images need |
| `compose_deploy_hook_before_start` | After pulling, before any service starts | Change a setting of a running data service |
| `compose_deploy_hook_after_migrate` | After the migrate command. Not when going back | Load data the new version needs |
| `compose_deploy_hook_switch_traffic` | After the services are healthy, before the health addresses are checked | Reload or start the proxy |
| `compose_deploy_hook_after_healthy` | After the health addresses answer, before the release is recorded | Tell people, warm a cache |
| `compose_deploy_hook_on_failure` | When a step after the lock fails | Tell people, keep extra logs |

A hook sees every variable of the play and the role. Two help with running compose:

- `compose_deploy__compose`: the compose command as a list, such as `[docker, compose, -p, name, -f, compose.yml]`.
  Use it as `argv: "{{ compose_deploy__compose + ['exec', '-T', 'proxy', 'reload'] }}"` with
  `chdir: "{{ compose_deploy_path }}"`.
- `compose_deploy__images`: the images of this deploy, by compose variable.

## Variables

Required: `compose_deploy_path`, `compose_deploy_project_name`, `compose_deploy_files`, `compose_deploy_services`,
and `compose_deploy_images` unless going back. Ansible refuses to run without them.

| Variable | Default | What it is |
|---|---|---|
| `compose_deploy_path` | required | The deploy folder on the server, an absolute path. Made with mode 0755 when missing. Files the role did not put there are never touched |
| `compose_deploy_project_name` | required | Compose's project name, passed as `-p`. Use the name existing containers already have to adopt them |
| `compose_deploy_files` | required | List of `{src, dest, mode}`. `src` is a file or folder on the controller (an absolute path is safest), `dest` is relative to the deploy folder. A folder `src` ending in `/` copies its contents, without the slash the folder itself. `mode` is optional: without it each file keeps its mode |
| `compose_deploy_compose_files` | `["compose.yml"]` | Compose files relative to the deploy folder, each passed as `-f`, in order. Keep the first at the top of the folder, since compose reads `.env` next to it |
| `compose_deploy_env_src` | `""` | A file on the controller copied as it is, such as an Ansible Vault file, which the copy decrypts. Empty copies nothing |
| `compose_deploy_env_dest` | `"app.env"` | Where the env file goes, relative to the deploy folder, mode 0600. Must not be `.env` |
| `compose_deploy_images` | `{}` | Compose variable name to full image reference, such as `APP_IMAGE: registry.example.com/team/app@sha256:<64 characters>` |
| `compose_deploy_require_digest` | `true` | Every image reference must end in `@sha256:` and 64 hexadecimal characters |
| `compose_deploy_compose_vars` | `{}` | Other variables the compose files need, such as a network name. Written to `.env`, so not for secrets. Values may not hold a single quote or a new line |
| `compose_deploy_registries` | `[]` | List of `{host, username, password}` signed in to before pulling. Empty signs in to none, for public images |
| `compose_deploy_pull_services` | `[]` | Services whose images are pulled. Empty pulls every service that has an image |
| `compose_deploy_data_services` | `[]` | Services started and waited for before migrating, such as a database |
| `compose_deploy_migrate` | `{}` | `{service, command}`, `command` a list, run once with `run --rm --no-deps`. Optional `unchanged_output`: text the command prints when it had nothing to do, so the task reports no change. Empty runs nothing |
| `compose_deploy_services` | required | Services started after migrating, with `up --detach --wait` |
| `compose_deploy_wait_timeout` | `180` | Seconds compose waits for services to run and report healthy |
| `compose_deploy_health_urls` | `[]` | Addresses checked from the controller. Each must answer 200 |
| `compose_deploy_health_retries` | `24` | Tries per address |
| `compose_deploy_health_delay` | `5` | Seconds between tries |
| `compose_deploy_keep_releases` | `5` | Release records kept. At least 2 |
| `compose_deploy_prune_filters` | `[]` | Each passed as one `--filter` to `docker image prune --all --force`, such as `label=org.opencontainers.image.source=<your repository>`. Only unused images are removed. Empty removes nothing |
| `compose_deploy_rollback` | `false` | Go back to the last release that worked: `current` after a failed deploy, `previous` otherwise. See below |
| `compose_deploy_logs_tail` | `100` | Log lines printed per failed service |
| `compose_deploy_lock_note` | `""` | Written into the lock, such as the address of the build that runs the deploy, so a held lock says where it came from |
| `compose_deploy_hook_before_pull`, `_before_start`, `_after_migrate`, `_switch_traffic`, `_after_healthy`, `_on_failure` | `""` | Hooks, see above |

## The `.env` file the role owns

Compose reads `<path>/.env` for variables by default. The role writes it at every deploy, mode 0600, with:

- `COMPOSE_PROJECT_NAME` and `COMPOSE_FILE`, so `docker compose ps` or `docker compose logs` run by hand in the
  deploy folder find the same project and files without flags,
- each of `compose_deploy_images`,
- each of `compose_deploy_compose_vars`.

So the project's compose files refer to images as `image: ${APP_IMAGE:?}`, and a command run by hand uses the
images of the last deploy. The project's own env file, given to containers with `env_file:`, must therefore have
another name, `app.env` by default. Edits made to `.env` by hand are lost at the next deploy.

## Releases

Each successful deploy writes, in `<path>/.releases/` (mode 0700):

- `<id>.json`: the release id, the time, the images, the compose variables, the env file's name and sha256
  checksum, whether it migrated, and for a going back: `rollback_of` (the release it replaced), `rollback_to` (the
  release whose images it put back) and `rollback_reason`,
- `<id>.env`: a copy of the env file (mode 0600), for going back,
- `current`, a link to this record, and `previous`, a link to the one that was current before.

The id is the time in UTC, so the records sort in order. Only the newest `compose_deploy_keep_releases` records and
their env copies are kept.

A failed deploy records no release. When it failed at the files step or later, it writes the marker `failed`
instead: the id of the release that failed, the step and the time. The next deploy or going back that works removes
it.

## Going back

Going back returns to the last release that worked. Run the same playbook with `compose_deploy_rollback: true`.
The role chooses the release:

- **after a failed deploy**, when the marker `failed` is there: `current`. A failed deploy records nothing, so
  `current` is still the last release that worked, while the containers may be half on the failed version.
- **otherwise**: `previous`, the release before the one running now, for a version that deployed well but turns out
  to be wrong.

Then it:

- takes the images and the env file copy of that release, and ignores `compose_deploy_images` and
  `compose_deploy_env_src`,
- copies `compose_deploy_files` and writes `.env` as usual, with `compose_deploy_compose_vars` as given now,
- pulls, runs the hooks except `after_migrate`, starts the data services and the services, checks health,
- does not migrate, so the old version must work with the database as the newer one left it,
- records it as a new release, saying which release it replaced, which it went back to and why, and removes the
  marker.

If going back fails too, the marker is written again, so the next going back still aims at `current`, the last
release that worked.

The compose files are those given now. To go back on a compose file change too, run from the previous version of
the project. Going back twice in a row, with no failure between, returns to where it started, since `previous` then
points to the release gone back from.

Pruning removes old images from the server, so going back pulls them again: keep them in the registry.

## Example: a project using nginx

nginx in the compose file serves the public ports and reaches the app on the compose network. The switch traffic
hook reloads it so it resolves the new containers, or starts it if it is not running.

```yaml
- name: Deploy
  hosts: app_servers
  gather_facts: false
  roles:
    - role: negeek.server_kit.compose_deploy
      vars:
        compose_deploy_path: /srv/shop
        compose_deploy_project_name: shop
        compose_deploy_files:
          - {src: "{{ playbook_dir }}/../compose.yml", dest: compose.yml}
          - {src: "{{ playbook_dir }}/../nginx/", dest: nginx/}
        compose_deploy_env_src: "{{ playbook_dir }}/env/{{ stage }}.env.vault"
        compose_deploy_images:
          APP_IMAGE: "{{ app_image }}"
          WORKER_IMAGE: "{{ worker_image }}"
        compose_deploy_compose_vars:
          COMPOSE_NETWORK: shop
        compose_deploy_registries:
          - {host: registry.example.com, username: "{{ registry_user }}", password: "{{ registry_token }}"}
        compose_deploy_pull_services: [app, worker]
        compose_deploy_data_services: [postgres, redis]
        compose_deploy_migrate:
          service: app
          command: [python, manage.py, migrate, --noinput]
          unchanged_output: No migrations to apply.
        compose_deploy_services: [app, worker, nginx]
        compose_deploy_health_urls: ["https://{{ api_host }}/health/"]
        compose_deploy_prune_filters: ["label=org.opencontainers.image.source=https://example.com/team/shop"]
        compose_deploy_hook_switch_traffic: "{{ playbook_dir }}/hooks/switch_traffic.yml"
```

`hooks/switch_traffic.yml`:

```yaml
- name: Reload nginx
  ansible.builtin.command:
    argv: "{{ compose_deploy__compose + ['exec', '-T', 'nginx', 'nginx', '-s', 'reload'] }}"
    chdir: "{{ compose_deploy_path }}"
  changed_when: true
```

## Example: a project using Traefik

Traefik finds containers by their labels and moves traffic to a new container when it is healthy, so no switch
traffic hook is needed. Its dynamic settings are copied as a folder.

```yaml
- name: Deploy
  hosts: app_servers
  gather_facts: false
  roles:
    - role: negeek.server_kit.compose_deploy
      vars:
        compose_deploy_path: /opt/notes
        compose_deploy_project_name: notes
        compose_deploy_files:
          - {src: "{{ playbook_dir }}/../compose.prod.yaml", dest: compose.prod.yaml}
          - {src: "{{ playbook_dir }}/traefik/", dest: traefik/}
        compose_deploy_compose_files: [compose.prod.yaml]
        compose_deploy_env_src: "{{ playbook_dir }}/env/production.env.vault"
        compose_deploy_images:
          NOTES_IMAGE: "{{ notes_image }}"
        compose_deploy_registries:
          - {host: docker.io, username: "{{ hub_user }}", password: "{{ hub_token }}"}
        compose_deploy_data_services: [postgres]
        compose_deploy_migrate:
          service: web
          command: [./bin/migrate]
        compose_deploy_services: [web, traefik]
        compose_deploy_health_urls: ["https://{{ notes_host }}/api/health"]
        compose_deploy_hook_on_failure: "{{ playbook_dir }}/hooks/tell_the_team.yml"
```

## Secrets

- The env file is copied with `no_log`, and a vault file is decrypted only on its way to the server.
- Registry passwords go to Docker on its standard input, with `no_log`, into a throwaway folder removed right after
  pulling. A failed sign in shows Docker's error, not the password.
- Release records hold a checksum of the env file, never its values. The copies of the env file kept for going back
  stay on the server, mode 0600, in a folder of mode 0700.
- `compose_deploy_compose_vars` end up in `.env` in plain text: keep secrets in the env file.

## Tests

`tests/compose_deploy/run.sh` runs the role on the local machine against a toy project, with two local registries,
and removes everything it made at the end.
