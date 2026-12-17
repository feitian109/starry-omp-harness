# starry-omp-harness

在 [TGOSKits](https://github.com/rcore-os/tgoskits) 的 StarryOS 上运行 [oh-my-pi](https://github.com/can1357/oh-my-pi)（OMP），并用自动化测试检查启动、系统调用、终端和网络兼容性。

## 1. 快速启动

宿主机管理工具只依赖 Python 3.11+ 标准库。启动 x86_64 虚拟机还需要 TGOSKits 开发环境；如果本机没有 Rust、QEMU 等工具，可以在克隆后[进入官方容器](docs/environment.md)。

### 1.1 获取项目

在 TGOSKits 根目录克隆本项目。[工作区配置](harness/config.py)默认将上一级目录视为 TGOSKits 源码树。第二条命令让外层 Git 仓库在本地忽略这个独立仓库。

```sh
git clone https://github.com/feitian109/starry-omp-harness
printf '\n/starry-omp-harness/\n' >> "$(git rev-parse --git-path info/exclude)"
```

### 1.2 启动临时虚拟机

从 TGOSKits 根目录执行以下命令。首次运行会准备系统镜像并安装 OMP，无需先执行 `make prepare`。

```sh
cd starry-omp-harness
make run
```

进入 StarryOS Shell 后，执行 `omp --version` 检查安装，或执行 `omp` 启动交互界面。执行 `poweroff` 关机。**临时虚拟机退出后不会保留客机修改**，需要保存文件或安装软件时请改用 `make dev`。

## 2. 常用操作

以下命令都在 `starry-omp-harness` 目录执行，本机与容器内使用相同入口。[Makefile](Makefile) 只是快捷方式，例如 `make run` 等价于 `python3 -m harness run`。

| 目标 | 命令 | 详细说明 |
| --- | --- | --- |
| 准备镜像但不启动 | `make prepare` | [运行环境、容器与缓存](docs/environment.md) |
| 使用指定模型 | 配置 `.env` 后执行 `make run` | [模型 API 与密钥管理](docs/api.md) |
| 保留开发环境 | `make dev` | [开发盘配置、扩容与备份](docs/development.md) |
| 检查 StarryOS 启动 | `make test SUITE=00` | [测试批次、日志与退出码](docs/testing.md) |
| 在 Linux 上运行对照探针 | `make test-host` | [宿主机测试](docs/testing.md) |

运行 `make help` 查看全部目标，或用 `python3 -m harness --help` 查看命令行入口。
