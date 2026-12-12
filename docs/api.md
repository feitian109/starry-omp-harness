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

## 2. 客机启动与验证

在宿主机执行 `make run`。[run.sh](../scripts/run.sh) 将系统盘复制到 `/dev/shm` 上的匿名文件，再将 `models.yml` 和 `config.yml` 写入客机 `/root/.omp/agent/`。基础镜像和 `.cache/` 中的镜像不包含本次配置。

启用配置时，宿主机需提供 Linux `/proc` 和挂载为 tmpfs 的 `/dev/shm`。当前 Alpine 镜像实测每个实例额外占用约 2.4 GiB 共享内存，可用 `df -h /dev/shm` 查看余量。空间不足时启动失败，不会改用磁盘保存密钥。

### 2.1 确认默认模型

进入 Shell 后直接运行 `omp`，默认模型为 `starry/<模型 ID>`。可以用 `/model` 查看。发送请求可能产生费用。

### 2.2 密钥管理

`.env` 已被 Git 忽略，但以明文保存在宿主机。客机中的程序也能读取密钥，只在可信环境中使用。匿名文件在写入配置前已移除目录项，最后一个持有它的进程关闭文件后，系统会自动回收空间。tmpfs 仍可能使用交换空间。旧版本异常退出留下的 `.cache/run.*` 目录需要单独检查。移走 `.env` 后再次启动即可停用配置。
