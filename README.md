<div align="center">
  <img src="assets/readme/autopurge-hero.svg" alt="AutoPurge Pro" width="100%">

  # AutoPurge Pro

  **Android ARM64 Root 清理与存储管理模块**

  [最新版本](https://github.com/yunyu614/AutoPurge-Pro/releases/latest) ·
  [KernelSU 模块目录](https://modules.kernelsu.org) ·
  [问题反馈](https://github.com/yunyu614/AutoPurge-Pro/issues) ·
  [更新记录](CHANGELOG.md)
</div>

---

## 项目简介

AutoPurge Pro 是面向 Android ARM64 Root 设备的清理与存储管理模块。通过 KernelSU 模块 ZIP 安装，在模块管理器的 WebUI 中操作；由 Shell 控制层、C 原生扫描/清理引擎和 WebUI 组成。

项目以**扫描与删除分离、精确路径限制、二次校验和符号链接防护**为核心原则。扫描发现的内容不自动等于可删除内容；只有通过对应安全策略的候选项才会开放删除操作。

## 功能

| 页面 | 功能 |
| --- | --- |
| 首页 | 模块与服务状态、清理概览、运行状态 |
| 清理 | 应用缓存、系统垃圾规则、卸载残留候选、定时清理、APK 自动清理与手动清理 |
| 文件 | 存储空间分析、文件类型统计、大文件排行、重复文件识别、安装包扫描 |
| 我的 | 黑白名单与 MT 规则、定时任务、外观、历史与日志、维护设置 |

### 清理与文件管理

- **应用缓存**：从系统包清单发现应用，按 UID、dataDir 推导 CE / DE / 外部缓存路径，支持多 Android 用户。应用私有目录只允许精确 cache 目录进入清理流程。
- **系统垃圾**：按设备规则发现候选，展示风险级别；清理资格由风险等级和精确路径 allowlist 共同决定。
- **卸载残留**：发现可能遗留的目录；扫描不完整、权限异常或不满足安全条件时只展示，不开放删除。
- **定时 APK 清理**：可单独启用或关闭，只处理用户配置的共享存储下载目录，最多向下检查两层；支持 APK、XAPK、APKS、APKM 及大小写扩展名，并检查目录边界与符号链接。不会扫描其他应用私有目录或任意存储位置。
- **安装包扫描**：文件页可发现 APK / XAPK / APKS / APKM 文件并检查 ZIP 文件头，支持对安全范围内的已选安装包手动删除。ZIP 文件头检查不等于 APK 签名验证，也不解析包名或版本。
- **大文件**：只允许用户逐项选择保护范围之外的普通文件；照片、视频、文档目录、Android 系统数据目录和模块配置等受保护位置不可选。
- **重复文件**：只读识别，不自动删除、不提供批量删除。

## 安全机制

- 应用私有目录仅接受精确缓存路径，不把应用数据根目录当作缓存。
- 使用目录文件描述符相对操作和 no-follow 检查，拒绝跟随符号链接。
- 清理执行端重新校验路径、文件类型和保护目录；扫描失败、截断或结果不完整时阻止破坏性操作。
- APK 自动清理限定在用户配置的下载目录内，并对存储根、下载路径和每个候选文件进行边界检查。
- 路径数据通过标准输入传递，不将用户文件路径拼接进 Shell 命令。
- 无法可靠判断用途的内容不会自动清理。

Root 清理操作不可撤销。执行前请检查路径和文件名，并备份重要数据。

## 技术组成

- `source/bin/`：Shell 控制、任务调度与服务脚本。
- `source/engine/`：C 扫描与清理引擎、设备规则。
- `source/webroot/`：模块 WebUI。
- `source/install.sh`、`service.sh`、`uninstall.sh`：安装、启动和卸载入口。
- `.github/workflows/`：静态检查、ARM64 构建与 KernelSU Release 发布。

详细目录职责、旧组件兼容边界和渐进式迁移规则见 [仓库结构与分层治理](docs/REPOSITORY_STRUCTURE.md)。旧版原生组件仍承担部分兼容清理任务，在替代实现和真机回归完成前不会直接删除。

CI 使用 Android NDK 从 C 源码重建 ARM64 扫描器，再将 `source/` 内容打包为模块 ZIP。仓库根目录不存放历史安装包；正式下载请使用 GitHub Releases。

## 环境与兼容性

- Android 8.0 / API 26 及以上。
- ARM64（`arm64-v8a`）。
- KernelSU 为主要目标与优先验证环境。
- 部分代码保留 APatch / Magisk 等 Root 管理器桥接兼容处理，但不代表所有版本、ROM 和 WebUI 环境均已验证。

GitHub Actions 覆盖 Shell / JavaScript 语法、C 主机编译、Android NDK ARM64 构建、模块 ZIP 结构、清理边界、符号链接保护、扫描预算、调度和 WebUI 结构等检查。CI 通过不等于所有设备上的真机验收。

## 安装与升级

1. 从 [GitHub Releases](https://github.com/yunyu614/AutoPurge-Pro/releases/latest) 下载模块 ZIP。
2. 在 KernelSU 管理器中选择本地模块安装。
3. 按管理器提示完成安装或重启，再从模块页面打开 WebUI。
4. 升级前建议备份配置目录；覆盖升级时保留已有规则、定时配置和历史记录。

## KernelSU 官方模块目录

项目使用根目录 `module.yaml` 描述模块，并通过不可变 GitHub Release 发布安装包。默认分支提交先由 CI 重建 ARM64 扫描器并生成可安装 ZIP；推送与该提交匹配的 `v*` 标签后，发布工作流下载同一提交的成功构建产物，复核 ZIP 与模块元数据，再发布不可变 Release。模块首次上架仍需管理员在 [KernelSU Developer Portal](https://developers.kernelsu.org) 提交仓库并通过一次性审核；上架后，后续合格的新 Release 会自动同步到官方模块目录。详见 [KernelSU 官方目录与自动更新指南](docs/KERNELSU_MODULES.md)。

## 免责声明

本项目按现状提供，不保证适配所有设备、ROM、Root 管理器或第三方应用。清理行为可能造成数据丢失、应用异常或需要重新下载资源。使用者应自行判断扫描结果、确认删除目标并承担操作后果。项目不构成数据恢复、安全审计或专业维护服务。
