# AutoPurge Pro

**智能清理 · 空间分析 · 系统维护**

AutoPurge Pro 是一款面向 Android Root 设备的清理模块。装上之后它会自己读取系统包清单，把设备上的应用、各自占用和可清理的缓存列出来，用户勾选后由清理执行器校验并删除。不需要为每个应用手工添加清理路径。

## 核心能力

- **自动发现应用**：解析系统包文件，覆盖第三方应用、系统应用、多用户与新装应用。
- **应用缓存扫描**：统计各应用 `cache` 目录占用，分页展示，支持搜索与批量勾选。
- **系统垃圾扫描**：ANR、tombstone、系统日志、临时文件，按品牌规则表分级。
- **卸载残留检测**：识别已卸载应用的 `Android/data` 目录，默认不勾选，大目录单独标注。
- **应用占用分析**：统计私有数据、`Android/data` 与 `obb` 的真实占用，看清空间去向。
- **安全清理执行**：扫描与删除分离，六道校验后才动手，默认 dry-run。
- **规则管理**：黑名单、白名单、MT 名单可视化编辑；白名单路径前缀与包名双匹配。
- **自动维护**：总开关 + 六个子任务，支持每天定时执行。

## 管理界面

WebUI 与设备端 Shell 后台协同工作：

- WebUI 负责展示、选择与配置，四个入口：概览 / 清理 / 规则 / 设置。
- Shell 后台负责环境检查、扫描调度、清理执行与状态记录。
- 清理操作在后台运行，点完立即返回，不阻塞界面。

## 扫描引擎

模块内置独立扫描引擎 `engine/autopurge_scan`，C 语言编写、静态链接、约 698KB，无运行时依赖：

```
apps / cache / system / corpse / appsize / storage / brand / clean
```

系统垃圾规则按品牌分段（小米、华为/荣耀、OPPO/realme/一加、vivo/iQOO、三星），引擎按本机品牌只加载对应段。

## 使用要求

- Android 8.0 及以上
- KernelSU / APatch / Magisk
- arm64-v8a
- 支持 WebUI 的模块管理器

## 安全与功能边界

- 扫描只读，不产生任何删除动作。
- 清理执行器拒绝：相对路径、含 `..` 的路径、符号链接、系统核心目录、微信 `MicroMsg`、应用 `files`/`databases`/`shared_prefs`/`app_webview`、用户媒体目录。
- `Android/data` 下只放行 `cache` 与 `code_cache`；游戏预下载、资源包、`files` 一律拒绝。
- 删除目录时清空内容但保留目录本身。
- 卸载残留默认不勾选，超过 512MB 的目录标红提示。
- 白名单真实参与判定，命中即拒绝。

## 安装与更新

1. 从 GitHub Releases 下载 ZIP。
2. 在 KernelSU / APatch / Magisk 中选择本地安装。
3. 按向导完成，或安装后在 WebUI 点「应用并启动服务」。
4. 打开 WebUI 检查开关与规则。

升级不会覆盖用户配置，旧配置会自动补齐新增字段。

## 项目链接

- [GitHub 项目主页](https://github.com/yunyu614/AutoPurge-Pro)
- [下载与版本记录](https://github.com/yunyu614/AutoPurge-Pro/releases)
- [问题反馈](https://github.com/yunyu614/AutoPurge-Pro/issues)

**作者：liancan**
