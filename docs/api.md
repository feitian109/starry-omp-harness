# 配置 OMP 模型 API

模型配置是可选的。配置后，直接在 StarryOS Shell 中运行 `omp` 即可使用指定的模型。

## 1. 宿主机配置

宿主机通过 [.env.example](../.env.example) 提供配置模板。请在启动虚拟机前完成设置。

### 1.1 创建配置文件

在 `starry-omp-harness` 目录中创建本地配置，用编辑器填写 `.env`，然后执行 `make run`。没有 `.env` 时保持原来的启动方式。

```sh
# 仅首次创建，不要覆盖已有密钥
test -e .env || install -m 600 .env.example .env
```

### 1.2 填写接口参数

每行使用 `名称=值`，不要加引号、空格或 `export`。以下四项都需要填写。

| 字段 | 含义 |
| --- | --- |
| `OMP_API` | 接口协议：`openai-completions`、`openai-responses` 或 `anthropic-messages` |
| `OMP_BASE_URL` | 服务商的 HTTPS API 根地址，例如 `https://api.openai.com/v1`，不要附加 `/chat/completions` |
| `OMP_MODEL` | 服务商提供的模型 ID，例如 `gpt-4.1-mini` |
| `OMP_API_KEY` | 与该地址对应的 API 密钥，建议使用限额密钥 |

## 2. 密钥的保存范围

[镜像管理模块](../harness/image.py)将配置转换为客机 `/root/.omp/agent/` 下的 `models.yml` 和 `config.yml`。是否保存密钥取决于启动方式。

### 2.1 临时运行与测试

`make run` 在有 `.env` 时自动导入配置。[客机测试](testing.md)默认不导入，需显式执行 `make test SUITE=02 ARGS='--with-api'` 并提供 `.env`。这两种方式都通过 `disposable()` 将系统盘复制到 `/dev/shm` 上的匿名文件后再注入配置，不会把密钥写入基础镜像或缓存镜像。

宿主机需提供 Linux `/proc` 和挂载为 tmpfs 的 `/dev/shm`。当前 Alpine 镜像实测每个实例额外占用约 2.4 GiB 共享内存，可用 `df -h /dev/shm` 查看余量。空间不足时启动失败，不会改用磁盘保存密钥。使用[官方容器](environment.md)时可调整 `--shm-size`。

匿名文件在最后一个持有它的进程关闭文件后释放，tmpfs 仍可能使用交换空间。移走 `.env` 后再次执行 `make run` 即可停用导入。旧版本异常退出留下的 `.cache/run.*` 目录需要单独检查。

### 2.2 持久化开发盘

`make dev` 和 `make dev-prepare` 默认仅在首次创建[开发盘](development.md)时导入已有的 `.env`。建盘前可在 `.dev.toml` 的 `[omp]` 中设置 `inject_api = false`，或执行 `make dev API=false` 跳过导入。

**移走宿主机的 `.env` 不会删除已有开发盘上的密钥。** 更换或移除密钥时需修改客机配置，并妥善保管含有密钥的开发盘和备份。

## 3. 验证默认模型

进入 StarryOS Shell 后运行 `omp`，用 `/model` 确认默认模型为 `starry/<模型 ID>`。发送请求可能产生费用。`.env` 已被 Git 忽略，但仍以明文保存在宿主机，客机程序也能读取导入的密钥，请仅在可信环境中使用。
