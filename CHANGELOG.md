# AutoPurge Pro 更新记录

本文件作为 GitHub Release 更新说明来源。版本号、versionCode 和下载文件以对应 Release ZIP 内的 `source/module.prop` 为准。

## v5.0.1-dev

- 修复移动端 WebView 资源缓存导致的页面更新不生效问题。
- 调整“我的”页面快捷入口布局，修正安装包扫描选择控件的可见性与触控布局。
- 安装包扫描增加逐项选择、全选和安全范围内的手动删除。
- 保留重复文件只读识别、大文件受保护目录和清理执行器二次校验。

## v5 系列安全基线

- 应用私有目录只允许精确 cache 路径进入清理流程。
- 清理执行采用目录 FD 相对操作并拒绝跟随符号链接。
- 扫描不完整、截断或存在错误时阻止破坏性操作。
- 原生 ARM64 扫描器由 CI 从 C 源码构建，不以仓库中的历史二进制包作为发布输入。

## 发布规则

正式版本通过 `.github/workflows/publish-release.yml` 发布。推送 `v*` 标签后，工作流重建 ARM64 扫描器，并使用 KernelSU 官方 module-release action 校验、打包和发布不可变 Release。
