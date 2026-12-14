#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
umask 077

harness=$(pwd -P)
docker_bin=${DOCKER_BIN:-docker}
docker_image=${DOCKER_IMAGE:-ghcr.io/rcore-os/tgoskits-container:latest}
docker_shm_size=${DOCKER_SHM_SIZE:-2g}
docker_user=${DOCKER_USER:-auto}
docker_network=${DOCKER_NETWORK:-}

usage() {
    cat <<'EOF'
Usage: scripts/docker.sh <prepare|run|test|test-host|shell> [ARGS...]

Run starry-omp-harness commands inside an ephemeral TGOSKits container
(docker run --rm) without installing QEMU/Rust/musl/e2fsprogs on the host.

Environment variables:
  TGOSKITS_ROOT             Path to TGOSKits repository (default: ..)
  DOCKER_IMAGE              Container image (default: ghcr.io/rcore-os/tgoskits-container:latest)
  DOCKER_SHM_SIZE           /dev/shm size for anonymous rootfs FDs (default: 2g)
  DOCKER_USER               Container UID:GID (default: auto -> host uid:gid; set 0:0 for root)
  DOCKER_NETWORK            Optional docker --network value (auto-selects host on Linux localhost proxy)
  DOCKER_CARGO_HOME         Host dir mounted to CARGO_HOME (default: .cache/docker-cargo)
  DOCKER_IMAGES_CACHE       Host dir mounted to /tmp/tgosimages (default: .cache/tgosimages)
  DOCKER_ARGS               Extra arguments passed to docker run (word-split)
EOF
}

if [[ $# -lt 1 ]]; then
    usage >&2
    exit 2
fi

subcmd=$1
shift

case "$subcmd" in
    -h|--help|help)
        usage
        exit 0
        ;;
    prepare|run|test|test-host|shell) ;;
    *)
        echo "Unknown docker subcommand: $subcmd" >&2
        usage >&2
        exit 2
        ;;
esac

if ! command -v "$docker_bin" >/dev/null 2>&1; then
    echo "Docker CLI not found: $docker_bin" >&2
    exit 1
fi

need_tgoskits=1
if [[ $subcmd == test-host ]]; then
    need_tgoskits=0
fi

tgoskits_root=''
if [[ $need_tgoskits -eq 1 ]]; then
    tgoskits_input=${TGOSKITS_ROOT:-..}
    if [[ ! -d $tgoskits_input ]]; then
        echo "TGOSKITS_ROOT does not exist: $tgoskits_input" >&2
        echo "Specify it explicitly, e.g.: make docker-$subcmd TGOSKITS_ROOT=/path/to/tgoskits" >&2
        exit 1
    fi
    tgoskits_root=$(cd "$tgoskits_input" && pwd -P)
    if [[ ! -f $tgoskits_root/Cargo.toml ]]; then
        echo "TGOSKITS_ROOT does not look like a TGOSKits repository (missing Cargo.toml): $tgoskits_root" >&2
        echo "Specify it explicitly, e.g.: make docker-$subcmd TGOSKITS_ROOT=/path/to/tgoskits" >&2
        exit 1
    fi
fi

if [[ $docker_user == auto ]]; then
    docker_user="$(id -u):$(id -g)"
fi

if [[ $need_tgoskits -eq 1 && $docker_user != 0:0 && $docker_user != root && -d $tgoskits_root/target && ! -w $tgoskits_root/target ]]; then
    cat >&2 <<EOF
Error: $tgoskits_root/target is not writable by $(id -u):$(id -g) (likely owned by root from a previous container run).
Fix ownership once:
  sudo chown -R $(id -u):$(id -g) "$tgoskits_root/target"
Or run this command as root inside the container:
  DOCKER_USER=0:0 make docker-$subcmd TGOSKITS_ROOT="$tgoskits_root"
EOF
    exit 1
fi

# Pre-create host cache directories so docker does not create them as root.
cargo_cache=${DOCKER_CARGO_HOME:-$harness/.cache/docker-cargo}
images_cache=${DOCKER_IMAGES_CACHE:-$harness/.cache/tgosimages}
mkdir -p "$harness/.cache" "$cargo_cache" "$images_cache"

docker_cmd=(
    "$docker_bin" run --rm --init
    --shm-size="$docker_shm_size"
    --user "$docker_user"
    -e HOME=/tmp
    -e CARGO_HOME=/cache/cargo
    -v "$cargo_cache:/cache/cargo"
    -v "$images_cache:/tmp/tgosimages"
)

if [[ -t 0 && -t 1 ]]; then
    docker_cmd+=(-it)
elif [[ -t 0 ]]; then
    docker_cmd+=(-i)
fi

if [[ -e /dev/kvm ]]; then
    docker_cmd+=(--device /dev/kvm:/dev/kvm)
    if [[ $docker_user != 0:0 && $docker_user != root ]]; then
        if kvm_gid=$(stat -c '%g' /dev/kvm 2>/dev/null) && [[ -n $kvm_gid ]]; then
            docker_cmd+=(--group-add "$kvm_gid")
        fi
    fi
fi

# Support both nested (tgoskits/starry-omp-harness) and sibling directory layouts.
if [[ $need_tgoskits -eq 0 ]]; then
    docker_cmd+=(
        -v "$harness:/workspace/harness"
        -w /workspace/harness
    )
elif [[ $harness == "$tgoskits_root"/* ]]; then
    rel_harness=${harness#"$tgoskits_root"/}
    docker_cmd+=(
        -v "$tgoskits_root:/workspace"
        -w "/workspace/$rel_harness"
        -e TGOSKITS_ROOT=/workspace
    )
else
    # Keep TGOSKits mounted at /workspace to match official container conventions
    # and reuse incremental Cargo build caches under target/.
    docker_cmd+=(
        -v "$tgoskits_root:/workspace"
        -v "$harness:/harness"
        -w /harness
        -e TGOSKITS_ROOT=/workspace
    )
fi

# Forward safe runtime/build/proxy env vars only (never forward .env secrets).
has_local_proxy=0
for var in \
    TERM \
    HTTP_PROXY HTTPS_PROXY NO_PROXY ALL_PROXY \
    http_proxy https_proxy no_proxy all_proxy \
    CARGO_PROFILE_RELEASE_LTO AX_LOG RUST_LOG; do
    if [[ -n ${!var:-} ]]; then
        docker_cmd+=(-e "$var=${!var}")
        case "$var" in
            *PROXY|*proxy)
                if [[ ${!var} == *127.0.0.1* || ${!var} == *localhost* ]]; then
                    has_local_proxy=1
                fi
                ;;
        esac
    fi
done

if [[ -z ${TERM:-} && -t 1 ]]; then
    docker_cmd+=(-e TERM=xterm-256color)
fi

if [[ -n $docker_network ]]; then
    docker_cmd+=(--network "$docker_network")
elif [[ $has_local_proxy -eq 1 && $(uname -s) == Linux ]]; then
    docker_cmd+=(--network host)
fi

if [[ -n ${DOCKER_ARGS:-} ]]; then
    # shellcheck disable=SC2206
    extra_args=($DOCKER_ARGS)
    docker_cmd+=("${extra_args[@]}")
fi

# Docker's default seccomp profile can block newer syscalls like close_range(2)
# probed by test-host on older Docker engines.
if [[ $subcmd == test-host ]]; then
    docker_cmd+=(--security-opt seccomp=unconfined)
fi

docker_cmd+=("$docker_image")

case "$subcmd" in
    prepare)
        docker_cmd+=(bash scripts/prepare.sh "$@")
        ;;
    run)
        docker_cmd+=(bash scripts/run.sh "$@")
        ;;
    test)
        docker_cmd+=(bash scripts/test.sh "$@")
        ;;
    test-host)
        docker_cmd+=(bash scripts/test.sh --host-only "$@")
        ;;
    shell)
        if [[ $# -gt 0 ]]; then
            docker_cmd+=("$@")
        else
            docker_cmd+=(bash)
        fi
        ;;
esac

exec "${docker_cmd[@]}"
