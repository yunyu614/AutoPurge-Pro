# KernelSU Modules 官方目录与自动更新

模块 ID：`Clear_Rubbish`。AutoPurge Pro 已完成 KernelSU Modules 收录，后续版本通过不可变 GitHub Release 自动同步，无需重复提交首次审核。

## 当前发布配置

- 根目录 `module.yaml`：官方目录展示名称、简介、描述文档、兼容性与 Release ZIP 匹配规则。
- `MODULE_DESCRIPTION.md`：官方模块详情页使用的描述。
- `source/module.prop`：模块安装包内的 ID、版本、版本码和 `updateJson`。
- `.github/workflows/validate.yml`：静态检查、Android NDK ARM64 扫描器构建、ZIP 打包和构建产物上传。
- `.github/workflows/publish-release.yml`：标签触发发布；下载同一提交通过 CI 的 ZIP，复核后调用 KernelSU 官方 `module-release` action。
- Release ZIP 资产命名由官方 action 生成：`Clear_Rubbish-<versionCode>-<version>.zip`。

## 每次发布流程

1. 更新 `source/module.prop` 中的 `version` 和严格递增的 `versionCode`（正式版不要使用 `-dev` 等预览后缀；`versionCode` 必须高于此前所有已接受版本，包括预发布版本，且不能复用已发布版本码）。
2. 更新根目录 `CHANGELOG.md` 与 `MODULE_DESCRIPTION.md`（如功能描述有变化）。
3. 将完成验证的提交推送到默认分支，等待 `Validate and Build AutoPurge Pro` 的静态检查与构建任务全部成功。
   发布工作流在推送 tag 后也会先等待该提交的验证成功，最长 30 分钟；仍然建议确认验证通过后再推送 tag。
4. 确认构建产物属于该提交，且 ZIP 根目录直接包含 `module.prop`。
5. 创建与 `module.prop` 的 `version` 完全一致的标签，例如 `v5.0.4-ui`。
6. `publish-release.yml` 自动定位该提交的成功 CI 构建，下载对应 ZIP，检查 ZIP 完整性、模块 ID、版本和 versionCode，然后调用 KernelSU 官方 action 创建草稿、上传唯一模块 ZIP，最后发布为不可变 Release。
7. 模块已通过首次审核后，KernelSU Modules 会自动接收新的不可变 Release。通常数分钟内完成同步，最迟约 15 分钟兜底同步。

构建产物保留 90 天。发布必须使用与标签提交完全匹配的成功构建产物；若找不到产物、版本不匹配或 ZIP 校验失败，发布工作流会停止，不会发布不完整版本。

## 官方目录与更新 JSON

模块包中的 `updateJson` 指向：

`https://modules.kernelsu.org/api/v1/modules/Clear_Rubbish/update.json`

官方目录详情页：

- [AutoPurge Pro · KernelSU Modules](https://modules.kernelsu.org/zh-CN/modules/Clear_Rubbish/)

## 不可变发布规则

- 不要覆盖、移动或重复使用已发布的不可变 Release 标签。
- `versionCode` 必须高于此前已被 KernelSU Modules 接受的最高版本码。
- 若发布包有错误，修复后必须递增 `versionCode` 并发布新版本；已发布资产不能替换。
- 官方目录的结构校验和 SHA-256 校验不等于代码安全审计，也不代表所有设备已完成真机测试。
- 每个可收录 Release 必须是已发布、不可变，并且恰好有一个符合 `assetPattern` 的模块 ZIP。
