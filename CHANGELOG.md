# AutoPurge Pro 更新记录

当前发布基线：**v5.0.3 · VersionCode 5003 · 模块 ID `Clear_Rubbish`**。

本文件同时作为 KernelSU Release 的更新说明来源。实际安装版本以 ZIP 根目录中的 `module.prop` 为准。

## v5.0.3

### 许可与文档

- 项目新增标准许可证 **PolyForm Noncommercial License 1.0.0**（SPDX：`PolyForm-Noncommercial-1.0.0`），允许个人、学习研究、非营利组织等非商业使用、修改与分发；商业使用或收费分发须事先取得作者书面许可。
- 根目录与模块包内新增 `LICENSE` 文件，并同步更新版权说明、README 与模块详情页的许可与分发声明。
- `module.yaml` 补充 `license` 字段，KernelSU Modules 页面将展示对应协议。
- 版本标识同步为 `v5.0.3`（versionCode 5003），功能与 v5.0.2 一致。

### 安装与升级

从本次 GitHub Release 下载唯一模块 ZIP，在 KernelSU 管理器中选择本地安装。模块 ID 保持为 `Clear_Rubbish`。覆盖升级前建议备份配置、规则与历史记录。

### 验证说明

本版仅涉及许可证与文档更新，清理逻辑未改动；CI 静态检查、ARM64 构建与 KernelSU 模块校验通过。

## v5.0.2

### 修复与安全加固

- MT 清理规则不再包含共享存储根级通配符 `/data/media/0/.*`，避免删除 Android 11+ MediaProvider 依赖的 `.transforms` 目录，修复 Photo Picker 等媒体功能报 `ENOENT` 的问题。
- 默认 MT 规则同步移除 `/data/media/0/Download/.*` 与 `/data/media/0/Pictures/.*` 等过宽隐藏通配符，避免误删媒体回收站文件（`.trashed-*`）等隐藏数据。
- 安装/升级时执行规则迁移：旧 `MT.conf` 中命中共享存储根目录、`.transforms` 或上述过宽通配符的规则会被忽略并移除，其余规则保持不变。
- MT 清理执行前再次过滤高风险规则；WebUI 保存 MT 名单时拦截受保护路径，并明确提示旧版黑名单 / MT 名单组件不读取白名单。
- 发布工作流不再硬编码 versionCode，改为与 `source/module.prop` 比对，避免后续发版遗漏。
- 版本标识统一为正式版 **v5.0.2**，安装器、扫描引擎与 WebUI 版本显示保持一致。

### 安装与升级

从本次 GitHub Release 下载唯一模块 ZIP，在 KernelSU 管理器中选择本地安装。模块 ID 保持为 `Clear_Rubbish`。覆盖升级前建议备份配置、规则与历史记录。

### 验证说明

CI 静态检查、MT 规则迁移测试和 ARM64 构建通过不等于所有设备、ROM、SELinux 策略和 WebUI 桥接环境均已完成真机验证。首次安装或升级后请先检查配置和清理范围。

## v5.0.1-dev

### 本版基线

- 完成 v5 系列安全清理架构：Shell 控制层、C 原生扫描/清理引擎与 WebUI 协作。
- 应用缓存扫描支持多 Android 用户，并将应用私有目录清理限制在精确 cache 路径。
- 系统垃圾候选使用风险级别与精确路径 allowlist 控制清理资格。
- 卸载残留扫描遇到不完整结果、权限错误或安全条件不满足时，不开放删除。
- 清理执行端使用目录文件描述符相对操作并拒绝跟随符号链接；执行前重新校验路径与文件类型。
- 文件页提供存储分析、大文件发现、重复文件只读识别及 APK / XAPK / APKS / APKM 扫描。
- 保留可配置的定时 APK 清理开关、安装向导设置与后台执行流程；自动清理范围限定为用户配置的共享存储下载目录，最多两层。
- 安装包扫描同时保留安全范围内的手动删除；ZIP 文件头检查不代表 APK 签名验证。
- CI 对 Shell、JavaScript、C 扫描器、清理边界、符号链接保护、APK 清理范围、调度和模块 ZIP 结构执行静态与模拟测试。
- ARM64 原生扫描器由固定版本 Android NDK 从 C 源码重新构建。

### 安装与升级

从本次 GitHub Release 下载唯一模块 ZIP，在 KernelSU 管理器中选择本地安装。模块 ID 保持为 `Clear_Rubbish`。覆盖升级前建议备份配置、规则与历史记录。

### 验证说明

CI 静态检查和 ARM64 构建通过不等于所有设备、ROM、SELinux 策略和 WebUI 桥接环境均已完成真机验证。首次安装或升级后请先检查配置和清理范围。
