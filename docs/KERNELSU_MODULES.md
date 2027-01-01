# KernelSU Modules 发布流程

AutoPurge Pro 已收录在 KernelSU Modules，模块 ID 为 `Clear_Rubbish`。之后每个版本的发布都会自动同步到模块仓库，不需要再次提交审核。

- 官方目录详情页：[AutoPurge Pro · KernelSU Modules](https://modules.kernelsu.org/zh-CN/modules/Clear_Rubbish/)
- 更新检查地址：`https://modules.kernelsu.org/api/v1/modules/Clear_Rubbish/update.json`

## 仓库里的相关文件

| 文件 | 作用 |
| --- | --- |
| `module.yaml` | 官方目录使用的名称、简介、描述文档、标签和兼容性 |
| `MODULE_DESCRIPTION.md` | 官方目录详情页显示的描述，由 `module.yaml` 引用 |
| `source/module.prop` | 安装包内的模块 ID、版本、版本码和更新检查地址 |
| `.github/workflows/validate.yml` | 检查、构建和打包；其中包含官方的目录元数据校验和安装包检查 |
| `.github/workflows/publish-release.yml` | 由标签触发，发布不可变的 GitHub Release |
| `tests/ksu_package_check.py` | 按模块仓库的规则检查安装包，在 CI 中对构建产物运行 |

## 模块仓库的规则

发布前请确认满足下面的要求。完整的说明见 [KernelSU Modules 的检查说明](https://developers.kernelsu.org/docs/checks)和[模块开发指南](https://kernelsu.org/guide/module.html)。

### 安装包

- `module.prop` 位于 ZIP 的根目录，使用 `key=value` 的形式，每个键只出现一次，包含 `id`、`name`、`version`、`versionCode`、`author` 和 `description`。
- `versionCode` 是十进制整数，范围是 1 到 2147483647。
- 模块 ID 符合 `^[a-zA-Z][a-zA-Z0-9._-]+$`，与 `module.yaml` 中的 `id` 一致。
- ZIP 不超过 100 MiB，条目不超过 20000 个，压缩比不超过 200，只使用常见压缩方法，条目路径不含有 `..`、不以 `/` 开头、不使用反斜杠。
- 模块脚本从自身位置推导模块目录，不写死安装路径。

### 发布

- Release 必须已发布，并且是不可变的。需要在仓库的设置里打开「Enable release immutability」。
- 一个 Release 里只能有一个模块 ZIP。`module.yaml` 的 `release.assetPattern` 决定哪个文件是模块 ZIP，这里是 `Clear_Rubbish-*.zip`。
- 新版本的 `versionCode` 必须高于此前所有已发布的版本。
- 已发布的 Release 不能修改。如果发布的内容有问题，只能提高 `versionCode` 后发布新的版本。
- 修改 `module.yaml` 或 `MODULE_DESCRIPTION.md` 后，模块仓库会自动更新详情页；这两个文件同样要符合规则。

## 发布步骤

1. 更新 `source/module.prop` 中的 `version` 和 `versionCode`。`versionCode` 必须高于此前所有已发布的版本，包括预发布版本。
2. 更新 `CHANGELOG.md`。功能描述有变化时，同时更新 `MODULE_DESCRIPTION.md`。
3. 把通过验证的提交推送到默认分支，等待 CI 的检查和构建全部成功。
4. 创建与 `version` 完全一致的标签，例如 `v5.1.0`，并推送标签。
5. 发布工作流会等待该提交的 CI 成功，下载它构建的安装包，检查安装包的完整性、模块 ID、版本和版本码，然后创建 Release、上传安装包并发布。任何一步失败都不会发布。
6. 发布后，模块仓库会自动同步新的 Release，并在对应的提交上给出检查结果。通常几分钟内完成，最迟约 15 分钟。

发布工作流最多等待 30 分钟。如果 CI 没有成功，或者推送标签的提交还没有被 CI 构建，工作流会停止，不会发布不完整的版本。构建产物保留 90 天。

## 最近发布记录

- **v5.4.2（5420）**：合并并精简 v5.4.0 与 v5.4.1 的更新说明，包含 WebUI 桥接修复以及 v5.4.0 的清理、安全和 WebUI 改进。
- **v5.4.1（5410，已撤回）**：修复 v5.4.0 WebUI 将 `exec` 的 options 以对象而非 JSON 字符串传给 KernelSU，导致真机上状态读取、预览和全部命令因 `JSONObject(options)` 异常而失败的回归；WebUI 测试改为按官方桥接契约拒绝非字符串参数，并校验已注册的回调名。
- **v5.4.0（5400）**：清理计划与执行统一，修复结果统计、致命失败状态、MT 开关和自动门禁/冷却；白名单改为失败关闭并严格限制条目；引擎补齐只读隔离区预演、实际字节/目录统计、符号链接与元数据校验；WebUI 修复一键清理忙态、星期与间隔校验、缓存列表筛选/全选和可读性；文档与 CI 增加主机引擎、Shell 与 WebUI 回归测试，并明确 KernelSU/APatch/MMRL/Magisk 兼容边界。
- **v5.3.3（5330）**：修复大文件/重复文件/APK/系统规则白名单绕过与 4 种白名单写法失效；默认硬保护共享存储根目录隐藏隐私目录（如 `.neoplayer_private`）；打通 WebUI 安全隔离区移入流程；移除 `nohup` 依赖并修复音量键向导、日志轮转单位与多厂商温控/熄屏兼容。
- **v5.3.2（5320）**：修复 Android mksh 32 位算术导致的累计释放超过 2 GiB 溢出问题并支持自动恢复；重构首页累计统计卡片布局与响应式数字排版，修复字节格式化、时间戳换行与重置统计刷新。
- **v5.3.1（5310）**：修复累计清理目录与累计释放统计，清理完成后界面即时刷新；移除数字自激滚动并消除固定导航、提示层透字与文字重叠，改善减少动态效果模式下的显示一致性。
- **v5.3.0（5300）**：彻底移除 7.2 MB 无源码旧二进制、上线可恢复安全隔离区、省流模式、目录钻取与趋势图、电量温控感知调度及全量安全加固。
- **v5.1.2（5008）**：安全加固、规则库收敛、一键清理确认与守护脚本可靠性修复。
- **v5.1.1（5007）**：修复列表条目较多时文字重叠问题。
- **v5.1.0（5006）**：首个支持一键清理、深度/专项分档清理与自动触发的稳定版本，Release 中唯一安装包为 `Clear_Rubbish-5006-v5.1.0.zip`，模块仓库检查通过。
