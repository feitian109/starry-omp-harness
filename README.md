# starry-omp-harness

本仓库基于 [TGOSKits](https://github.com/rcore-os/tgoskits)，用于在 StarryOS 上快速运行 [oh-my-pi](https://github.com/can1357/oh-my-pi)，并提供分批自动化兼容性测试套件。

## 环境准备

宿主机需要具备 TGOSKits 开发环境并安装 `qemu-system-x86_64`、`debugfs`（`e2fsprogs`）、`python3` 以及 C 编译器（优先使用 `x86_64-linux-musl-gcc` 或 `musl-gcc` 静态编译探针，其次回退 `gcc -static`）。在 TGOSKits 根目录执行以下命令，第二条命令用于在本地忽略这个独立仓库：

```sh
git clone https://github.com/feitian109/starry-omp-harness
printf '\n/starry-omp-harness/\n' >> "$(git rev-parse --git-path info/exclude)"
```

## 使用 Docker 运行（免安装宿主机环境）

如果宿主机不想手动安装 Rust、QEMU、musl 交叉编译器或 `e2fsprogs`，可以直接使用 TGOSKits 官方容器镜像 `ghcr.io/rcore-os/tgoskits-container:latest`（内置全部依赖）。每次命令都会以 `docker run --rm` 启动一次性容器，退出自动清理，并通过本地 `.cache/` 持久化 Cargo、rootfs 压缩包与 OMP 缓存：

```sh
cd starry-omp-harness

# 1. 在容器内运行 C 探针基线对照
make docker-test-host

# 2. 在容器内启动 StarryOS QEMU 交互终端（自动支持 .env）
make docker-run

# 3. 在容器内运行批量兼容性测试（同样支持 SUITE / TIMEOUT / ARGS）
make docker-test SUITE=00,01 TIMEOUT=180
make docker-test SUITE=02 ARGS='--with-api'

# 4. 进入容器交互式 shell 调试
make docker-shell
```

如果 `starry-omp-harness` 与 `tgoskits` 不在父子目录关系（例如平级目录），只需通过 `TGOSKITS_ROOT` 指定路径：

```sh
make docker-run TGOSKITS_ROOT=/path/to/tgoskits
CARGO_PROFILE_RELEASE_LTO=off make docker-test TGOSKITS_ROOT=/path/to/tgoskits SUITE=00
```

Docker 模式说明：

- **KVM 加速**：宿主机存在 `/dev/kvm` 时自动挂载并附加 KVM 组权限；无 KVM 时自动回退到 TCG。
- **`/dev/shm` 与 `.env` 安全**：默认分配 `--shm-size=2g`（可通过 `DOCKER_SHM_SIZE` 调整）以容纳无名 FD rootfs；`.env` 不会通过 `-e` 传入容器环境变量，仍由容器内脚本直接读取并经 `/dev/shm` 注入。
- **文件权限**：默认以当前宿主机 UID:GID 运行，避免在本地留下 `root` 属主文件；若你的 `tgoskits/target` 此前由 root 容器生成，可先执行 `sudo chown -R $(id -u):$(id -g) /path/to/tgoskits/target` 或临时传入 `DOCKER_USER=0:0`。
- **代理透传**：自动透传 `HTTP_PROXY`/`HTTPS_PROXY`/`NO_PROXY`；在 Linux 上检测到 `127.0.0.1`/`localhost` 代理时自动启用 `--network host`（也可用 `DOCKER_NETWORK` 显式指定）。

## 运行

```sh
cd starry-omp-harness
make run
```

进入 StarryOS Shell 后，执行 `omp` 即可启动 oh-my-pi。默认使用上一级目录作为 TGOSKits 根目录，也可以通过以下命令指定其他源码树：

```sh
make run TGOSKITS_ROOT=/path/to/tgoskits
```

`make prepare` 和 `make run` 通过 `cargo xtask starry rootfs` 获取实际镜像路径，支持 `TGOS_IMAGE_EXTRACT_DIR`。不同源码树、基础镜像路径和 OMP 版本分别缓存到 `.cache/`。OMP 二进制缺失或校验失败时，脚本会重新下载，校验通过后再替换缓存。

`make run` 启动前自动检测 KVM。可用时使用 [KVM 硬件加速](configs/qemu-kvm-x86_64.toml)，否则切换到速度较慢的 [TCG 软件模拟](configs/qemu-tcg-x86_64.toml)。两种配置均使用 4 个虚拟核心和 2 GiB 内存。退出 QEMU 后，客机中的修改不会保留。

如需预先指定模型和密钥，请参阅[配置模型 API](docs/api.md)。

## 测试套件

测试套件由 **宿主机 PTY 自动化驱动（[scripts/qemu_runner.py](scripts/qemu_runner.py)）+ 静态 C 微探针（`tests/probes/`）+ 客机 POSIX `sh` 分批脚本（`tests/suites/`）** 组成。运行前会将探针与套件注入临时只读丢弃镜像的 `/opt/omp-tests/`，不影响 `.cache/` 中的基础镜像。

### 快速命令

```sh
cd starry-omp-harness

# 1. 先在宿主机 Linux 跑一次 C 探针基线对照（不启动 QEMU）
make test-host

# 2. 在 StarryOS QEMU 中运行全部测试套件（默认 SUITE=all TIMEOUT=300）
make test

# 3. 仅运行指定批次（支持 00,01,02,03 编号或完整名称）
make test SUITE=00,01 TIMEOUT=180

# 4. 透传脚本参数（如启用模型 API 在线冒烟、强制 TCG 等）
make test SUITE=02 ARGS='--with-api'
make test SUITE=00 ARGS='--tcg --boot-timeout 180'
```

可直接调用 `bash scripts/test.sh` 查看完整参数：`--suite`、`--host-only`、`--with-api`、`--kvm` / `--tcg`、`--timeout`、`--boot-timeout`。默认使用 `.cache/` 下的临时只读丢弃副本；仅在显式传入 `--with-api` 且 `.env` 存在时，脚本才会通过 `/dev/shm` 无名 FD 临时注入配置（要求 `/dev/shm` 为空间充足的 `tmpfs`），不会把凭证写入普通文件或环境变量。

### 套件分层说明

| 套件 | 文件 | 主要覆盖内容 |
| --- | --- | --- |
| `00-boot-runtime` | [00-boot-runtime.sh](tests/suites/00-boot-runtime.sh) | rootfs 基础环境（CA 证书、`/etc/resolv.conf`、`/run/dbus/system_bus_socket` 返回 `ENOENT`、`RLIMIT_NOFILE`、`mountinfo`）、`omp --version`（`.node` 解压与 `dlopen`）、`omp --help \| head`（`EPIPE` 退出 0）、`omp --smoke-test`、信号退出（`SIGTERM`/`SIGINT`） |
| `01-syscall-gates` | [01-syscall-gates.sh](tests/suites/01-syscall-gates.sh) | 调用 [probe_syscalls.c](tests/probes/probe_syscalls.c) 独立探测 9 项高风险门禁：`ofd_lock`（`F_OFD_*` + `/proc/self/fd` 重开独立性 + `/proc/locks`）、`abstract_unix_dgram`（`ECONNREFUSED` 白名单）、`unix_stream_peercred`（`SO_PEERCRED` + `S_IFSOCK` + `SHUT_WR`）、`linkat_eexist`、`waitid_wnowait`、`pidfd_ops`、`statx_fstatat_getdents`、`close_range_and_proc`、`sqlite_wal_mmap_pattern` |
| `02-shell-pty-xfs` | [02-shell-pty-xfs.sh](tests/suites/02-shell-pty-xfs.sh) | 通过 `omp bash -c` 测试内嵌 Shell 与内置命令（管道/FIFO、`timerfd` 超时、`time` `memfd` helper、`flock --fcntl`、`ps`/`pgrep`/`pkill`/`pidwait`/`lsof`/`df`/`stat`/`uptime`/`sponge`、`fswatch` 轮询/inotify、`fd`/`rg` 搜索与 50ms 目录缓存刷新）；使用 [probe_pty.c](tests/probes/probe_pty.c) 验证 PTY `TIOCSWINSZ`/`SIGWINCH`/`Ctrl+C` 与 TUI 初始化；验证 `omp --mode rpc` 及可选的 `--with-api` 在线 `omp -p` 请求 |
| `03-iso-ast-net-daemon` | [03-iso-ast-net-daemon.sh](tests/suites/03-iso-ast-net-daemon.sh) | Git 原子锁（`.git/index.lock`）与 worktree、`/proc/filesystems` 与 `overlay` 探测、`omp` Daemon UDS/`OMP_DAEMON_TCP` 控制面对照（`FileLock` + `linkat` + `SO_PEERCRED`）、loopback 与离线/在线网络与 TLS 边界检查 |

### 结果与日志

每次运行会在 `.cache/results/<timestamp>/` 下生成：
- `summary.json`：结构化用例结果（`PASS` / `WARN` / `SKIP` / `FAIL`）、启动耗时、是否检出内核 `panic` 或超时。
- `clean.log`：去除 ANSI 转义序列后的完整控制台输出，便于定位具体失败命令。
- `raw.log`：QEMU 原始字节流日志。

进程退出码约定：`0` = 全部运行套件完成且无 `FAIL`/panic/超时；`1` = 用例 `FAIL` 或未正常完成；`2` = 检测到内核 `panic`；`124` = 超时；`130` = 被 `Ctrl+C` 中断。
