#!/bin/sh
# Install the latest (or specified) static Linux zctr binary from GitHub Releases.
set -eu

repo="alexrios/zctr"
install_dir="${ZCTR_INSTALL_DIR:-$HOME/.local/bin}"

os=$(uname -s)
if [ "$os" != "Linux" ]; then
    printf 'zctr: unsupported OS: %s (Linux only)\n' "$os" >&2
    exit 1
fi

machine=$(uname -m)
case "$machine" in
    x86_64|amd64) arch=amd64 ;;
    aarch64|arm64) arch=arm64 ;;
    *)
        printf 'zctr: unsupported architecture: %s\n' "$machine" >&2
        exit 1
        ;;
esac

for tool in curl tar sha256sum; do
    if ! command -v "$tool" >/dev/null 2>&1; then
        printf 'zctr: missing required tool: %s\n' "$tool" >&2
        exit 1
    fi
done

if [ -n "${ZCTR_VERSION:-}" ]; then
    tag="v${ZCTR_VERSION#v}"
    base_url="https://github.com/${repo}/releases/download/${tag}"
else
    base_url="https://github.com/${repo}/releases/latest/download"
fi

work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT INT TERM

curl -fsSL -o "$work/checksums.txt" "${base_url}/checksums.txt"

archive=$(awk -v suffix="_linux_${arch}.tar.gz" '
    NF == 2 && substr($2, length($2) - length(suffix) + 1) == suffix {
        print $2
        exit
    }
' "$work/checksums.txt")

if [ -z "$archive" ]; then
    printf 'zctr: could not find linux/%s archive in checksums.txt\n' "$arch" >&2
    exit 1
fi

curl -fsSL -o "$work/$archive" "${base_url}/${archive}"
(cd "$work" && sha256sum --ignore-missing --check checksums.txt)

mkdir -p "$install_dir"
candidate=$(mktemp "$install_dir/.zctr.XXXXXXXX")
trap 'rm -rf -- "$work" "$candidate"' EXIT INT TERM
tar -xOzf "$work/$archive" zctr > "$candidate"
chmod 0755 "$candidate"
mv -f "$candidate" "$install_dir/zctr"
trap 'rm -rf -- "$work"' EXIT INT TERM

printf 'Installed %s to %s/zctr\n' "$archive" "$install_dir"
case ":${PATH:-}:" in
    *:"$install_dir":*) ;;
    *) printf 'Add %s to your PATH to run zctr directly.\n' "$install_dir" ;;
esac
