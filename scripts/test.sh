#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
umask 077
harness=$PWD

suite=all
host_only=0
with_api=0
accel=auto
timeout_sec=300
boot_timeout_sec=120

usage() {
    cat <<'EOF'
Usage: scripts/test.sh [OPTIONS]
  --suite <all|00,01,...>   Suites to execute (default: all)
  --host-only               Run C syscall/PTY probes on host Linux as baseline
  --with-api                Inject .env API credentials via /dev/shm anonymous FD
  --kvm                     Force KVM QEMU config
  --tcg                     Force TCG QEMU config
  --timeout <sec>           Overall QEMU test timeout in seconds (default: 300)
  --boot-timeout <sec>      Boot-to-shell timeout in seconds (default: 120)
  -h, --help                Show this help
EOF
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --suite)
            [[ $# -ge 2 ]] || { echo 'Missing value for --suite' >&2; exit 2; }
            suite=$2
            shift 2
            ;;
        --suite=*)
            suite=${1#*=}
            shift
            ;;
        --host-only)
            host_only=1
            shift
            ;;
        --with-api)
            with_api=1
            shift
            ;;
        --kvm)
            accel=kvm
            shift
            ;;
        --tcg)
            accel=tcg
            shift
            ;;
        --timeout)
            [[ $# -ge 2 ]] || { echo 'Missing value for --timeout' >&2; exit 2; }
            timeout_sec=$2
            shift 2
            ;;
        --timeout=*)
            timeout_sec=${1#*=}
            shift
            ;;
        --boot-timeout)
            [[ $# -ge 2 ]] || { echo 'Missing value for --boot-timeout' >&2; exit 2; }
            boot_timeout_sec=$2
            shift 2
            ;;
        --boot-timeout=*)
            boot_timeout_sec=${1#*=}
            shift
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            echo "Unknown option: $1" >&2
            usage >&2
            exit 2
            ;;
    esac
done

invalid_env() {
    echo "Invalid .env: $1" >&2
    exit 1
}

read_config() {
    local line
    # Parse data only: never source .env or pass secrets through make.
    while IFS= read -r line || [[ -n $line ]]; do
        line=${line%$'\r'}
        case "$line" in
            ''|'#'*) ;;
            OMP_API=*) api=${line#*=} ;;
            OMP_BASE_URL=*) url=${line#*=} ;;
            OMP_MODEL=*) model=${line#*=} ;;
            OMP_API_KEY=*) key=${line#*=} ;;
            *) invalid_env 'expected OMP_API, OMP_BASE_URL, OMP_MODEL or OMP_API_KEY' ;;
        esac
    done < .env
    case "$api" in
        openai-completions|openai-responses|anthropic-messages) ;;
        *) invalid_env 'unsupported OMP_API' ;;
    esac
    [[ $url =~ ^https://[a-zA-Z0-9._-]+(:[0-9]+)?(/[^[:space:][:cntrl:]]*)?$ ]] ||
        invalid_env 'OMP_BASE_URL must be an HTTPS API root'
    [[ -n $model && $model != *[[:space:][:cntrl:]]* ]] || invalid_env 'missing or invalid OMP_MODEL'
    [[ -n $key && $key != '!'* && $key != *[[:space:][:cntrl:]]* ]] ||
        invalid_env 'missing or invalid OMP_API_KEY'
}

install_guest_file() {
    local src=$1 dest=$2
    debugfs -w -R "rm $dest" "$image" >/dev/null 2>&1 || true
    debugfs -w -R "write $src $dest" "$image" >&2
    debugfs -R "cat $dest" "$image" | cmp -s "$src" -
}

debugfs_mkdir_p() {
    local dir=$1
    debugfs -w -R "mkdir $dir" "$image" >/dev/null 2>&1 || true
}

inject_api_config() {
    local dir yaml=/proc/$$/fd/7
    local +x api='' url='' model='' key=''
    read_config

    if [[ $(stat -f -c %T /dev/shm) != tmpfs ]]; then
        echo 'API configuration requires a tmpfs at /dev/shm' >&2
        exit 1
    fi
    dir=$(mktemp -d /dev/shm/starry-omp-api.XXXXXXXX)
    exec 7<>"$dir/yaml"
    rm "$dir/yaml"
    rmdir "$dir"

    debugfs_mkdir_p /root/.omp
    debugfs_mkdir_p /root/.omp/agent
    url=${url//\'/\'\'}
    model=${model//\'/\'\'}
    key=${key//\'/\'\'}
    printf '%s\n' 'providers:' '  starry:' \
        "    baseUrl: '$url'" "    api: $api" "    apiKey: '$key'" \
        '    models:' "      - id: '$model'" "        name: '$model'" > "$yaml"
    unset key
    install_guest_file "$yaml" /root/.omp/agent/models.yml
    printf '%s\n' 'startup:' '  setupWizard: false' 'modelRoles:' \
        "  default: 'starry/$model'" > "$yaml"
    install_guest_file "$yaml" /root/.omp/agent/config.yml
    exec 7>&-
    echo 'OMP provider configured for this test boot: starry'
}

compile_probes() {
    local out_dir=$1 want_static=$2
    mkdir -p "$out_dir"

    local cc='' link_flags=()
    if command -v x86_64-linux-musl-gcc >/dev/null 2>&1; then
        cc=x86_64-linux-musl-gcc
        link_flags=(-static)
    elif command -v musl-gcc >/dev/null 2>&1; then
        cc=musl-gcc
        link_flags=(-static)
    elif command -v gcc >/dev/null 2>&1; then
        cc=gcc
        if [[ $want_static -eq 1 ]]; then
            link_flags=(-static)
        fi
    else
        echo 'No C compiler found (tried x86_64-linux-musl-gcc, musl-gcc, gcc)' >&2
        exit 1
    fi

    local sig="$cc ${link_flags[*]:-dynamic}"
    local prev_sig=''
    [[ -f $out_dir/.compiler ]] && prev_sig=$(<"$out_dir/.compiler")

    local src_sys=tests/probes/probe_syscalls.c
    local bin_sys=$out_dir/probe_syscalls
    if [[ $sig != "$prev_sig" || ! -x $bin_sys || $src_sys -nt $bin_sys ]]; then
        echo "Compiling $bin_sys with $sig" >&2
        "$cc" -Wall -Wextra -Werror -O2 -pthread "${link_flags[@]}" "$src_sys" -o "$bin_sys"
        chmod 755 "$bin_sys"
    fi

    local src_pty=tests/probes/probe_pty.c
    local bin_pty=$out_dir/probe_pty
    if [[ $sig != "$prev_sig" || ! -x $bin_pty || $src_pty -nt $bin_pty ]]; then
        echo "Compiling $bin_pty with $sig" >&2
        "$cc" -Wall -Wextra -Werror -O2 "${link_flags[@]}" "$src_pty" -o "$bin_pty"
        chmod 755 "$bin_pty"
    fi

    printf '%s\n' "$sig" > "$out_dir/.compiler"
}

timestamp=$(date +%Y%m%d-%H%M%S)
result_dir=$harness/.cache/results/$timestamp
mkdir -p "$result_dir"

if [[ $host_only -eq 1 ]]; then
    # Host baseline: prefer static musl if available, otherwise normal host gcc.
    probe_dir=.cache/probes-host
    compile_probes "$probe_dir" 0
    echo "Running host Linux syscall probe baseline..."
    rc=0
    "$probe_dir/probe_syscalls" --all | tee "$result_dir/host_syscalls.log" || rc=${PIPESTATUS[0]}
    echo "Running host Linux PTY probe smoke check..."
    pty_rc=0
    "$probe_dir/probe_pty" --cols 80 --rows 24 --timeout-ms 3000 -- /bin/sh -c 'echo pty_smoke_ok' \
        > "$result_dir/host_pty.log" 2>&1 || pty_rc=$?
    cat "$result_dir/host_pty.log"
    if [[ $rc -ne 0 || $pty_rc -ne 0 ]]; then
        exit 1
    fi
    exit 0
fi

probe_dir=.cache/probes
compile_probes "$probe_dir" 1

base_image=$(bash scripts/prepare.sh)
tmp_fallback_dir=''
using_shm_fd=0

cleanup() {
    if [[ -n $tmp_fallback_dir && -d $tmp_fallback_dir ]]; then
        rm -rf "$tmp_fallback_dir"
    fi
}
trap cleanup EXIT

if [[ $with_api -eq 1 && -e .env ]]; then
    if [[ ! -d /dev/shm || $(stat -f -c %T /dev/shm 2>/dev/null || true) != tmpfs ]]; then
        echo 'API configuration requires a tmpfs at /dev/shm' >&2
        exit 1
    fi
    shm_avail_kb=$(df -Pk /dev/shm | awk 'NR==2 { print $4 }')
    img_used_kb=$(du -sk "$base_image" | awk '{ print $1 }')
    if [[ ${shm_avail_kb:-0} -lt $((img_used_kb + 16384)) ]]; then
        echo "/dev/shm has insufficient free space (${shm_avail_kb:-0} KiB < $((img_used_kb + 16384)) KiB needed for unlinked rootfs; increase container shm_size)" >&2
        exit 1
    fi
    shm_dir=$(mktemp -d /dev/shm/starry-omp-test.XXXXXXXX)
    exec 8<>"$shm_dir/rootfs"
    rm "$shm_dir/rootfs"
    rmdir "$shm_dir"
    cp --sparse=always "$base_image" /proc/$$/fd/8
    image=/proc/$$/fd/8
    using_shm_fd=1
else
    tmp_fallback_dir=$(mktemp -d "$harness/.cache/test-img.XXXXXXXX")
    cp --sparse=always "$base_image" "$tmp_fallback_dir/rootfs.img"
    image=$tmp_fallback_dir/rootfs.img
    # Base rootfs + 304 MiB omp binary can leave < 10 MiB free; expand disposable test image for runtime extraction/DBs.
    if command -v resize2fs >/dev/null 2>&1 && command -v e2fsck >/dev/null 2>&1; then
        truncate -s +512M "$image"
        e2fsck -f -p "$image" >/dev/null 2>&1 || true
        resize2fs "$image" >/dev/null 2>&1 || true
    fi
fi

if [[ $with_api -eq 1 && -e .env ]]; then
    inject_api_config
fi

# Inject C probes and guest test suites into /opt/omp-tests inside the disposable image.
debugfs_mkdir_p /opt
debugfs_mkdir_p /opt/omp-tests
debugfs_mkdir_p /opt/omp-tests/bin
debugfs_mkdir_p /opt/omp-tests/suites

install_guest_file "$probe_dir/probe_syscalls" /opt/omp-tests/bin/probe_syscalls
install_guest_file "$probe_dir/probe_pty" /opt/omp-tests/bin/probe_pty

stage_dir=$(mktemp -d .cache/stage.XXXXXXXX)
trap 'rm -rf "$stage_dir"; cleanup' EXIT

if [[ -f tests/run-suite.sh ]]; then
    cp tests/run-suite.sh "$stage_dir/run-suite.sh"
    chmod 755 "$stage_dir/run-suite.sh"
    install_guest_file "$stage_dir/run-suite.sh" /opt/omp-tests/run-suite.sh
fi

if [[ -d tests/suites ]]; then
    shopt -s nullglob
    for sf in tests/suites/*.sh; do
        base=$(basename "$sf")
        cp "$sf" "$stage_dir/$base"
        chmod 755 "$stage_dir/$base"
        install_guest_file "$stage_dir/$base" "/opt/omp-tests/suites/$base"
    done
    shopt -u nullglob
fi
rm -rf "$stage_dir"

if [[ $accel == kvm ]]; then
    config=qemu-kvm-x86_64.toml
    echo 'QEMU: forced KVM acceleration'
elif [[ $accel == tcg ]]; then
    config=qemu-tcg-x86_64.toml
    echo 'QEMU: forced TCG software emulation'
else
    if timeout 5 qemu-system-x86_64 -machine q35,accel=kvm -cpu host \
        -S -nodefaults -display none -monitor stdio <<<quit >/dev/null 2>&1; then
        config=qemu-kvm-x86_64.toml
        echo 'QEMU: using KVM acceleration'
    else
        config=qemu-tcg-x86_64.toml
        echo 'QEMU: KVM unavailable, using TCG software emulation'
    fi
fi

tgoskits_root=$(cd "${TGOSKITS_ROOT:-..}" && pwd -P)

runner_args=(
    --tgoskits-root "$tgoskits_root"
    --qemu-config "$harness/configs/$config"
    --rootfs "$image"
    --suites "$suite"
    --result-dir "$result_dir"
    --timeout "$timeout_sec"
    --boot-timeout "$boot_timeout_sec"
)
if [[ $with_api -eq 1 ]]; then
    runner_args+=(--with-api)
fi

python3 "$harness/scripts/qemu_runner.py" "${runner_args[@]}"
