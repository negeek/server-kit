#!/usr/bin/env bash
# Tests the vps_bootstrap role for real against a throwaway Ubuntu 24.04 server in a container.
#
# Needs docker, ssh, ssh-keygen and uv's uvx. Runs Ansible with ansible-core 2.22.0 through uvx.
# The container runs privileged, so systemd, Docker and ufw work inside it. Two things are global to
# the machine and must not reach your computer, so the test stands in for them:
#   - swap: "swapon" is replaced by a script that records what would be turned on;
#   - vm.swappiness: a plain file is mounted over it inside the container.
#
# Usage: tests/vps_bootstrap/run.sh
#   KEEP=1          keep the container and the work folder at the end, to look around
#   REMOVE_IMAGE=1  also remove the test image at the end
#   WORK_DIR=path   folder for keys, inventory and logs (a new temporary folder by default)
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
IMAGE="server-kit-test-ubuntu:24.04"
NAME="server-kit-test-$$"
WORK="${WORK_DIR:-$(mktemp -d)}"
mkdir -p "$WORK/logs"
ANSIBLE_PLAYBOOK=(uvx --from ansible-core==2.22.0 ansible-playbook)
SSH_BASE=(ssh -o BatchMode=yes -o StrictHostKeyChecking=yes -o "UserKnownHostsFile=$WORK/known_hosts"
          -o IdentitiesOnly=yes -o ControlPath=none -o ConnectTimeout=10)
PASSED=0
FAILED=0

cleanup() {
    if [ "${KEEP:-0}" = 1 ]; then
        echo "Kept container $NAME and folder $WORK"
        return
    fi
    docker rm --force --volumes "$NAME" >/dev/null 2>&1 || true
    rm -rf "$WORK"
    if [ "${REMOVE_IMAGE:-0}" = 1 ]; then
        docker image rm "$IMAGE" >/dev/null 2>&1 || true
    fi
}
trap cleanup EXIT

pass() { PASSED=$((PASSED + 1)); echo "  pass: $1"; }
fail() { FAILED=$((FAILED + 1)); echo "  FAIL: $1"; }

# check "what is checked" command...: passes when the command succeeds.
check() {
    local what="$1"; shift
    if "$@" >/dev/null 2>&1; then pass "$what"; else fail "$what"; fi
}

on_server() { docker exec "$NAME" bash -c "$1"; }

# play NAME ok|fail PLAYBOOK [ansible-playbook arguments]: runs a playbook, keeps its log, and checks
# whether it succeeded or failed as expected. Sets CHANGED to the number of changed tasks.
play() {
    local name="$1" expect="$2" book="$3"; shift 3
    local log="$WORK/logs/$name.log" rc=0
    echo "== $name"
    (cd "$WORK" && ANSIBLE_COLLECTIONS_PATH="$WORK/collections" ANSIBLE_NOCOLOR=1 \
        "${ANSIBLE_PLAYBOOK[@]}" -i "$WORK/inventory.yml" -e "test_work=$WORK" "$HERE/$book" "$@") \
        >"$log" 2>&1 || rc=$?
    CHANGED="$(grep -E '^testserver +:' "$log" | tail -n 1 | sed -E 's/.*changed=([0-9]+).*/\1/')"
    if [ "$expect" = ok ] && [ "$rc" -eq 0 ]; then
        pass "$name ran (changed=$CHANGED)"
    elif [ "$expect" = fail ] && [ "$rc" -ne 0 ]; then
        pass "$name failed as expected"
    else
        fail "$name: exit code $rc, expected $expect. Log: $log"
        tail -n 40 "$log"
        PLAY_OK=0
        return
    fi
    PLAY_OK=1
}

log_has() { grep -q -- "$2" "$WORK/logs/$1.log"; }

# The authentication methods the SSH server offers before any key is tried.
offered_methods() {
    "${SSH_BASE[@]}" -v -o PreferredAuthentications=none -o PubkeyAuthentication=no -p "$PORT" \
        root@127.0.0.1 true 2>&1 | tr -d '\r' | sed -n 's/.*Authentications that can continue: //p' | head -n 1
}

fresh_login() { # KEY USER COMMAND
    "${SSH_BASE[@]}" -i "$WORK/$1" -p "$PORT" -l "$2" 127.0.0.1 "$3"
}

echo "Work folder: $WORK"
echo "== Build the test image"
docker build --quiet --tag "$IMAGE" --file "$HERE/Containerfile" "$HERE" >/dev/null

for key in admin operator deploy; do
    ssh-keygen -q -t ed25519 -N '' -C "server-kit-test-$key" -f "$WORK/$key"
done
mkdir -p "$WORK/collections/ansible_collections/negeek"
ln -s "$ROOT" "$WORK/collections/ansible_collections/negeek/server_kit"

# The key checks run on the controller only, so they need no server.
echo "== Public keys"
echo "all: {hosts: {localhost: {ansible_connection: local, ansible_python_interpreter: '{{ ansible_playbook_python }}'}}}" \
    >"$WORK/local.yml"
KEYS_LOG="$WORK/logs/public-keys.log"
if (cd "$WORK" && ANSIBLE_COLLECTIONS_PATH="$WORK/collections" ANSIBLE_NOCOLOR=1 \
    "${ANSIBLE_PLAYBOOK[@]}" -i "$WORK/local.yml" "$HERE/keys.yml") >"$KEYS_LOG" 2>&1; then
    while read -r line; do pass "$line"; done < <(sed -n 's/^ *"msg": "\(.*\)"$/\1/p' "$KEYS_LOG")
else
    fail "the public key cases. Log: $KEYS_LOG"
    grep -E 'Expected|ERROR' "$KEYS_LOG" | tail -n 20
fi

echo "== Start the test server"
docker run --detach --name "$NAME" --privileged --cgroupns=private \
    --tmpfs /run --tmpfs /run/lock --volume /var/lib/docker --volume /var/lib/containerd \
    --publish 127.0.0.1::22 "$IMAGE" >/dev/null
PORT="$(docker port "$NAME" 22/tcp | head -n 1 | sed 's/.*://')"

# Ansible logs in as root with the admin key, like a new server. The role adds the operator key.
docker exec -i "$NAME" bash -c 'mkdir -p /root/.ssh && chmod 700 /root/.ssh && cat > /root/.ssh/authorized_keys && chmod 600 /root/.ssh/authorized_keys' <"$WORK/admin.pub"

# Swap and vm.swappiness are global to the machine: stand-ins keep the test off your computer's.
docker exec -i "$NAME" bash -c 'cat > /usr/local/sbin/swapon && chmod 755 /usr/local/sbin/swapon' <<'SHIM'
#!/bin/sh
# Test stand-in for swapon: records the swap it is asked to turn on instead of turning it on.
state=/var/lib/server-kit-test-swaps
if [ "$1" = --show ]; then
    [ -s "$state" ] && cat "$state"
    exit 0
fi
echo "$1 file 256M 0B -2" >> "$state"
SHIM
on_server 'echo 60 > /var/lib/server-kit-test-swappiness && mount --bind /var/lib/server-kit-test-swappiness /proc/sys/vm/swappiness'

# An existing app folder with a file owned by root, and Docker settings the role must keep.
on_server 'mkdir -p /srv/app/data && touch /srv/app/data/file && mkdir -p /etc/docker && echo "{\"debug\": false, \"log-opts\": {\"labels\": \"app\"}}" > /etc/docker/daemon.json'

for _ in $(seq 1 30); do
    ssh-keyscan -p "$PORT" 127.0.0.1 >"$WORK/known_hosts" 2>/dev/null || true
    if grep -q ssh-ed25519 "$WORK/known_hosts"; then break; fi
    sleep 1
done
grep -q ssh-ed25519 "$WORK/known_hosts" || { echo "The test server's SSH did not start."; exit 1; }

cat >"$WORK/inventory.yml" <<EOF
all:
  hosts:
    testserver:
      ansible_host: 127.0.0.1
      ansible_port: $PORT
      ansible_user: root
      ansible_ssh_private_key_file: $WORK/admin
      ansible_ssh_common_args: -o UserKnownHostsFile=$WORK/known_hosts -o StrictHostKeyChecking=yes -o IdentitiesOnly=yes
      ansible_python_interpreter: /usr/bin/python3
EOF

echo "== Before the role"
check "the server offers password logins at first" bash -c "[[ '$(offered_methods)' == *password* ]]"

play "missing input" fail missing_input.yml
check "a missing required variable is named" log_has "missing input" "vps_bootstrap_deploy_keys"

play "placeholder operator key" fail converge.yml -e "vps_bootstrap_operator_key='ssh-ed25519 REPLACE_WITH_YOUR_PUBLIC_KEY'"
check "the placeholder key is refused by name" \
    log_has "placeholder operator key" "vps_bootstrap_operator_key is not a well formed OpenSSH public key"
check "root's keys were not changed" on_server "! grep -q REPLACE_WITH_YOUR_PUBLIC_KEY /root/.ssh/authorized_keys"
check "nothing was installed or created" bash -c "! docker exec $NAME test -e /usr/bin/docker && ! docker exec $NAME id deploy"

play "too old Ubuntu" fail converge.yml -e vps_bootstrap_min_ubuntu=99.04
check "the Ubuntu check explains itself" log_has "too old Ubuntu" "supports Ubuntu 99.04 or newer"

play "check mode on a new server" ok converge.yml --check
check "check mode installed nothing" bash -c "! docker exec $NAME test -e /usr/bin/docker"
check "check mode created no user" bash -c "! docker exec $NAME id deploy"

play "first run" ok converge.yml
[ "$PLAY_OK" = 1 ] || { echo "The first run failed, and the other tests need it."; exit 1; }
check "the first run made changes" test "$CHANGED" -gt 0

echo "== After the first run"
check "SSH offers key logins only" test "$(offered_methods)" = publickey
check "a password login is refused" bash -c "! ${SSH_BASE[*]} -o PreferredAuthentications=password,keyboard-interactive -o PubkeyAuthentication=no -p $PORT root@127.0.0.1 true"
check "sshd's effective settings are key only" on_server "sshd -T | grep -qx 'passwordauthentication no' && sshd -T | grep -qx 'authenticationmethods publickey' && sshd -T | grep -qxE 'permitrootlogin (prohibit-password|without-password)'"
check "the operator key logs in as root" fresh_login operator root true
check "the deploy key logs in as deploy and reaches Docker" fresh_login deploy deploy "docker info >/dev/null && docker compose version"
check "the admin key still works (keys are only added)" fresh_login admin root true
check "deploy is in the docker group" on_server "id -nG deploy | grep -qw docker"
check "Ubuntu's docker.io and docker-compose-v2 are installed" on_server "dpkg -s docker.io docker-compose-v2 >/dev/null"
check "the firewall is on and denies incoming by default" on_server "ufw status verbose | grep -q 'Status: active' && ufw status verbose | grep -q 'deny (incoming)'"
check "the firewall allows 22, 80 and 443" on_server "for p in 22 80 443; do ufw status | grep -qE \"^\$p/tcp +ALLOW\" || exit 1; done"
check "the rollback timer was stopped" bash -c "! docker exec $NAME systemctl is-active --quiet server-kit-firewall-rollback.timer"
check "a swap file was added" on_server "grep -q '^/server-kit-test.swap ' /var/lib/server-kit-test-swaps && [ \$(stat -c %a /server-kit-test.swap) = 600 ] && blkid -s TYPE -o value /server-kit-test.swap | grep -qx swap && grep -q '^/server-kit-test.swap none swap sw 0 0' /etc/fstab"
check "swappiness is 10, now and after reboots" on_server "[ \$(cat /proc/sys/vm/swappiness) = 10 ] && grep -qx 'vm.swappiness = 10' /etc/sysctl.d/60-server-kit-swap.conf"
check "security updates only" on_server "apt-config dump | grep '^Unattended-Upgrade::Allowed-Origins:: ' > /tmp/origins && [ -s /tmp/origins ] && ! grep -v -- -security /tmp/origins"
check "Docker's packages are kept out of automatic updates" on_server "apt-config dump | grep -qF 'Package-Blacklist:: \"^docker.io\$\"'"
check "no automatic reboot" on_server "apt-config dump | grep -qx 'Unattended-Upgrade::Automatic-Reboot \"false\";'"
check "Docker's settings were merged, not replaced" on_server "python3 -c 'import json; d = json.load(open(\"/etc/docker/daemon.json\")); assert d[\"debug\"] is False and d[\"log-opts\"] == {\"labels\": \"app\", \"max-size\": \"10m\", \"max-file\": \"3\"} and d[\"live-restore\"] is True'"
check "the reload applied live-restore" on_server "docker info --format '{{.LiveRestoreEnabled}}' | grep -qx true"
check "the network was created" on_server "docker network inspect server-kit-test"
check "an existing app folder is the deploy user's, inside too" on_server "[ \$(stat -c %U /srv/app/data/file) = deploy ]"
check "a new app folder was created for the deploy user" on_server "[ \$(stat -c %U /srv/new-app) = deploy ]"

echo "== A container runs, then the role runs again"
on_server "docker run --detach --name web --restart unless-stopped --publish 8080:80 busybox httpd -f -p 80 >/dev/null"
STARTED_BEFORE="$(on_server "docker inspect --format '{{.State.StartedAt}}' web")"
DOCKERD_BEFORE="$(on_server 'systemctl show --property=MainPID --value docker')"
play "second run" ok converge.yml
check "the second run changed nothing" test "$CHANGED" = 0
check "the second run warned about port 8080 skipping the firewall" log_has "second run" "web port 8080"
check "the container was not restarted" test "$(on_server "docker inspect --format '{{.State.StartedAt}}' web")" = "$STARTED_BEFORE"
check "Docker was not restarted" test "$(on_server 'systemctl show --property=MainPID --value docker')" = "$DOCKERD_BEFORE"

play "check mode on a set up server" ok converge.yml --check
check "check mode reports no changes" test "$CHANGED" = 0

echo "== Restart Docker only when asked"
play "restart docker" ok converge.yml -e vps_bootstrap_restart_docker=true
check "Docker was restarted, since its settings were newer" test "$(on_server 'systemctl show --property=MainPID --value docker')" != "$DOCKERD_BEFORE"
check "the container kept running through the restart (live-restore)" test "$(on_server "docker inspect --format '{{.State.StartedAt}}' web")" = "$STARTED_BEFORE"
check "a container created now gets the log limits" on_server "docker create --name probe busybox true >/dev/null && docker inspect --format '{{.HostConfig.LogConfig.Config}}' probe | grep -q 'max-size:10m'; status=\$?; docker rm probe >/dev/null; exit \$status"
play "restart docker again" ok converge.yml -e vps_bootstrap_restart_docker=true
check "a second run with restart on changed nothing" test "$CHANGED" = 0

echo "== The firewall rollback timer"
play "timer fires" ok timer.yml
on_server "ufw --force enable >/dev/null"

echo "== A firewall change that shuts the controller out is undone"
CONTROLLER_IP="$(fresh_login operator root 'echo $SSH_CONNECTION' | cut -d ' ' -f 1)"
on_server "ufw --force reset >/dev/null && ufw deny from $CONTROLLER_IP >/dev/null"
play "firewall lock out" fail converge.yml
check "the failure explains the firewall was undone" log_has "firewall lock out" "The firewall change was undone"
check "the firewall is off again" on_server "ufw status | grep -q 'Status: inactive'"
check "the rollback timer is gone" bash -c "! docker exec $NAME systemctl is-active --quiet server-kit-firewall-rollback.timer"
check "the controller can log in again" fresh_login operator root true
on_server "ufw delete deny from $CONTROLLER_IP >/dev/null"
play "firewall back on" ok converge.yml

echo "== Broken SSH settings are rolled back"
DROP_IN_BEFORE="$(on_server 'sha256sum /etc/ssh/sshd_config.d/00-server-kit.conf')"
play "sshd refuses the settings" fail converge.yml -e '{"vps_bootstrap_ssh_extra_lines": ["MaxAuthTries banana"]}'
check "the failure says the settings were rolled back" log_has "sshd refuses the settings" "The new SSH settings were rolled back"
check "the drop-in is back as it was" test "$(on_server 'sha256sum /etc/ssh/sshd_config.d/00-server-kit.conf')" = "$DROP_IN_BEFORE"
check "fresh logins still work" fresh_login operator root true

play "settings that lock everyone out" fail converge.yml -e '{"vps_bootstrap_ssh_extra_lines": ["DenyUsers root deploy"]}'
check "the lock out was caught by the fresh login after the reload" log_has "settings that lock everyone out" "Prove fresh logins still work after the reload"
check "the drop-in is back as it was" test "$(on_server 'sha256sum /etc/ssh/sshd_config.d/00-server-kit.conf')" = "$DROP_IN_BEFORE"
check "the operator logs in again" fresh_login operator root true
check "the deploy user logs in again" fresh_login deploy deploy true

echo "== Inputs that are refused"
on_server "mkdir -p /home/locked && chmod 750 /home/locked"
play "unreachable app folder" fail converge.yml -e '{"vps_bootstrap_app_dirs": [{"path": "/home/locked/app"}]}'
check "the failure names the folder the deploy user cannot reach" log_has "unreachable app folder" "cannot reach them"
play "root login off while logged in as root" fail converge.yml -e vps_bootstrap_permit_root_login=no
check "the role refuses before changing anything" log_has "root login off while logged in as root" "would lock it out"

play "last run" ok converge.yml
check "the server ends where it started: no changes" test "$CHANGED" = 0

echo
echo "Passed: $PASSED, failed: $FAILED. Logs: $WORK/logs (removed at exit unless KEEP=1)"
[ "$FAILED" -eq 0 ]
