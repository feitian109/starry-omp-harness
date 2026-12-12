#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
umask 077
harness=$PWD

invalid() {
    echo "Invalid .env: $1" >&2
    exit 1
}

read_config() {
    local line
    # Parse data only: never source the file or pass secrets through make.
    while IFS= read -r line || [[ -n $line ]]; do
        line=${line%$'\r'}
        case "$line" in
            ''|'#'*) ;;
            OMP_API=*) api=${line#*=} ;;
            OMP_BASE_URL=*) url=${line#*=} ;;
            OMP_MODEL=*) model=${line#*=} ;;
            OMP_API_KEY=*) key=${line#*=} ;;
            *) invalid 'expected OMP_API, OMP_BASE_URL, OMP_MODEL or OMP_API_KEY' ;;
        esac
    done < .env
    case "$api" in
        openai-completions|openai-responses|anthropic-messages) ;;
        *) invalid 'unsupported OMP_API' ;;
    esac
    [[ $url =~ ^https://[a-zA-Z0-9._-]+(:[0-9]+)?(/[^[:space:][:cntrl:]]*)?$ ]] ||
        invalid 'OMP_BASE_URL must be an HTTPS API root'
    [[ -n $model && $model != *[[:space:][:cntrl:]]* ]] || invalid 'missing or invalid OMP_MODEL'
    # OMP interprets a leading exclamation mark as a credential command.
    [[ -n $key && $key != '!'* && $key != *[[:space:][:cntrl:]]* ]] ||
        invalid 'missing or invalid OMP_API_KEY'
}

# Unlink both files before writing any data. The kernel frees them on the
# last close, including when this script is killed without running traps.
configure_image() {
    local dir yaml=/proc/$$/fd/7
    # Do not inherit exported values or pass credentials to child processes.
    local +x api='' url='' model='' key=''
    read_config

    if [[ $(stat -f -c %T /dev/shm) != tmpfs ]]; then
        echo 'API configuration requires a tmpfs at /dev/shm' >&2
        exit 1
    fi
    dir=$(mktemp -d /dev/shm/starry-omp.XXXXXXXX)
    exec 7<>"$dir/yaml" 8<>"$dir/rootfs"
    rm "$dir/yaml" "$dir/rootfs"
    rmdir "$dir"

    cp --sparse=always "$image" /proc/$$/fd/8
    image=/proc/$$/fd/8
    debugfs -w -R 'mkdir /root/.omp' "$image"
    debugfs -w -R 'mkdir /root/.omp/agent' "$image"
    # Escape single quotes in YAML scalars.
    url=${url//\'/\'\'}
    model=${model//\'/\'\'}
    key=${key//\'/\'\'}
    printf '%s\n' 'providers:' '  starry:' \
        "    baseUrl: '$url'" "    api: $api" "    apiKey: '$key'" \
        '    models:' "      - id: '$model'" "        name: '$model'" > "$yaml"
    unset key
    install_config "$yaml" models.yml
    printf '%s\n' 'startup:' '  setupWizard: false' 'modelRoles:' \
        "  default: 'starry/$model'" > "$yaml"
    install_config "$yaml" config.yml
    exec 7>&-
    echo 'OMP provider configured for this boot: starry'
}

install_config() {
    local dest=/root/.omp/agent/$2
    debugfs -w -R "write $1 $dest" "$image"
    debugfs -R "cat $dest" "$image" | cmp -s "$1" -
}

image=$(bash scripts/prepare.sh)
if [[ -e .env ]]; then
    configure_image
fi

# Probe KVM with a paused, diskless machine.
if timeout 5 qemu-system-x86_64 -machine q35,accel=kvm -cpu host \
    -S -nodefaults -display none -monitor stdio <<<quit >/dev/null 2>&1; then
    config=qemu-kvm-x86_64.toml
    echo 'QEMU: using KVM acceleration'
else
    config=qemu-tcg-x86_64.toml
    echo 'QEMU: KVM unavailable, using TCG software emulation'
fi

cd "${TGOSKITS_ROOT:-..}"
cargo xtask starry qemu --arch x86_64 \
    --qemu-config "$harness/configs/$config" \
    --rootfs "$image" --rootfs-write-policy discard 8>&-
