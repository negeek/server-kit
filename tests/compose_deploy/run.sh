#!/usr/bin/env bash
# Tests the compose_deploy role on this machine with a toy compose project.
#
# Needs Docker with compose, uvx, and Docker Hub for the busybox and registry images. It runs two
# local registries (one with a password, one without), builds tiny images and pushes them there,
# deploys them through the role, and checks the result. Everything it makes is removed at the end,
# including busybox and registry images that were not on this machine before.
#
# Usage: tests/compose_deploy/run.sh [work folder]
# The work folder holds the deploy folders and logs. It must not exist yet.

set -euo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
KIT=$(cd "$HERE/../.." && pwd)
WORK=${1:-${TMPDIR:-/tmp}/compose-deploy-test}

AUTH_REG=127.0.0.1:5101
OPEN_REG=127.0.0.1:5102
APP_PORT=18080
OPEN_APP_PORT=18081
PROJECT=skt-toy
OPEN_PROJECT=skt-open
LABEL=server-kit.test=compose-deploy
BUSYBOX=busybox:1.37
REGISTRY_IMAGE=registry:2
REG_USER=tester
REG_PASS=$(head -c 18 /dev/urandom | base64 | tr -d '/+=')
ANSIBLE_CORE=ansible-core==2.22.0
THROWAWAY_GLOB="${TMPDIR:-/tmp}/compose-deploy-docker.*"

PASSED=0
FAILED=0

if [ -e "$WORK" ]; then
    echo "The work folder $WORK exists already. Remove it or give another one." >&2
    exit 2
fi

had_image() { docker image inspect "$1" >/dev/null 2>&1; }
HAD_BUSYBOX=no; had_image "$BUSYBOX" && HAD_BUSYBOX=yes
HAD_REGISTRY=no; had_image "$REGISTRY_IMAGE" && HAD_REGISTRY=yes
THROWAWAY_BEFORE=$(compgen -G "$THROWAWAY_GLOB" | wc -l || true)

cleanup() {
    set +e
    echo
    echo "== Cleaning up"
    note_volumes
    docker compose -p "$PROJECT" down --volumes --remove-orphans >/dev/null 2>&1
    docker compose -p "$OPEN_PROJECT" down --volumes --remove-orphans >/dev/null 2>&1
    # An anonymous volume a container got from the one it replaced outlives "down --volumes".
    [ -f "$WORK/volumes.log" ] && sort -u "$WORK/volumes.log" | xargs -r docker volume rm >/dev/null 2>&1
    docker rm --force --volumes skt-registry-auth skt-registry-open skt-port-holder >/dev/null 2>&1
    docker image ls --quiet --filter "label=server-kit.test" | sort -u | xargs -r docker rmi --force >/dev/null 2>&1
    docker rmi --force skt-decoy-labelled:1 skt-decoy-plain:1 >/dev/null 2>&1
    docker image ls --format '{{.Repository}}:{{.Tag}}' | grep -E "^(${AUTH_REG}|${OPEN_REG})/" \
        | xargs -r docker rmi --force >/dev/null 2>&1
    [ "$HAD_BUSYBOX" = no ] && docker rmi "$BUSYBOX" >/dev/null 2>&1
    [ "$HAD_REGISTRY" = no ] && docker rmi "$REGISTRY_IMAGE" >/dev/null 2>&1
    rm -rf "$WORK"
    echo "Removed the test containers, images, volumes, networks and $WORK."
}
trap cleanup EXIT

check() {
    local what=$1; shift
    if "$@" >/dev/null 2>&1; then
        echo "  ok    $what"
        PASSED=$((PASSED + 1))
    else
        echo "  FAIL  $what"
        FAILED=$((FAILED + 1))
    fi
}

served() { [ "$(curl -fsS "http://127.0.0.1:$1/version")" = "$2" ]; }
markers() { grep "^$1 " "$WORK/markers.log" 2>/dev/null | cut -d' ' -f2 | paste -sd' ' || true; }
record() { python3 -c "import json,sys; print(json.load(open(sys.argv[1]))$2)" "$WORK/deploy/.releases/$1"; }
no_throwaway_left() { [ "$(compgen -G "$THROWAWAY_GLOB" | wc -l || true)" = "$THROWAWAY_BEFORE" ]; }
in_log() { grep -q -- "$2" "$WORK/logs/$1.log"; }

# Notes the volumes the toy project's containers use, so the clean up can remove them.
note_volumes() {
    docker ps --all --quiet --filter "label=com.docker.compose.project=$PROJECT" \
        | xargs -r docker inspect --format '{{range .Mounts}}{{if eq .Type "volume"}}{{println .Name}}{{end}}{{end}}' \
        >>"$WORK/volumes.log" 2>/dev/null || true
}

# Runs the test playbook. The first argument names the run, the rest are passed to ansible-playbook.
deploy() {
    local run=$1; shift
    if ANSIBLE_COLLECTIONS_PATH="$WORK/collections" ANSIBLE_HOME="$WORK/ansible-home" \
        ANSIBLE_REMOTE_TMP="$WORK/ansible-tmp" ANSIBLE_LOCAL_TEMP="$WORK/ansible-local" ANSIBLE_NOCOLOR=1 \
        uvx --from "$ANSIBLE_CORE" ansible-playbook -i "$HERE/inventory.yml" "$HERE/deploy.yml" \
        --vault-password-file "$WORK/vault-password" -e "test_run=$run" -e "test_home=$WORK/home" "$@" \
        >"$WORK/logs/$run.log" 2>&1; then
        echo 0
    else
        echo 1
    fi
    note_volumes
}

echo "== Setting up in $WORK"
mkdir -p "$WORK"/{deploy,open-deploy,logs,auth,push-docker,collections/ansible_collections/negeek}
mkdir -p "$WORK/home/.docker/cli-plugins"
ln -s "$KIT" "$WORK/collections/ansible_collections/negeek/server_kit"

# The role links a user's own Docker plugins into its throwaway Docker folder. Give the test home
# one, pointing at the compose plugin this machine uses.
COMPOSE_PLUGIN=$(docker info --format '{{range .ClientInfo.Plugins}}{{if eq .Name "compose"}}{{.Path}}{{end}}{{end}}')
ln -s "$COMPOSE_PLUGIN" "$WORK/home/.docker/cli-plugins/docker-compose"

if command -v htpasswd >/dev/null; then
    htpasswd -Bbn "$REG_USER" "$REG_PASS" >"$WORK/auth/htpasswd"
else
    docker run --rm --entrypoint htpasswd httpd:2-alpine -Bbn "$REG_USER" "$REG_PASS" >"$WORK/auth/htpasswd"
    docker rmi httpd:2-alpine >/dev/null 2>&1 || true
fi

pull() { for _ in 1 2 3; do docker pull -q "$1" >/dev/null && return 0; sleep 3; done; return 1; }
pull "$REGISTRY_IMAGE"
# Builds keep their base image in the build cache, so pull it to have an unlabelled image the prune must keep.
pull "$BUSYBOX"
docker run -d --name skt-registry-auth -p "$AUTH_REG:5000" -v "$WORK/auth:/auth:ro" \
    -e REGISTRY_AUTH=htpasswd -e REGISTRY_AUTH_HTPASSWD_REALM=test \
    -e REGISTRY_AUTH_HTPASSWD_PATH=/auth/htpasswd "$REGISTRY_IMAGE" >/dev/null
docker run -d --name skt-registry-open -p "$OPEN_REG:5000" "$REGISTRY_IMAGE" >/dev/null
for _ in $(seq 30); do
    curl -s -o /dev/null "http://$AUTH_REG/v2/" && curl -fs -o /dev/null "http://$OPEN_REG/v2/" && break
    sleep 1
done

echo "== Building and pushing the images"
build() { docker build -q --label "$LABEL" -t "$1" "${@:2}" >/dev/null; }
build "$AUTH_REG/toy/app:v1" --build-arg VERSION=v1 "$HERE/images/app"
build "$AUTH_REG/toy/app:v2" --build-arg VERSION=v2 "$HERE/images/app"
build "$AUTH_REG/toy/app:v3" --build-arg VERSION=v3 --build-arg HEALTHY=no "$HERE/images/app"
build "$AUTH_REG/toy/data:1" "$HERE/images/data"
docker tag "$AUTH_REG/toy/app:v1" "$OPEN_REG/toy/app:v1"

echo "$REG_PASS" | DOCKER_CONFIG="$WORK/push-docker" docker login "$AUTH_REG" -u "$REG_USER" --password-stdin >/dev/null
digest_of() {
    local ref=$1 repo=${1%:*}
    DOCKER_CONFIG="$WORK/push-docker" docker push -q "$ref" >/dev/null
    docker image inspect --format '{{range .RepoDigests}}{{println .}}{{end}}' "$ref" | grep "^$repo@" | head -1
}
APP_V1=$(digest_of "$AUTH_REG/toy/app:v1")
APP_V2=$(digest_of "$AUTH_REG/toy/app:v2")
APP_V3=$(digest_of "$AUTH_REG/toy/app:v3")
DATA=$(digest_of "$AUTH_REG/toy/data:1")
OPEN_V1=$(digest_of "$OPEN_REG/toy/app:v1")
rm -rf "$WORK/push-docker"
# Remove the local copies, so the deploys really pull.
docker rmi "$AUTH_REG/toy/app:v1" "$AUTH_REG/toy/app:v2" "$AUTH_REG/toy/app:v3" "$AUTH_REG/toy/data:1" \
    "$OPEN_REG/toy/app:v1" >/dev/null
for ref in "$APP_V1" "$APP_V2" "$APP_V3" "$DATA" "$OPEN_V1"; do
    [[ $ref =~ @sha256:[a-f0-9]{64}$ ]] || { echo "No digest for an image: '$ref'" >&2; exit 1; }
done

echo "== Writing the vault files and variables"
head -c 24 /dev/urandom | base64 >"$WORK/vault-password"
vault() {
    printf 'MESSAGE=%s\n' "$2" >"$WORK/$1"
    uvx --from "$ANSIBLE_CORE" ansible-vault encrypt --vault-password-file "$WORK/vault-password" "$WORK/$1" >/dev/null
}
vault app-one.env.vault "from release one"
vault app-two.env.vault "from release two"

images() { printf '{"compose_deploy_images": {"APP_IMAGE": "%s", "DATA_IMAGE": "%s"}}' "$1" "$DATA"; }

cat >"$WORK/common.yml" <<EOF
compose_deploy_path: $WORK/deploy
compose_deploy_project_name: $PROJECT
compose_deploy_files:
  - {src: $HERE/project/compose.yml, dest: compose.yml}
  - {src: $HERE/project/state/, dest: state/}
compose_deploy_env_src: $WORK/app-one.env.vault
compose_deploy_compose_vars:
  RUN_USER: "$(id -u):$(id -g)"
  APP_PORT: "$APP_PORT"
compose_deploy_registries:
  - {host: "$AUTH_REG", username: $REG_USER, password: "$REG_PASS"}
compose_deploy_data_services: [data]
compose_deploy_migrate:
  service: app
  command: [sh, -c, "grep -qx \"\$(cat /www/version)\" /state/migrations.log 2>/dev/null && echo nothing to do || cat /www/version >> /state/migrations.log"]
  unchanged_output: nothing to do
compose_deploy_services: [app]
compose_deploy_wait_timeout: 30
compose_deploy_health_urls: ["http://127.0.0.1:$APP_PORT/health"]
compose_deploy_health_retries: 5
compose_deploy_health_delay: 1
compose_deploy_keep_releases: 3
compose_deploy_lock_note: "compose_deploy test"
compose_deploy_hook_before_pull: $HERE/hooks/before_pull.yml
compose_deploy_hook_before_start: $HERE/hooks/before_start.yml
compose_deploy_hook_after_migrate: $HERE/hooks/after_migrate.yml
compose_deploy_hook_switch_traffic: $HERE/hooks/switch_traffic.yml
compose_deploy_hook_after_healthy: $HERE/hooks/after_healthy.yml
compose_deploy_hook_on_failure: $HERE/hooks/on_failure.yml
test_markers: $WORK/markers.log
EOF

cat >"$WORK/open.yml" <<EOF
compose_deploy_path: $WORK/open-deploy
compose_deploy_project_name: $OPEN_PROJECT
compose_deploy_files:
  - {src: $HERE/project/open/compose.yml, dest: compose.yml}
compose_deploy_images:
  APP_IMAGE: "$OPEN_V1"
compose_deploy_compose_vars:
  APP_PORT: "$OPEN_APP_PORT"
compose_deploy_services: [app]
compose_deploy_wait_timeout: 30
compose_deploy_health_urls: ["http://127.0.0.1:$OPEN_APP_PORT/version"]
compose_deploy_health_retries: 5
compose_deploy_health_delay: 1
EOF

D=$WORK/deploy
R=$D/.releases

echo "== 1. First deploy, version one"
rc=$(deploy first -e "@$WORK/common.yml" -e "$(images "$APP_V1")")
check "the deploy succeeds" [ "$rc" = 0 ]
check "the app serves version one" served "$APP_PORT" v1
check "the migrate command ran once" [ "$(cat "$D/state/migrations.log")" = v1 ]
check "the hooks ran in order" [ "$(markers first)" = "before_pull before_start after_migrate switch_traffic after_healthy" ]
check ".env holds the image and the compose variables" grep -qx "APP_IMAGE='$APP_V1'" "$D/.env"
check ".env names the project and files" grep -qx "COMPOSE_PROJECT_NAME='$PROJECT'" "$D/.env"
check "the env file is decrypted" grep -qx "MESSAGE=from release one" "$D/app.env"
check "the env file has mode 0600" [ "$(stat -c %a "$D/app.env")" = 600 ]
check "compose by hand in the folder finds the project" \
    bash -c "cd '$D' && [ \"\$(docker compose exec -T app printenv MESSAGE)\" = 'from release one' ]"
check "the lock is released" [ ! -e "$D/.deploy-lock" ]
check "the release is recorded as current" [ "$(record current "['images']['APP_IMAGE']")" = "$APP_V1" ]
check "the record holds the env file's checksum" \
    [ "$(record current "['env_sha256']")" = "$(sha256sum "$D/app.env" | cut -d' ' -f1)" ]
check "there is no previous release yet" [ ! -e "$R/previous" ]
check "no throwaway Docker folder is left" no_throwaway_left
check "the registry password is not in the output" bash -c "! grep -q '$REG_PASS' '$WORK/logs/first.log'"
FIRST_ID=$(record current "['id']")

echo "== 2. Second deploy, version two"
rc=$(deploy second -e "@$WORK/common.yml" -e "$(images "$APP_V2")" -e "compose_deploy_env_src=$WORK/app-two.env.vault")
check "the deploy succeeds" [ "$rc" = 0 ]
check "the app serves version two" served "$APP_PORT" v2
check "the migrate command ran again" [ "$(paste -sd' ' "$D/state/migrations.log")" = "v1 v2" ]
check "the new env file is in place" grep -qx "MESSAGE=from release two" "$D/app.env"
check "current is version two" [ "$(record current "['images']['APP_IMAGE']")" = "$APP_V2" ]
check "previous is the first release" [ "$(record previous "['id']")" = "$FIRST_ID" ]
SECOND_ID=$(record current "['id']")

echo "== 3. The lock refuses a second deploy while held"
mkdir "$D/.deploy-lock"
echo "Held by another test deploy." >"$D/.deploy-lock/owner"
rc=$(deploy locked -e "@$WORK/common.yml" -e "$(images "$APP_V1")")
check "the deploy fails" [ "$rc" = 1 ]
check "it says who holds the lock" in_log locked "Held by another test deploy."
check "it says the lock is never removed automatically" in_log locked "never removed automatically"
check "the lock is still there" [ -f "$D/.deploy-lock/owner" ]
check "no hook ran" [ -z "$(markers locked)" ]
check "no failure marker is written, since nothing changed" [ ! -e "$R/failed" ]
check "the app still serves version two" served "$APP_PORT" v2
rm -r "$D/.deploy-lock"

echo "== 4. A failed deploy: version three never becomes healthy"
rc=$(deploy broken -e "@$WORK/common.yml" -e "$(images "$APP_V3")" -e "compose_deploy_env_src=$WORK/app-two.env.vault")
check "the deploy fails" [ "$rc" = 1 ]
check "it names the step that failed" in_log broken 'failed at "Start and wait for app"'
check "the on_failure hook ran, and switch_traffic did not" \
    [ "$(markers broken)" = "before_pull before_start after_migrate on_failure" ]
check "the recent logs of the failed service are printed" in_log broken "serving v3"
check "the failure says why compose stopped" in_log broken "skt-toy-app-1 is unhealthy"
check "the lock is released" [ ! -e "$D/.deploy-lock" ]
check "nothing is recorded: current is still version two" [ "$(record current "['id']")" = "$SECOND_ID" ]
check "the failure marker names the step" [ "$(record failed "['step']")" = "Start and wait for app" ]
check "no throwaway Docker folder is left" no_throwaway_left
BROKEN_ID=$(record failed "['release_id']")

echo "== 5. Going back right after a failed deploy lands on the last release that worked"
# The images and env file given here are other ones, to show going back takes the recorded ones instead.
rc=$(deploy back -e "@$WORK/common.yml" -e "$(images "$APP_V1")" -e '{"compose_deploy_rollback": true}')
check "going back succeeds" [ "$rc" = 0 ]
check "the app serves version two, the last that worked" served "$APP_PORT" v2
check "the env file of release two is in place" grep -qx "MESSAGE=from release two" "$D/app.env"
check "it did not migrate" [ "$(paste -sd' ' "$D/state/migrations.log")" = "v1 v2 v3" ]
check "the hooks ran without after_migrate" [ "$(markers back)" = "before_pull before_start switch_traffic after_healthy" ]
check "the record went back to release two" [ "$(record current "['rollback_to']")" = "$SECOND_ID" ]
check "the record replaced the failed release" [ "$(record current "['rollback_of']")" = "$BROKEN_ID" ]
REASON=$(record current "['rollback_reason']")
check "the record says why" grep -qF "release $BROKEN_ID failed at \"Start and wait for app\"" <<<"$REASON"
check "the record says it did not migrate" [ "$(record current "['migrated']")" = False ]
check "previous is release two" [ "$(record previous "['id']")" = "$SECOND_ID" ]
check "the failure marker is removed" [ ! -e "$R/failed" ]
BACK_ID=$(record current "['id']")

echo "== 5b. A successful deploy removes the failure marker"
rc=$(deploy broken-again -e "@$WORK/common.yml" -e "$(images "$APP_V3")")
check "a broken deploy fails again" [ "$rc" = 1 ]
check "it leaves the failure marker" [ -f "$R/failed" ]
rc=$(deploy one-again -e "@$WORK/common.yml" -e "$(images "$APP_V1")")
check "deploying version one succeeds" [ "$rc" = 0 ]
check "the app serves version one" served "$APP_PORT" v1
check "the failure marker is removed" [ ! -e "$R/failed" ]
ONE_AGAIN_ID=$(record current "['id']")

echo "== 5c. Going back with no failure lands on the release before"
rc=$(deploy back-again -e "@$WORK/common.yml" -e "$(images "$APP_V1")" -e '{"compose_deploy_rollback": true}')
check "going back succeeds" [ "$rc" = 0 ]
check "the app serves version two" served "$APP_PORT" v2
check "the env file of that release is back" grep -qx "MESSAGE=from release two" "$D/app.env"
check "the record went back to the release before" [ "$(record current "['rollback_to']")" = "$BACK_ID" ]
check "the record replaced version one" [ "$(record current "['rollback_of']")" = "$ONE_AGAIN_ID" ]
REASON=$(record current "['rollback_reason']")
check "the record says why" [ "$REASON" = "Going back to the release before $ONE_AGAIN_ID." ]
check "previous is version one" [ "$(record previous "['id']")" = "$ONE_AGAIN_ID" ]

echo "== 6. Pruning removes only images with the project's label, and old records go"
printf 'FROM %s\n' "$BUSYBOX" | docker build -q --label "$LABEL" -t skt-decoy-labelled:1 - >/dev/null
printf 'FROM %s\n' "$BUSYBOX" | docker build -q --label server-kit.test-other=keep -t skt-decoy-plain:1 - >/dev/null
rc=$(deploy prune -e "@$WORK/common.yml" -e "$(images "$APP_V2")" -e "compose_deploy_env_src=$WORK/app-two.env.vault" \
    -e '{"compose_deploy_prune_filters": ["label=server-kit.test=compose-deploy"]}')
check "the deploy succeeds" [ "$rc" = 0 ]
check "the app serves version two" served "$APP_PORT" v2
check "an unused image with the label is removed" bash -c "! docker image inspect skt-decoy-labelled:1"
check "the unused versions one and three are removed" \
    bash -c "! docker image inspect '$APP_V1' && ! docker image inspect '$APP_V3'"
check "an unused image without the label stays" docker image inspect skt-decoy-plain:1
check "busybox, which has no label, stays" docker image inspect "$BUSYBOX"
check "the images in use stay" docker image inspect "$APP_V2" "$DATA"
check "three records are kept" [ "$(find "$R" -name '*.json' | wc -l)" = 3 ]
check "three env copies are kept" [ "$(find "$R" -name '*.env' | wc -l)" = 3 ]
check "the first record is gone" [ ! -e "$R/$FIRST_ID.json" ]
docker rmi skt-decoy-plain:1 >/dev/null

echo "== 6b. Deploying the same version again changes no container"
status_of() { grep -A3 "TASK \[.*: $2\]" "$WORK/logs/$1.log" | grep -qE "^$3: \[target\]"; }
rc=$(deploy repeat -e "@$WORK/common.yml" -e "$(images "$APP_V2")" -e "compose_deploy_env_src=$WORK/app-two.env.vault")
check "the deploy succeeds" [ "$rc" = 0 ]
check "the pull reports no new image" status_of repeat "Report whether the pull brought new images" ok
check "the migrate command reports nothing to do" status_of repeat "Run the migrate command once" ok
check "starting the app reports no change" status_of repeat "Start and wait for app" ok
check "the files and .env report no change" status_of repeat "Write the images and compose variables to .env.*" ok
check "the migration did not run twice" [ "$(paste -sd' ' "$D/state/migrations.log")" = "v1 v2 v3" ]

echo "== 7. require_digest refuses an image given by tag"
rc=$(deploy tagged -e "@$WORK/common.yml" -e '{"compose_deploy_images": {"APP_IMAGE": "'"$AUTH_REG"'/toy/app:v1", "DATA_IMAGE": "'"$DATA"'"}}')
check "the deploy fails" [ "$rc" = 1 ]
check "it says the image must be given by digest" in_log tagged "must end in @sha256"
check "it stopped before the lock and the hooks" [ -z "$(markers tagged)" ]
check "no failure marker is written" [ ! -e "$R/failed" ]
check "the app still serves version two" served "$APP_PORT" v2

echo "== 8. A wrong registry password fails the deploy cleanly"
rc=$(deploy password -e "@$WORK/common.yml" -e "$(images "$APP_V1")" \
    -e '{"compose_deploy_registries": [{"host": "'"$AUTH_REG"'", "username": "'"$REG_USER"'", "password": "wrong"}]}')
check "the deploy fails" [ "$rc" = 1 ]
check "it says which registry refused the sign in" in_log password "Could not sign in to $AUTH_REG (.*Unauthorized"
check "the wrong password is not in the output" bash -c "! grep -q '\"wrong\"' '$WORK/logs/password.log'"
check "the on_failure hook ran" [ "$(markers password)" = "before_pull on_failure" ]
check "the failure marker names the sign in step" [ "$(record failed "['step']")" = "Stop when a sign in failed" ]
check "the lock is released" [ ! -e "$D/.deploy-lock" ]
check "no throwaway Docker folder is left" no_throwaway_left
check "the app still serves version two" served "$APP_PORT" v2

echo "== 9. A project with no registries, no env file, no migrate and no hooks"
rc=$(deploy open -e "@$WORK/open.yml")
check "the deploy succeeds" [ "$rc" = 0 ]
check "the app serves version one" served "$OPEN_APP_PORT" v1
check "no app.env was written" [ ! -e "$WORK/open-deploy/app.env" ]
check "the release is recorded without an env file" \
    [ "$(python3 -c "import json; print(json.load(open('$WORK/open-deploy/.releases/current'))['env_copy'])")" = "" ]
check "the first project is untouched" served "$APP_PORT" v2

echo "== 10. A container left created by a failed start is made again"
# The app moves to a port another container holds, so its new container is created but cannot start.
# Started again as it is, Docker would run it without publishing the port.
TAKEN_PORT=18082
moved() {
    printf '{"compose_deploy_compose_vars": {"RUN_USER": "%s", "APP_PORT": "%s"}, "compose_deploy_health_urls": ["%s"]}' \
        "$(id -u):$(id -g)" "$TAKEN_PORT" "http://127.0.0.1:$TAKEN_PORT/health"
}
state_of() { docker inspect --format '{{.State.Status}}' "$1"; }
docker exec --user 0 "$PROJECT-app-1" sh -c 'echo kept > /keep/marker'
DATA_STARTED=$(docker inspect --format '{{.State.StartedAt}}' "$PROJECT-data-1")
docker run -d --name skt-port-holder -p "127.0.0.1:$TAKEN_PORT:8080" "$BUSYBOX" sleep 600 >/dev/null
rc=$(deploy port-taken -e "@$WORK/common.yml" -e "$(images "$APP_V2")" -e "compose_deploy_env_src=$WORK/app-two.env.vault" \
    -e "$(moved)")
check "the deploy fails" [ "$rc" = 1 ]
check "it says the port is taken" in_log port-taken "port is already allocated"
check "the app's new container is left created" [ "$(state_of "$PROJECT-app-1")" = created ]
docker rm --force skt-port-holder >/dev/null
rc=$(deploy port-free -e "@$WORK/common.yml" -e "$(images "$APP_V2")" -e "compose_deploy_env_src=$WORK/app-two.env.vault" \
    -e "$(moved)")
check "the next deploy succeeds" [ "$rc" = 0 ]
check "it names the container it made again" status_of port-free "Make again, keeping their volumes, $PROJECT-app-1" changed
check "it removed no container" status_of port-free "Remove the containers that never started.*" skipping
check "the app answers on its port" served "$TAKEN_PORT" v2
check "the data in the app's anonymous volume is kept" [ "$(docker exec "$PROJECT-app-1" cat /keep/marker)" = kept ]
check "the data service, which was running, was not touched" \
    [ "$(docker inspect --format '{{.State.StartedAt}}' "$PROJECT-data-1")" = "$DATA_STARTED" ]
rc=$(deploy port-again -e "@$WORK/common.yml" -e "$(images "$APP_V2")" -e "compose_deploy_env_src=$WORK/app-two.env.vault" \
    -e "$(moved)")
check "a deploy with nothing left created makes nothing again" \
    status_of port-again "Make again, keeping their volumes.*" skipping
check "and the app is left running" status_of port-again "Start and wait for app" ok

echo
echo "Passed: $PASSED. Failed: $FAILED. Logs of each run were in $WORK/logs."
if [ "$FAILED" -gt 0 ] && [ -n "${KEEP_LOGS:-}" ]; then
    cp -r "$WORK/logs" "$KEEP_LOGS"
    echo "Copied the logs to $KEEP_LOGS."
fi
[ "$FAILED" = 0 ]
