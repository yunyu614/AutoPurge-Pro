<div align="center">
  <img src="assets/readme/autopurge-hero.svg" alt="AutoPurge Pro" width="100%">

  # AutoPurge Pro

  **Android ARM64 Root 清理与存储管理模块**

  [最新版本](https://github.com/yunyu614/AutoPurge-Pro/releases/latest) ·
  [模块说明](MODULE_DESCRIPTION.md) ·
  [更新记录](CHANGELOG.md) ·
  [问题反馈](https://github.com/yunyu614/AutoPurge-Pro/issues)
</div>

---

## 简介

AutoPurge Pro 是一个需要 Root 的清理模块。它清理应用缓存，也清理应用目录里可以重新下载或重新生成的各类缓存，并提供存储分析和文件管理。模块在 KernelSU 管理器中安装，在管理器的 WebUI 里操作。

当前版本是 **v5.3.1**。

## 清理分三档

| 档位 | 清理内容 | 何时执行 |
| --- | --- | --- |
| 基础清理 | 应用缓存、系统日志和崩溃记录、系统错误报告、一天前的应用日志、应用下载的升级安装包、缩略图缓存 | 随每次自动清理执行 |
| 深度清理 | 代码缓存、界面贴图、网页缓存、广告缓存、插件与离线资源、音视频缓存 | 默认开启；自动清理中每天最多执行一次 |
| 专项清理 | 微信、QQ 与 Telegram 的聊天图片、视频、文件，系统回收站 | 只在用户逐类勾选后执行 |

深度清理的内容由规则库决定，规则写在 `source/engine/rules/deep_paths.conf`。被清掉的缓存，应用会在需要时重新下载。

## 使用方式

- **一键清理**：首页显示当前可清理的大小，点一下即可开始，结束后按类别显示清理了多少。一键清理处理基础清理的内容，以及已开启的深度清理。
- **清理统计**：清理完成后立即更新本次释放、累计清理的文件与目录、累计释放容量和最近清理时间；数值直接显示最终结果，不依赖退出重进页面。
- **手动清理**：在清理页逐个选择应用缓存、系统垃圾、卸载残留或深度清理的条目；在文件页删除选中的大文件、重复文件和安装包。
- **自动清理**有三个入口，执行的内容相同：
  - 定时：每天固定时间（默认 00:00 和 12:00）或按间隔。
  - 熄屏：手机熄屏 10 分钟后执行一次，两次至少间隔 6 小时。
  - 空间不足：可用空间低于设定比例（默认 10%）时执行一次，两次至少间隔 1 小时。

总开关关闭时，所有自动清理都不会执行，手动清理不受影响。

## 安全边界

- **扫描与删除分开**：扫描只找出候选并统计大小；删除由引擎另行执行，执行前每一条路径都会重新匹配规则并检查一遍。
- **缓存目录有明确范围**：应用私有目录只接受精确的 `cache` 路径；深度规则只能指向缓存位置。路径中带有 `databases`、`shared_prefs`、`no_backup` 或 `*database*` 的目录，任何规则都不会清理。
- **不跟随符号链接**：删除使用目录文件描述符相对操作，拒绝跟随符号链接，不处理特殊文件。
- **保护正在使用的应用**：应用正在运行时，插件、dex 这类已经加载的代码缓存会被跳过；带时间条件的规则只处理早于该时间的文件。
- **读不完整时如实说明**：某个应用的缓存没有读完时，只禁用这一个应用；全机扫描超出预算时，整个列表不可清理。
- **用户数据需要明确选择**：照片、视频、文档等目录不可选；聊天图片、视频和文件只在专项清理中由用户逐类勾选，清理前确认两次。
- **名单也经过检查**：黑名单和 MT 名单由引擎执行，每条规则展开后逐条通过保护检查再删除，规则页可以预演结果。
- **界面不接触路径**：WebUI 不把文件路径拼进命令，路径以数据形式传给引擎。

Root 清理不可撤销。执行前请核对路径和文件名，并备份重要数据。

## 默认设置

升级或首次安装后，以下功能默认开启，可以在首页或「我的」页面关闭：

- 深度清理（`deep_cleaning`）
- 用引擎执行黑名单和 MT 名单（`engine_lists`）；设为 `false` 可切回旧版程序
- 熄屏自动清理（`screen_off_cleaning`）

## 安装

- 环境：Android 8.0（API 26）及以上，ARM64，KernelSU。
- 模块已收录在 KernelSU Modules，模块 ID 为 `Clear_Rubbish`。在 KernelSU 管理器里可以直接安装和更新。
- 也可以从 [GitHub Releases](https://github.com/yunyu614/AutoPurge-Pro/releases/latest) 下载模块 ZIP，在管理器中选择本地安装。
- 首次安装时会用音量键询问几个开关的初始状态，之后都可以在 WebUI 里修改。覆盖升级会保留已有的开关、名单、定时设置和历史记录。

APatch 和 Magisk 的兼容代码仍然保留，但没有充分测试。

## 文档

| 文档 | 内容 |
| --- | --- |
| [模块说明](MODULE_DESCRIPTION.md) | 面向用户的完整功能说明、风险提示和许可说明，同时用于 KernelSU Modules 的详情页 |
| [更新记录](CHANGELOG.md) | 每个版本的改动，同时作为 GitHub Release 的更新说明 |
| [仓库结构与分层治理](docs/REPOSITORY_STRUCTURE.md) | 目录职责、术语、已有的架构问题和整理规则 |
| [安全边界与实现说明](docs/V5_REFACTOR_SAFETY.md) | 各类清理的范围限制，以及删除操作在代码里如何保证安全 |
| [测试与验收清单](docs/SAFETY_HARDENING_TEST_PLAN.md) | 发布前要检查的项目、自动化测试的运行方法和真机验收记录 |
| [清理效果审查报告](docs/CLEANING_REVIEW.md) | v5.0.4-ui 清理不多的原因、v5.1.0 的处理和实测数据 |
| [KernelSU Modules 发布流程](docs/KERNELSU_MODULES.md) | 官方仓库的规则、发布步骤和不可变发布的注意事项 |
| [参与贡献](CONTRIBUTING.md) | 本地检查、改动原则和版本号需要同步的位置 |
| [安全策略](SECURITY.md) | 如何私下报告安全问题 |

## 技术组成

- `source/bin/`：Shell 控制脚本、定时调度和自动触发脚本。
- `source/engine/`：C 语言扫描与清理引擎、系统垃圾规则表、深度清理规则库。
- `source/webroot/`：模块的 WebUI。
- `source/install.sh`、`source/service.sh`、`source/uninstall.sh`：安装、开机启动和卸载入口。
- `tests/`：引擎行为测试、真机沙箱测试和安装包检查脚本。
- `.github/workflows/`：CI 检查、ARM64 构建和发布流程。

CI 使用 Android NDK 从源码重建 ARM64 引擎，再把 `source/` 打包为模块 ZIP。仓库里不存放历史安装包。

## 反馈

- 遇到问题请使用[问题反馈模板](https://github.com/yunyu614/AutoPurge-Pro/issues/new/choose)，并填写机型、系统版本、Root 管理器和模块版本。
- 有改进想法请使用功能建议模板，或参考[贡献指南](CONTRIBUTING.md)提交 PR。
- 可能被利用的安全问题请按[安全策略](SECURITY.md)私下反馈。

## 许可

本项目以 **PolyForm Noncommercial License 1.0.0** 授权，完整条款见 [LICENSE](LICENSE)。个人使用、学习研究、非营利组织使用，以及非商业的修改与分发均被允许；分发时须附带许可条款或协议 URL，并保留版权与 Required Notice 声明。任何商业使用、商业分发或收费分发须事先取得作者书面许可，可通过 [GitHub Issues](https://github.com/yunyu614/AutoPurge-Pro/issues) 联系。

本项目需要 Root 权限，清理行为可能造成数据丢失或应用异常。项目按现状提供，不保证适配所有设备、ROM、Root 管理器或第三方应用。第三方组件、工具和依赖仍须遵守其各自许可证。不得将修改版冒充官方版本，也不得植入恶意代码、广告或未经同意的跟踪组件。
