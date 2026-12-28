# Live test against Docker Hub with a private, initially empty cache.
set -euo pipefail
engine=$1
cache=$(mktemp -d)
container=
cleanup() {
    if [[ -n "$container" ]]; then "$engine" rm -f "$container" >/dev/null 2>&1 || true; fi
    rm -rf -- "$cache"
}
trap cleanup EXIT
export XDG_CACHE_HOME=$cache
export XDG_DATA_HOME="$cache/data" XDG_CONFIG_HOME="$cache/config"
export XDG_RUNTIME_DIR="$cache/runtime"
image=docker.io/library/alpine:latest

code=0
message=$("$engine" run --pull=never alpine true 2>&1) || code=$?
test "$code" = 125
test "$message" = "zctr: ImageNotCached"

"$engine" run --rm "$image" uname -a
lowers=("$cache"/zctr/layers/v1/*/rootfs)
lower_state() {
    find "$cache"/zctr/layers/v1/*/rootfs -printf '%D %i %m %s %C@ %p\n' | LC_ALL=C sort
}
lower_state >"$cache/lowers"
pinned=$("$engine" pull alpine)
[[ "$pinned" =~ /library/alpine@sha256:[a-f0-9]{64}$ ]]
test "$("$engine" pull "$pinned")" = "$pinned"
sha256sum "$cache"/zctr/{blobs/sha256,refs}/* >"$cache/checksums"
for blob in "$cache"/zctr/blobs/sha256/*; do
    printf '%s  %s\n' "${blob##*/}" "$blob" | sha256sum --check --status
done

run() { "$engine" run --rm --userns=single --pull=never "$pinned" "$@"; }
test "$(run id -u)" = 0
test "$(run id -g)" = 0
test "$(run awk '{print $1,$2,$3}' /proc/self/uid_map)" = "0 $(id -u) 1"
test "$(run awk '{print $1,$2,$3}' /proc/self/gid_map)" = "0 $(id -g) 1"
test "$(run awk '/^CapEff:/{print $2}' /proc/self/status)" = 0000000000000000
test "$(run awk '/^NoNewPrivs:/{print $2}' /proc/self/status)" = 1
release=$(printf 'cat /etc/alpine-release\n' | run)
test -n "$release"
test "$release" = "$("$engine" run --pull=never alpine cat /etc/alpine-release)"
python3 tests/network.py "$engine" "$pinned"
run awk '$2 == "/" && $3 == "overlay" && $4 ~ /^rw,/ { ok=1 } END { exit !ok }' /proc/mounts
run sh -ec '
    echo changed >/etc/alpine-release
    test "$(cat /etc/alpine-release)" = changed
    rm /etc/issue
    test ! -e /etc/issue
    mkdir /opt/zctr
    cp /bin/busybox /opt/zctr/busybox
    /opt/zctr/busybox true
'
run sh -ec 'test -s /etc/issue && test ! -e /opt/zctr'
test "$release" = "$(run cat /etc/alpine-release)"
lower_state | cmp - "$cache/lowers"
sha256sum --check --status "$cache/checksums"
"$engine" images | grep -Fq "$pinned"
"$engine" rmi alpine
"$engine" gc | grep -Fq 'Reclaimed 0 bytes'
test "$release" = "$(run cat /etc/alpine-release)"
lower_state | cmp - "$cache/lowers"
container=$("$engine" run -d --name alpine-test --log-max-size=12 --log-max-files=2 --pull=never "$pinned" sh -ec '
    test "$(id -u)" = 0
    echo detached >/etc/alpine-release
    echo discard-me!
    echo from-stdout
    echo from-stderr >&2
    exec sleep 60
')
[[ "$container" =~ ^[0-9a-f]{32}$ ]]
"$engine" ps | grep -F "$container" | grep -Fq running
test "$release" = "$(run cat /etc/alpine-release)"
"$engine" rmi "$pinned"
"$engine" gc | grep -Fq 'active=1'
lower_state | cmp - "$cache/lowers"
test "$("$engine" logs alpine-test)" = $'from-stdout\nfrom-stderr'
test "$("$engine" stop -t 0 alpine-test)" = "$container"
"$engine" ps -a | grep -F "$container" | grep -Fq exited
test "$("$engine" logs -f "$container")" = $'from-stdout\nfrom-stderr'
test "$("$engine" rm "$container")" = "$container"
container=
"$engine" gc --dry-run | grep -Fq "layers=${#lowers[@]},"
"$engine" gc | grep -Fq "layers=${#lowers[@]},"
test -z "$(find "$cache/zctr" -type f -print -quit)"
echo "Rootless Alpine $release passed ($pinned)"
