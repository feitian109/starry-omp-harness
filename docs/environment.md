# TGOSKits 运行环境

[快速启动](../README.md)默认两个仓库是父子目录。启动虚拟机时，运行管理工具的 Linux 环境需要能访问两个仓库，客机内部不需要安装构建工具。

## 1. 选择运行环境

本机和容器都使用同一个 [Python 入口](../harness/__main__.py)。已经有 TGOSKits 开发环境时，可以直接在项目目录执行 `make run`。

### 1.1 本机工具

管理工具使用 Python 3.11+ 标准库，Make 可选。构建与运行需要 TGOSKits 指定的 Rust 工具链和 QEMU。[镜像管理](../harness/image.py)使用 GNU coreutils 和 e2fsprogs；编译[测试探针](../harness/testing.py)还需要 C 编译器，客机探针需要能静态链接 x86_64 程序，推荐 `x86_64-linux-musl-gcc`。

### 1.2 官方容器

在宿主机的 TGOSKits 根目录启动官方镜像。进入容器后执行 `cd starry-omp-harness`，再运行 `make run` 或 `make dev`。

```sh
docker run -it --rm \
  --user "$(id -u):$(id -g)" -e HOME=/tmp -e CARGO_HOME=/tmp/cargo \
  --shm-size=4g \
  -v "$(pwd):/workspace" -w /workspace \
  ghcr.io/rcore-os/tgoskits-container:latest
```

示例使用宿主机的 UID 和 GID，避免在挂载目录中生成归 root 所有的文件。Cargo 下载缓存位于容器的 `/tmp/cargo`，退出后会清除；项目目录中的 `.cache/` 和 `.dev/` 会保留。

默认不挂载 KVM，QEMU 使用 TCG。若 Linux 宿主机有可用的 `/dev/kvm`，可在镜像名前添加 `--device /dev/kvm --group-add "$(stat -c %g /dev/kvm)"`。启用 API 时，[镜像管理模块](../harness/image.py)直接读取挂载目录中的 `.env`，无需将密钥传给 Docker；若共享内存不足，调大 `--shm-size` 后重新启动容器。

容器的 seccomp 策略可能限制 `make test-host` 的系统调用。需要原生 Linux 基线时，请在宿主机运行该命令。

## 2. 临时虚拟机

[启动模块](../harness/qemu.py)通过 TGOSKits 的工作区启动 QEMU。临时运行和测试都丢弃客机写入，不会覆盖[持久化开发盘](development.md)。

### 2.1 工作区与缓存

如果项目不在 TGOSKits 根目录下，用 `make run TGOSKITS_ROOT=/path/to/tgoskits` 指定源码树。容器内请使用挂载后的路径；若两个仓库并列，需要额外挂载本项目，例如将 `-v "$PWD/../starry-omp-harness:/harness" -e TGOSKITS_ROOT=/workspace` 加在镜像名前，进入容器后执行 `cd /harness`。

`make prepare` 和 `make run` 通过 `cargo xtask starry rootfs` 获取实际镜像路径，支持 `TGOS_IMAGE_EXTRACT_DIR`。不同源码树、基础镜像路径和 OMP 版本分别缓存到 `.cache/`。OMP 二进制缺失或校验失败时，脚本会重新下载，校验通过后再替换缓存。

### 2.2 加速与内存

`make run` 启动前自动检测 KVM。可用时使用 [KVM 硬件加速](../configs/qemu-kvm-x86_64.toml)，否则切换到速度较慢的 [TCG 软件模拟](../configs/qemu-tcg-x86_64.toml)。两种配置均使用 4 个虚拟核心和 2 GiB 内存。退出 QEMU 后，客机中的修改不会保留。若项目中存在 `.env`，还要为[临时 API 镜像](api.md)预留足够的共享内存。
