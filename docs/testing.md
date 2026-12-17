# OMP 兼容性测试

从[项目根目录](../README.md)运行测试。要判断问题是否只出现在 StarryOS，先在 Linux 运行 C 探针，再运行对应客机套件。管理工具自身的单元测试不需要 QEMU。

## 1. 执行测试

[测试入口](../harness/testing.py)分别处理宿主机探针与客机套件。两者都不会使用[开发盘](development.md)，也不会读取其中的 OMP 配置。

### 1.1 宿主机测试

`make test-host` 编译并运行 [C 探针](../tests/probes/)，在 `.cache/results/<timestamp>/` 下写入 `host_*.log`。它不启动 QEMU，也不执行客机 Shell 脚本。容器的系统调用限制可能影响结果，需要原生基线时请直接在 Linux 宿主机执行。

修改管理工具后，可执行 `python3 -m unittest discover -s tests/host`。这些测试只用标准库，覆盖配置优先级、扩容失败时原盘保护和凭证解析，不启动虚拟机。

### 1.2 客机测试

[测试入口](../harness/testing.py)把静态探针和 [Shell 套件](../tests/suites/)写入临时镜像的 `/opt/omp-tests/`。[PTY 驱动](../harness/runner.py)等待客机启动后执行 [run-suite.sh](../tests/run-suite.sh)，并从控制台收集结果。

```sh
make test
make test SUITE=00,01 TIMEOUT=180
make test SUITE=00 ARGS='--tcg --boot-timeout 180'
make test SUITE=02 ARGS='--with-api'
```

默认运行全部套件，超时为 300 秒，启动超时为 120 秒。可以按编号或完整名称选择批次，用 `--kvm` 或 `--tcg` 指定加速方式。在线测试请先[配置模型 API](api.md)，实际请求可能产生费用。完整选项见 `python3 -m harness test --help`。

## 2. 套件范围

先用 `00` 确认 OMP 可以启动，再按失败场景选择其他套件。各批次的具体断言见对应脚本。

| 套件 | 文件 | 主要覆盖内容 |
| --- | --- | --- |
| `00-boot-runtime` | [00-boot-runtime.sh](../tests/suites/00-boot-runtime.sh) | rootfs 基础环境（CA 证书、`/etc/resolv.conf`、`/run/dbus/system_bus_socket` 返回 `ENOENT`、`RLIMIT_NOFILE`、`mountinfo`）、`omp --version`（`.node` 解压与 `dlopen`）、`omp --help \| head`（`EPIPE` 退出 0）、`omp --smoke-test`、信号退出（`SIGTERM`/`SIGINT`） |
| `01-syscall-gates` | [01-syscall-gates.sh](../tests/suites/01-syscall-gates.sh) | 调用 [probe_syscalls.c](../tests/probes/probe_syscalls.c) 独立探测 9 项高风险门禁：`ofd_lock`（`F_OFD_*` + `/proc/self/fd` 重开独立性 + `/proc/locks`）、`abstract_unix_dgram`（`ECONNREFUSED` 白名单）、`unix_stream_peercred`（`SO_PEERCRED` + `S_IFSOCK` + `SHUT_WR`）、`linkat_eexist`、`waitid_wnowait`、`pidfd_ops`、`statx_fstatat_getdents`、`close_range_and_proc`、`sqlite_wal_mmap_pattern` |
| `02-shell-pty-xfs` | [02-shell-pty-xfs.sh](../tests/suites/02-shell-pty-xfs.sh) | 通过 `omp bash -c` 测试内嵌 Shell 与内置命令（管道/FIFO、`timerfd` 超时、`time` `memfd` helper、`flock --fcntl`、`ps`/`pgrep`/`pkill`/`pidwait`/`lsof`/`df`/`stat`/`uptime`/`sponge`、`fswatch` 轮询/inotify、`fd`/`rg` 搜索与 50ms 目录缓存刷新）；使用 [probe_pty.c](../tests/probes/probe_pty.c) 验证 PTY `TIOCSWINSZ`/`SIGWINCH`/`Ctrl+C` 与 TUI 初始化；验证 `omp --mode rpc` 及可选的 `--with-api` 在线 `omp -p` 请求 |
| `03-iso-ast-net-daemon` | [03-iso-ast-net-daemon.sh](../tests/suites/03-iso-ast-net-daemon.sh) | Git 原子锁（`.git/index.lock`）与 worktree、`/proc/filesystems` 与 `overlay` 探测、`omp` Daemon UDS/`OMP_DAEMON_TCP` 控制面对照（`FileLock` + `linkat` + `SO_PEERCRED`）、loopback 与离线/在线网络与 TLS 边界检查 |

## 3. 定位失败

客机测试的结果保存在 `.cache/results/<timestamp>/`。先在 `summary.json` 中找到失败的套件和用例，再按用例标识搜索控制台日志。

- `summary.json`：用例状态（`PASS`、`WARN`、`SKIP`、`FAIL`）、启动耗时、内核 panic、超时阶段和退出码。
- `clean.log`：去除 ANSI 转义序列的控制台输出。
- `raw.log`：原始字节流，适合排查终端控制字符问题。

需要区分退出码时，直接执行 `python3 -m harness test --suite 00`，不要依赖 Make 的退出码。[PTY 驱动](../harness/runner.py)返回 `0` 表示套件完成且没有失败，`1` 表示用例失败或未正常完成，`2` 表示内核 panic，`124` 表示超时，`130` 表示被 Ctrl+C 中断。
