#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
umask 077
version=v19.5.1
asset=omp-linux-musl-x64
sha=eedf4e827fe7baaecb1e7f06445b6ed2a02f0269fdbbd04d721542dd528443e1
root=$(cd "${TGOSKITS_ROOT:-..}" && pwd -P)
mkdir -p .cache
exec 9>.cache/prepare.lock
flock 9

# Let xtask resolve the workspace's image configuration. Reserve stdout
# for the exact image path consumed by run.sh.
base=$(cd "$root" && cargo xtask starry rootfs --arch x86_64 |
    awk '/^rootfs ready at / { sub(/^rootfs ready at /, ""); path=$0; next }
         { print > "/dev/stderr" }
         END { print path }')
if [[ $base != /* || ! -f $base ]]; then
    echo 'xtask did not report an existing absolute rootfs path' >&2
    exit 1
fi

tmp=$(mktemp -d .cache/tmp.XXXXXXXX)
trap 'rm -rf "$tmp"' EXIT
binary=.cache/omp-$version
verify() {
    printf '%s  %s\n' "$sha" "$1" | sha256sum --check --status
}
if [[ ! -f $binary ]] || ! verify "$binary"; then
    echo "Downloading OMP $version (missing or invalid cache)" >&2
    curl -fsSL --retry 3 -o "$tmp/$asset" \
        "https://github.com/can1357/oh-my-pi/releases/download/$version/$asset"
    if ! verify "$tmp/$asset"; then
        echo 'OMP download failed SHA-256 verification' >&2
        exit 1
    fi
    mv "$tmp/$asset" "$binary"
fi

# Different source trees and image directories must never share a mutable slot.
id=$(printf '%s\0%s\0%s' "$root" "$base" "$sha" | sha256sum)
image=.cache/starry-${id%% *}.img
if [[ $base -nt $image || scripts/prepare.sh -nt $image ]]; then
    chmod 755 "$binary"
    cp --sparse=always "$base" "$tmp/rootfs"
    # debugfs can exit successfully after a failed write. Verify the guest bytes.
    debugfs -w -R "write $binary /usr/bin/omp" "$tmp/rootfs" >&2
    debugfs -R 'cat /usr/bin/omp' "$tmp/rootfs" | cmp "$binary" - >&2
    mv "$tmp/rootfs" "$image"
fi
printf '%s/%s\n' "$PWD" "$image"
