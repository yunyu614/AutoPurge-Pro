<div align="center">
  <img src="assets/readme/autopurge-hero.svg" alt="AutoPurge Pro" width="100%">

  # AutoPurge Pro

  **Android Root 清理模块 · 安全扫描 · 空间分析**

  <a href="https://github.com/yunyu614/AutoPurge-Pro/releases/latest">下载模块 ZIP</a> ·
  <a href="https://github.com/yunyu614/AutoPurge-Pro/releases">历史版本</a> ·
  <a href="https://github.com/yunyu614/AutoPurge-Pro/issues">问题反馈</a>
</div>

---

## 项目定位

**AutoPurge Pro 是一个安装在 KernelSU 等 Root 模块管理器中的模块，不是独立 Android APK 应用。**

项目通过模块 ZIP 安装。Shell 后台、C 原生扫描引擎和 WebUI 都包含在模块内部，由 Root 模块管理器提供运行环境与权限。项目不需要单独安装配套 APK，也不包含 Android Studio / Gradle APK 应用工程。

## 四个主入口

- **首页**：设备与模块状态、清理概览、服务状态。
- **清理**：应用缓存、系统垃圾、卸载残留候选。
- **文件**：共享存储空间分析、文件类型统计、大文件排行、重复文件识别，以及安装包文件扫描。大文件排行允许用户明确勾选受保护范围之外的普通文件并手动删除；重复文件与安装包扫描仍为只读。
- **我的**：规则、定时任务、日志、外观与模块信息。

文件页里的“APK 扫描”仅指扫描手机存储中已有的 .apk、.xapk、.apks、.apkm 文件。它不是 AutoPurge Pro 应用安装包。文件页提供只读识别；另有独立的 APK 自动清理开关，仅作用于用户配置的下载目录内 .apk、.xapk、.apks、.apkm 文件，且会进行路径边界和符号链接检查。

## 核心能力

### 应用缓存扫描
- 解析 Android 系统包清单，自动发现已安装应用。
- 根据 UID 与 dataDir 推导 CE、DE 和外部缓存目录。
- 支持多 Android 用户，不依赖逐个手工添加应用路径。
- 只将精确的 cache 目录列为应用缓存清理候选；不把应用数据根目录当作清理目标。

### 系统垃圾扫描
- 根据设备品牌加载对应规则。
- 候选项显示风险级别与是否允许清理。
- 只有通过路径白名单和风险级别检查的精确规则才可进入清理流程；其他项目仅扫描展示。

### 卸载残留与空间分析
- 识别卸载后遗留的目录，作为候选展示。
- 应用数据占用、共享存储文件类型和大文件分析默认只读展示。
- 大文件排行仅对保护范围之外的普通文件提供逐项勾选与二次确认删除；照片、视频、文档目录、Android/data、Android/obb、Android/media、模块配置目录等保持保护。
- 重复文件与安装包扫描只负责识别，不提供自动删除；对无法可靠判定归属或用途的内容，不提供自动删除入口。

### 原生安全清理引擎
- C 语言实现，使用 Android NDK 构建 ARM64 PIE 可执行文件并动态链接 Bionic；校验 ELF 页面与 TLS 对齐要求。
- 使用目录文件描述符相对操作，拒绝跟随符号链接。
- 应用私有目录仅允许精确缓存路径；files、数据库、偏好设置和媒体目录不属于普通缓存。
- 清理扫描与执行分离，执行端再次校验路径。
- 路径通过标准输入传递，不直接拼接进 Shell 命令。

## 技术结构

```
source/
  engine/       C 扫描与清理引擎、品牌规则
  bin/          Shell 控制脚本与后台调度
  webroot/      模块 WebUI
  META-INF/     模块安装入口
  module.prop   Root 模块元数据
  install.sh    安装逻辑
  service.sh    启动服务
  uninstall.sh  卸载清理
```

CI 从 source/engine/autopurge_scan.c 使用 Android NDK 构建 ARM64 扫描器，再将 source/ 打包为可安装模块 ZIP。**正式交付物是模块 ZIP，不是 APK。**

## 兼容性与验证边界

- Android 8.0+，ARM64。
- 目标运行形态：KernelSU 模块；代码中保留兼容其他 Root 模块管理器的桥接处理，但不同管理器仍需实机验证。
- GitHub Actions 覆盖 Shell 语法、C 主机编译、清理锁并发与信号恢复、清理边界、符号链接保护、APK 文件头识别、重复文件只读识别、递归扫描预算、WebUI JavaScript 语法，以及 Android NDK ARM64 构建和模块 ZIP 打包。
- CI 通过不等于真机验收通过。不同 ROM、Android 版本、SELinux 策略和模块管理器的 WebUI 桥接行为仍需设备验证。

## 安装

1. 从 GitHub Releases 下载模块 ZIP。
2. 打开 KernelSU 管理器的模块安装入口，选择本地 ZIP。
3. 按管理器提示完成安装并重启/重新加载模块。
4. 从模块管理器打开 AutoPurge Pro WebUI，检查 Root 桥接和服务状态。

升级前建议备份模块配置与规则。不要将源码仓库里的历史 ZIP 当作当前构建产物；优先使用最新 Release 或对应 CI 的模块 ZIP artifact。

## 安全提示

Root 清理具有破坏性。扫描结果不代表所有候选都适合删除；尤其是系统日志、卸载残留和应用外部目录，必须结合实际用途判断。当前未在所有目标设备完成实机验证，请先备份重要数据，并从小范围、低风险候选开始验证。

## 开发状态

当前 v5 重构重点是清理路径安全、真实多用户缓存发现、四入口 WebUI 和可重复构建的 ARM64 模块包。APK 文件扫描目前是只读识别，不是 APK 应用开发或安装功能；独立 APK 清理任务可选开启，范围限定为用户配置的下载目录。重复文件识别已提供只读初版；完整文件管理、回收站和统一任务管理仍属于后续工作。