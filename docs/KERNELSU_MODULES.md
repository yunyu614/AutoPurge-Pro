# KernelSU Modules 官方目录与自动更新

本仓库已按 KernelSU Modules 的目录规范准备元数据和发布工作流。模块 ID 固定为 `Clear_Rubbish`，不要在已经上架后修改。

## 当前仓库配置

- 根目录 `module.yaml`：官方目录展示名称、简介、描述文档、兼容性与 Release ZIP 匹配规则。
- `MODULE_DESCRIPTION.md`：官方模块详情页使用的描述。
- `source/module.prop`：模块安装包内的 ID、版本、版本码和 `updateJson`。
- `.github/workflows/publish-release.yml`：推送 `v*` 标签后重建 ARM64 扫描器，并调用 KernelSU 官方 `module-release` action。
- Release ZIP 资产命名由官方 action 生成：`Clear_Rubbish-<versionCode>-<version>.zip`。

## 首次上架：需要仓库管理员完成一次

以下是 GitHub 仓库设置和 Portal 操作，不能仅通过提交代码替代：

1. 打开 GitHub 仓库 Settings → General → Releases，启用 **Release immutability**。该设置不会追溯锁定此前发布的旧 Release。
2. 安装 [KernelSU Modules GitHub App](https://github.com/apps/kernelsu-modules/installations/new)，仅授权本仓库即可。该 App 读取模块元数据和文档，并向提交记录写入验证 Check Run。
3. 登录 [KernelSU Developer Portal](https://developers.kernelsu.org)，在 My repositories 中找到本仓库。
4. 先运行 **Precheck**，修复所有错误；再执行 **Submit**，模块 ID 使用 `Clear_Rubbish`。
5. 等待官方维护者完成首次审核。审核状态、每次 Release 的 ZIP 检查结果都可在 Portal 和提交记录的 KernelSU Modules Check Run 中查看。

## 后续发布：自动同步

1. 更新 `source/module.prop` 中的 `version` 和严格递增的 `versionCode`。
2. 更新根目录 `CHANGELOG.md`，使其对应本次版本说明。
3. 将完成验证的提交推送到默认分支。
4. 推送新的版本标签，例如 `v5.1.0`。
5. `publish-release.yml` 自动从 C 源码构建 ARM64 扫描器，并由官方 action 执行 ZIP 校验、创建草稿 Release、上传唯一模块 ZIP、最后发布为不可变 Release。
6. 模块已通过首次审核后，KernelSU Modules 会自动接收新 Release。通常数分钟内完成同步，兜底同步约 15 分钟。

不要覆盖、移动或重复使用已发布的不可变 Release 标签。若发布包有错误，应修复后递增 versionCode 并发布新版本。

## 更新 JSON

模块包中的 `updateJson` 指向：

`https://modules.kernelsu.org/api/v1/modules/Clear_Rubbish/update.json`

KernelSU Modules 在模块正式收录后提供经过验证的更新清单。首次提交审核尚未通过前，该地址不代表模块已经上架或更新服务已可用。

## 重要边界

- KernelSU Modules 负责索引不可变 GitHub Release，不托管或重建模块 ZIP。
- 首次上架需要人工审核；首次上架后的新版本不需要重复审核。
- 官方目录的结构校验和 SHA-256 校验不等于代码安全审计，也不代表所有设备已完成真机测试。
- 每个可收录 Release 必须是已发布、不可变，并且恰好有一个符合 `assetPattern` 的模块 ZIP；ZIP 根目录必须直接包含 `module.prop`。
