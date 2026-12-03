<!-- AutoPurge Pro README -->

<div align="center">
  <img src="assets/readme/autopurge-hero.svg" alt="AutoPurge Pro 项目品牌横幅" width="100%">

  # 🧹 AutoPurge Pro

  ### 智能清理 · 空间分析 · 系统维护

  **装上就能用，不用为每个应用手写清理路径。**

  面向 Android Root 用户的自动发现、安全清理与空间分析工具

  <p>
    <a href="https://github.com/yunyu614/AutoPurge-Pro/releases/latest"><img src="https://img.shields.io/github/v/release/yunyu614/AutoPurge-Pro?style=for-the-badge&logo=github&label=最新版本&color=6378e8" alt="Latest Release"></a>
    <img src="https://img.shields.io/badge/Android-Root-3c9b87?style=for-the-badge&logo=android&logoColor=white" alt="Android Root">
    <img src="https://img.shields.io/badge/KernelSU-优先适配-1686a8?style=for-the-badge" alt="KernelSU">
    <img src="https://img.shields.io/badge/WebUI-可视化管理-8069cf?style=for-the-badge" alt="WebUI">
  </p>

  <p>
    <a href="https://github.com/yunyu614/AutoPurge-Pro/releases/latest">⬇️ 下载最新版</a>
    &nbsp;·&nbsp;
    <a href="https://github.com/yunyu614/AutoPurge-Pro/releases">📦 历史版本</a>
    &nbsp;·&nbsp;
    <a href="https://github.com/yunyu614/AutoPurge-Pro/issues">💬 问题反馈</a>
  </p>
</div>

---

## 📌 这是什么

AutoPurge Pro 是一个 KernelSU / APatch / Magisk 模块，装上之后它会自己读系统包清单，把设备上装了哪些应用、各自占了多少空间、哪些是能安全清理的缓存全部列出来，你勾选要清的，它再动手。

不需要你为每个应用手工添加清理路径，也不需要你自己去翻 `/data/data` 下面几十个目录找缓存。

**它只做清理这一件事**，原先的文件整理/归档功能在 v4.5.0 已经整条移除了。

---

## ✨ 核心能力

### 独立扫描引擎

模块内置一个用 C 写的静态可执行文件 `engine/autopurge_scan`，698KB，不依赖 NDK、不依赖任何运行时库，直接跑在设备上。

```
apps        应用清单（读 /data/system/packages.list）
cache       各应用缓存占用，含分页
system      系统垃圾（按品牌规则表）
corpse      卸载残留
appsize     各应用真实总占用（私有数据 + Android/data + obb）
storage     大文件排行与类型统计
brand       设备品牌识别
clean       清理执行器
```

应用清单直接解析系统包文件，不走 `pm list packages`——部分 ROM 会把那条命令拦掉，包文件更可靠。品牌识别读 build.prop，文件里没有就回退 `getprop`。

### 四类扫描

| 扫描 | 内容 | 处理方式 |
|---|---|---|
| 应用缓存 | `cache` 目录，按占用降序 | 勾选后清理 |
| 系统垃圾 | ANR、tombstone、日志、临时文件 | 按规则表，L2 可清 |
| 卸载残留 | 已卸载应用的 `Android/data` 目录 | 手动确认，默认不勾 |
| 应用占用 | 应用私有数据、外部存储、obb | 只读展示，不清理 |

系统垃圾规则按品牌分段存放，引擎只加载通用段和本机品牌段：

```
[common]    /data/anr、/data/tombstones、/data/system/dropbox …
[xiaomi]    /data/miui/logs、/data/xiaomi/logs、MIUI/debug_log …
[huawei]    /data/log/hwlog、/data/vendor/hwlog …
[oppo]      /data/oplus/log、/data/vendor/oplus/log …
[vivo]      /data/vivo/log、/data/vivo/debug …
[samsung]   /data/log/dumpstate、/data/log/*_log …
```

加新品牌只是往表里加一段，不改代码。

### 安全清理执行器

扫描和删除彻底分离。扫描只产生候选，执行器拿到路径后要过六道检查：

```
1  必须是绝对路径
2  不能含 .. 或引号、反引号、管道符
3  必须落在允许清理的根目录内
4  逐级检查不能有符号链接
5  不能命中保护名单
6  必须是目录或普通文件
```

默认 dry-run，加 `--apply` 才真删。删目录时清空内容但保留目录本身，免得应用下次启动因为缓存目录不存在而重建失败。

**永久拒绝的路径**：`/data/system`、`/data/misc`、`/data/adb`、`/data/app`、`/data/dalvik-cache`、微信 `MicroMsg`、应用 `files`/`databases`/`shared_prefs`/`app_webview`、用户媒体目录。

**`Android/data` 下只放行 `cache` 和 `code_cache`**。游戏预下载、资源包、`files` 目录一律拒绝——那些删了要重下几十 GB。

### 白名单

白名单真正参与判定，不是摆设：

```
/data/media/0/DCIM/           路径前缀匹配
/data/data/com.tencent.mm/MicroMsg/
com.tencent.mm                包名匹配，整个应用不参与扫描与清理
```

路径和包名混写，以 `/` 开头的按路径前缀，其余按包名。

---

## 🖥️ 界面

四个入口，深浅色和五种主题色可切换。

**概览** — 守护状态、累计统计、存储占用条、自动清理总开关（常驻），各项子任务收在折叠里。

**清理** — 扫描按钮，三块结果：应用缓存（分页、搜索、全选、勾选清理）、系统垃圾、卸载残留（默认不勾）。另有应用占用排行，只读展示空间去向。

**规则** — 黑名单 / 白名单 / MT 名单三个标签，可视化增删改，保存直接写配置文件。

**设置** — 外观（主题、配色、语言）、定时计划、维护（重置统计、清空日志）、说明（列出所有会被拒绝的路径）。

所有清理操作都在后台执行，点完立刻返回，不会把界面卡住。

---

## 🛡️ 稳定性与安全

- 扫描不跟随符号链接，`/data/user/0` 与 `/data/data` 不会被重复统计
- 清理执行整套操作持任务锁，避免定时任务与手动清理并发
- 统计用 `df` 可用空间差值，不做任何估算
- 配置写入用临时文件 + 原子替换，断电不会留下半截文件
- 日志超过 1 MiB 轮转，保留一份备份

## 📱 运行环境

| 项目 | 要求 |
|---|---|
| 系统 | Android 8.0 及以上 |
| Root | KernelSU / APatch / Magisk |
| 架构 | arm64-v8a |
| 界面 | 模块管理器的 WebUI |

已在 HyperOS / Android 17（Redmi）实机验证，规则表覆盖小米、华为/荣耀、OPPO/realme/一加、vivo/iQOO、三星。

---

## 📥 安装

1. 下载 `AutoPurge_Pro_v4.5.0.zip`
2. 在 KernelSU / APatch / Magisk 里选择「从本地安装」
3. 安装向导会问是否立即启用自动清理，按需选择
4. 重启，或者打开模块 WebUI 点「应用并启动服务」

升级时用户配置不会被覆盖，旧版配置会自动补上新增字段。

---

## 🆕 更新记录

### v4.5.0 · 独立扫描引擎与界面重构

**新增**

- 独立扫描引擎 `engine/autopurge_scan`：纯 C、静态链接 698KB、无运行时依赖，本机交叉编译直出 Android 可执行文件
- 六道校验的清理执行器，扫描与删除彻底分离，默认 dry-run
- 应用真实占用统计（私有数据 + Android/data + obb），看清空间到底被谁占了
- 品牌识别与分段规则表：小米 / 华为 / OPPO / vivo / 三星
- 白名单真正生效：路径前缀与包名双匹配，命中即拒绝
- 应用缓存分页加载，支持搜索与批量勾选

**变更**

- WebUI 完全重写，四入口：概览 / 清理 / 规则 / 设置
- 清理操作改为后台任务，点完立即返回，不再卡界面
- 自动清理总开关外置到首页，子任务折叠收纳
- 底栏字号与对比度提升
- 安装后默认功能全开

**移除**

- 文件整理 / 归档功能整条链路（Shell 函数、WebUI 入口、路径配置、归档日志分类）
- `FilePaths.conf` 精简为仅保留 APK 清理所需的两个键
- 微信 `MicroMsg` 下会误删聊天数据的历史黑名单规则

**安全修正**

- 白名单此前只在界面显示条数，清理链路从未读取，已修复
- `Android/data` 下任何非 `cache` 路径一律拒绝删除
- 卸载残留默认不勾选，超过 512MB 的目录标红提示"可能是预下载"

### v4.4.4 · 之前版本

详见 [历史发布记录](https://github.com/yunyu614/AutoPurge-Pro/releases)。

---

## 📁 源码结构

```
source/
  engine/           独立扫描引擎（C 源码 + 规则表）
  bin/              控制脚本与既有守护程序
  webroot/          WebUI（index.html / app.js / style.css）
  Configuration_File/  默认配置与规则模板
  Main.sh / service.sh / action.sh / install.sh / uninstall.sh
```

引擎可以用本机 gcc 直接重新编译：

```bash
cd source/engine && ./build.sh
```

---

## ⬇️ 下载中心

<div align="center">
  <a href="https://github.com/yunyu614/AutoPurge-Pro/releases/latest">
    <img src="https://img.shields.io/badge/⬇%20DOWNLOAD-获取%20AutoPurge%20Pro%20最新版-5478e8?style=for-the-badge&logo=github&logoColor=white" alt="Download AutoPurge Pro">
  </a>

  <p>
    <a href="https://github.com/yunyu614/AutoPurge-Pro/releases/latest">🚀 最新版本</a>
    &nbsp;·&nbsp;
    <a href="https://github.com/yunyu614/AutoPurge-Pro/releases">📦 全部历史版本</a>
    &nbsp;·&nbsp;
    <a href="https://github.com/yunyu614/AutoPurge-Pro/issues">📝 提交问题与反馈</a>
  </p>
</div>

---

## 💬 问题反馈

遇到安装失败、WebUI 显示异常、扫描结果异常或清理失败，欢迎通过 [GitHub Issues](https://github.com/yunyu614/AutoPurge-Pro/issues) 反馈。

为了更快定位，建议附上：

- 设备型号与 Android 版本
- Root 管理器名称及版本
- 模块版本
- 出现问题的页面与操作步骤
- 相关日志（请先移除个人信息）

请勿上传账号密码、个人文件内容或其他敏感信息。

---

## ⚠️ 使用须知

- 本模块需要 Root 权限，会对应用缓存与系统临时目录执行删除操作。
- 执行清理前请确认勾选的项目，卸载残留默认不勾选。
- 修改名单与定时任务前，建议先了解其作用范围。
- 不同设备、系统版本与第三方模块环境可能导致行为差异。

**请在理解功能范围后使用。** 因配置、设备环境、第三方模块或误操作造成的数据损失，请自行承担相应风险。

---

## 📄 版权声明

**AutoPurge Pro**

版权所有 © 2026 **liancan**

未经作者书面许可，不得擅自复制、修改、分发、反编译、逆向工程或将项目用于其他商业用途。

完整版权及使用限制请参阅项目中的 `COPYRIGHT.txt`。

---

<div align="center">

### 🧹 AutoPurge Pro

**Scan · Clean · Verify**

<sub>扫描、清理、验证，每一步都看得见。</sub>

<sub>Designed by liancan · 2026</sub>

</div>
