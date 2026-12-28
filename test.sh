set -euo pipefail
engine=$1
work=$(mktemp -d)
root="$work/rootfs"
export XDG_DATA_HOME="$work/data" XDG_CONFIG_HOME="$work/config"
export XDG_RUNTIME_DIR="$work/runtime" XDG_CACHE_HOME="$work/cache"
trap 'rm -rf -- "$work"' EXIT
mkdir -p "$root"/{bin,proc,dev,tmp}
cp "$(command -v busybox)" "$root/bin/"
run() {
    "$engine" run --rootfs "$root" /bin/busybox "$@"
}

test "$(run id -u)" = 0
test "$(run id -g)" = 0
test "$(run hostname)" = zctr
test "$(run sh -c 'echo $$')" = 1
test "$(run awk '{print $1,$2,$3}' /proc/self/uid_map)" = "0 $(id -u) 1"
test "$(run awk '{print $1,$2,$3}' /proc/self/gid_map)" = "0 $(id -g) 1"
test "$(run awk '/^CapEff:/{print $2}' /proc/self/status)" = 0000000000000000
test "$(run awk '/^NoNewPrivs:/{print $2}' /proc/self/status)" = 1
test "$(run readlink /proc/self/ns/net)" != "$(readlink /proc/self/ns/net)"
test "$(run echo 'a "quoted" argument')" = 'a "quoted" argument'
run sh -ec 'echo ok >/tmp/file; test -s /tmp/file; ! touch /file 2>/dev/null'
test ! -e "$root/file"
test ! -e "$root/tmp/file"
code=0
run sh -c 'exit 42' || code=$?
test "$code" = 42
code=0
message=$(unshare -Ur "$engine" run --rootfs "$root" /bin/busybox id 2>&1) || code=$?
test "$code" = 125
test "$message" = "zctr: RequiresUnprivilegedUser"
code=0
message=$(unshare -Ur "$engine" pull alpine 2>&1) || code=$?
test "$code" = 125
test "$message" = "zctr: RequiresUnprivilegedUser"
for command in images rmi gc ps logs stop rm; do
    code=0
    message=$(unshare -Ur "$engine" "$command" 2>&1) || code=$?
    test "$code" = 125
    test "$message" = "zctr: RequiresUnprivilegedUser"
done
echo "Rootless integration tests passed"
