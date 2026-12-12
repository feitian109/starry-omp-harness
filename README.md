# starry-omp-harness

本仓库基于 [TGOSKits](https://github.com/rcore-os/tgoskits)，用于在 StarryOS 上快速运行 [oh-my-pi](https://github.com/can1357/oh-my-pi)，并计划提供相应的兼容性测试套件。

## 环境准备

宿主机需要具备 TGOSKits 开发环境并安装 `qemu-system-x86_64`。在 TGOSKits 根目录执行以下命令，第二条命令用于在本地忽略这个独立仓库。

```sh
git clone https://github.com/feitian109/starry-omp-harness
printf '\n/starry-omp-harness/\n' >> "$(git rev-parse --git-path info/exclude)"
```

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

TODO
