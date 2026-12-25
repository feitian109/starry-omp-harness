# 持久化开发环境

在宿主机执行 `make dev`，首次启动会创建独立的 Alpine 开发盘并安装 OMP。以后执行同一命令会使用当前 TGOSKits 内核和已有开发盘，不重新下载基础盘，也不覆盖客机安装的软件。`make run` 和 `make test` 不使用开发盘。

## 1. 管理开发盘

默认系统盘是 `.dev/default/rootfs.img`，不依赖 `.cache/`。如果项目已有 `.env`，首次建盘默认会把[模型密钥](api.md)写入开发盘；不希望持久保存密钥时，在首次创建前指定 `API=false`。

### 1.1 创建与复用

环境名决定使用哪个开发盘。以下命令在项目目录执行，`NAME=rust` 和 `NAME=cpp` 不会修改默认环境。

```sh
make dev                         # 首次建盘并启动，之后复用
make dev NAME=rust MEM=4G SMP=2  # 另一个独立环境
make dev-prepare NAME=cpp API=false  # 只建盘，不导入 .env
```

在客机中执行 `echo hello > /root/proof; sync; poweroff`，等 QEMU 退出后再次启动同名环境，执行 `cat /root/proof` 应输出 `hello`。只有写到系统盘的数据才会保留，内存、进程和 tmpfs 内容不保留。

### 1.2 扩容与恢复

先关闭对应的虚拟机，再查看磁盘并指定新的总容量。以已创建的 `cpp` 环境为例：

```sh
make dev-info NAME=cpp           # 查看路径、容量和宿主机实际占用
make dev-resize NAME=cpp DISK=128G # 关机后扩容至 128 GiB
```

[镜像管理模块](../harness/image.py) 用 `flock` 锁定单个环境，直到命令退出。启动通过 `--rootfs-write-policy persist` 直接写盘，重要数据请在关机后备份。需要恢复时可将离线备份复制到新环境的 `rootfs.img`，再用对应的 `NAME` 启动。

建盘和扩容使用 GNU coreutils 与 e2fsprogs，在同目录的稀疏副本上检查和调整 ext4，成功后才替换目标文件。不支持缩容。宿主机不支持 reflink 时，扩容需额外容纳一份已用数据。检查失败时保留原盘，不自动重建；强制终止后可能留下 `.work.*` 临时目录。

## 2. 开发配置

复制 [配置模板](../.dev.toml.example) 为 `.dev.toml`，只保留需要覆盖的项。优先级从高到低：命令行参数、`DEV_*` 环境变量、`.dev.toml`、模板默认值。下表列出环境变量，对应 TOML 中的 `vm.name`、`disk.directory`、`disk.size`、`vm.memory`、`vm.cpus`、`vm.accel`、`vm.runner` 和 `omp.inject_api`。

| 配置 | 默认值 | 用途 |
| --- | --- | --- |
| `DEV_NAME` | `default` | 独立环境名，以字母或数字开头，可含点、下划线和连字符 |
| `DEV_DIR` | `.dev` | 存储目录，可用绝对路径，例如 `make dev DEV_DIR="$HOME/starry-vm"` |
| `DEV_DISK` | `64G` | 初始磁盘容量，已有盘只接受显式 `dev-resize DISK=…` 扩容 |
| `DEV_MEM` / `DEV_SMP` | `8G` / `8` | 每次启动的内存（M/G）和虚拟 CPU 数 |
| `DEV_ACCEL` | `auto` | 自动探测 KVM，不可用时用 TCG；也可指定 `kvm` 或 `tcg` |
| `DEV_RUNNER` | `direct` | QEMU 启动方式：`direct` 构建后直连 `qemu-system-x86_64`（避开 `ostool` WebSocket 转发溢出，按 `Ctrl-A` 后按 `X` 退出）；`xtask` 走 `cargo xtask starry qemu` |
| `DEV_API` | `true` | 首次建盘时导入已有的 [.env](api.md)，设为 `false` 跳过 |

已有盘的 OMP 配置由客机管理。更改宿主机 `.env` 或设置 `API=false` 不会重写或删除已有配置。默认目录和本地配置已加入 Git 忽略列表。

不使用 Make 时，可直接执行 `python3 -m harness dev info --name cpp` 或 `python3 -m harness dev resize --name cpp --disk 128G`。参数解析见[配置模块](../harness/config.py)。
