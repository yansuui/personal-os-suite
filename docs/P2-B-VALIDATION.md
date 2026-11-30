# P2-B 开发验证与交付记录

本阶段接续用户已确认通过的 P2-A，使用独立分支 `feature/p2b-confirmed-proposals-20261127`，基线提交 `ba367fd5fd81892ef8bc6e4e80d78fc363d10a52`。产品规则以[冻结契约](../packages/contracts/PHASE-2B-GOAL-PROPOSALS.md)为准。P2-A 的设备验收结果不能作为本阶段验收结果。

## 功能与数据边界

- 助手保留原普通发送，使用单独的“生成草案”意图提出新目标及初始任务，或对关联的 active 目标提出文本变更。
- 草案完整显示目标和每项任务的原值、新值与清空字段，并标明尚未保存。生成、读取和预览不会修改目标或任务。
- 确认或放弃都先在手机按服务器和设备身份原子保存原草案 ID、动作与 commandId，再发送一个完整事务请求。回执丢失时只重试同一命令。
- 确认必须使用生成时的完整 viewRevision；任何目标或任务变化都会使草案过期。草案不能换版本强行重发，也不能局部执行。
- 服务端在同一事务保存业务变更、任务历史、草案最终状态和完整首次回执。跨设备重复确认也返回首次结果，不再次执行。
- 不包含状态建议、历史改写、删除、工具或桌面执行、每日计划。所有本地验证仅使用隔离 SQLite、HTTP 和模型替身，不部署或修改生产数据。

## 本地与原生验证

本阶段实现、本地回归、独立审查与原生构建已完成，状态为 `READY_FOR_LOCAL_INSTALL`。以下只登记实际执行的结果；生产启用、设备安装与真机验收仍未执行。

| 层级 | 命令或证据 | 状态 |
| --- | --- | --- |
| 云端草案失败基线 | `node --test test/goal-proposals.test.ts` | 实现前 11 项失败，入口与 capability 缺失 |
| 云端类型与定向回归 | `pnpm run typecheck`；`node --test test/goal-proposals.test.ts test/goal-proposal-worker.test.ts`；`pnpm test` | 类型检查通过；草案 29/29、cloud 包兼容回归 121/121 通过 |
| 手机静态契约 | `node apps/iphone/scripts/validate-minimal-v2.cjs` | 13 组通过；41 份 Swift 源码、17 份 XCTest 源文件、135 个测试方法、52 份字面 JSON 夹具（仅静态校验） |
| 精确源码包驱动 | `python -B -m unittest discover -s apps/iphone/scripts -p test_ios_source.py` | 13 项，12 通过、1 因 Windows 不支持符号链接权限跳过 |
| 独立源码审查 | 云端、POSCore、POSFeatures | 两端复审完成；iPhone 两个实质缺口已修复，云端未发现可证实的实质问题；未由审查员独立复跑测试 |
| macOS XCTest、Release、IPA | `ios-ipa` Actions，精确提交 `85a115a9c6a41047674d10af9d1465b59c087d1a`，run `46367576853` | Xcode 16.4 / iPhone 16 模拟器：POSCore 78/78、POSFeatures 57/57，通过；无签名 iPhoneOS Release 和 IPA 打包通过 |
| 真机、真实模型与生产启用 | 独立的后续发布与验收 | 尚未执行 |

已修正源码审查发现的运行关联问题：状态轮询不能把原回执中明确的无目标关联改为另一目标，亦不能清除原有关联；新增相同关联允许更新状态的回归。

首次确认必须读到同一 run、同一目标、同一 baseViewRevision 的快照。目标正文替换和任务文本修改必须有完整、未截断的原值；未编辑的进展/结果字段截断及其他任务省略不影响当前编辑。已落盘命令仍允许在原快照不可用时重试原 action/commandId，以读取首次持久回执。

已将普通目标详情的不变量校验复用于草案保存回执：拒绝重复任务 ID、跨目标任务、非法版本、任务数超限和汇总不符，解码失败保留原命令为未确认，不把畸形回执当作保存成功。真实 XCTest 执行结果以最终 macOS 日志为准。

## 源码和构建

Windows 无 Xcode。云端定向测试与原生 CI 均需通过，才提供可安装的无签名 IPA。沿用已有公开仓库 `yansuui/personal-os-suite` 与 `ios-ipa` 工作流，只推送本独立分支的审核范围；不合并 main、不自动部署云端。

精确 iOS 源码包由[快照工具](../apps/iphone/scripts/ios_source.py)生成，包含三份冻结契约与所有未提交 Swift 输入；不携带数据库、配对凭据或 DSH profile。构建流程见[macOS 驱动说明](P2-A-MACOS-VALIDATION.md)，此工具沿用原入口但新增了 P2-B 契约。每次源码、测试或工程配置变化后都必须重建快照，不能引用旧 sourceHash 证明新版本。

2026-11-30 首轮快照 `apps/iphone/build/p2b-validation-20261130/ios-source.zip` 对应 `96aa06e`，80 项输入，`sourceHash=d408bc7a9775afed4fcf3f60abc804e8d5690e5d44f64a2d19f670222c3bba46`，ZIP SHA-256 为 `a4e349caea92c850aba485959a8de6d979e58bf137f99d1eb35679b7e8c94fe7`。

[首轮原生 CI](https://github.com/yansuui/personal-os-suite/actions/runs/46364222240) 实际执行 POSCore 78 项（3 条失败断言）、POSFeatures 57 项（全过）。三个失败都来自测试夹具的替换模式多了一个引号，未改动原合法 JSON：非法 dueDate、缺少 baseViewRevision、pending 却带 appliedGoalId。只修正三个模式并新增夹具必须改变原文的断言，不放宽产品校验；此小改已独立复审。

修复后快照 [ios-source-r2.zip](../apps/iphone/build/p2b-validation-20261130/ios-source-r2.zip) 为 80 项输入，`sourceHash=6eb77af26d9f730cd76259157612c8895c834d63ca23c4ab6f33f737d98e6673`，ZIP SHA-256 为 `f36142ea963161aade2c972db03f6dfb3ed0d7ffe853c9b247926583492d6f22`。已在修复提交上重新计算并核对相同 sourceHash。

[第二轮原生 CI](https://github.com/yansuui/personal-os-suite/actions/runs/46367576853) 对精确提交 `85a115a9c6a41047674d10af9d1465b59c087d1a` 完成 135/135 XCTest、无签名 iPhoneOS Release、IPA 打包与 artifact 上传。完整[原生日志](../apps/iphone/build/p2b-validation-20261130/ios-ci-r2.log)含 `TEST SUCCEEDED` 和 `BUILD SUCCEEDED`；[运行状态回执](../apps/iphone/build/p2b-validation-20261130/ios-ci-r2.json)记录同一提交及各步骤成功状态。既有工作流仅上传 IPA，xcresult 未作为独立 artifact 取回。

交付 [POSApp-unsigned.ipa](../apps/iphone/build/p2b-validation-20261130/ipa-r2/POSApp-unsigned.ipa)：`com.personalos.ios`，版本 `0.1.0 (6)`，1,451,573 字节，SHA-256 `f66a6b933aef719906a0e9c192fd76bbb31f5cc35b987f4817ee3e920b92c1c0`。Windows 已分别用技能验包工具与仓库 `inspect_ipa` 核验 ZIP 完整性、arm64 Mach-O 主程序、两个内嵌框架、应用 ID 和版本；结果见[验包回执](../apps/iphone/build/p2b-validation-20261130/ipa-r2/ipa-verification.json)。状态为 `READY_FOR_LOCAL_INSTALL`，未打开 Sideloadly、签名或安装。IPA 沿用已有生产 API 地址，但本轮未部署或启用 P2-B；生产未启用时客户端会保持草案入口不可用。

[云端 CI](https://github.com/yansuui/personal-os-suite/actions/runs/46364220344) 已在 Linux/Node 24 上为 `96aa06e` 完成类型检查及 121/121 回归。后续 `85a115a` 只修正 iPhone 测试夹具与文档，没有云端源码差异。CI 日志与状态回执保存在同一本地 build 目录，未推送运行数据。

字段限制沿用 P2-A 实际规则：标题非空，nullable 文本允许空串；P2-A 没有额外的单字段长度上限，本阶段未自行新增。P2-B 的整体 JSON 16000 字符、summary 500 字符、最多 10 项变更和每目标 100 条任务上限仍严格执行。

## 后续启用与回滚顺序

以下为后续发布准备，不表示本轮已执行：

1. 备份生产 SQLite 并记录原表、记录和配置；部署兼容 API，保持 `POS_GOAL_PROPOSALS_ENABLED=0`。
2. 停止旧 worker 领取，处理旧在途运行；更新可声明 `goalProposalsVersion:1` 并独立校验结构化 JSON 的 worker。
3. 验证 worker 健康和现有普通聊天、目标问答；再启用草案 gate，最后使用新版 iPhone 验收。
4. 关闭 gate 可停止新的草案生成；已存在草案和运行仍保持 marker、确认与租约规则。回滚旧 worker 前须隔离未完成草案 run，不能把新目标草案（goalId=null）当作普通聊天。
5. 回滚程序保留新表、目标任务、草案与回执，不用旧库覆盖用户新写入数据。

## 手机验收场景

- 不关联目标生成新目标和任务：预览前后云端业务记录不变，明确确认后一次性保存。
- 关联目标生成修改：核对每个原值、新值与字段清空；保存不改变任务状态。
- 草案生成后另一设备修改任一任务：确认提示目标或任务已更新，重新生成后再核对。
- 断网、强退以及确认已生效但回执丢失：原草案、意图、命令和幂等键保留；恢复原操作不重复创建。
- 两台设备同时确认同一草案：一次业务变更，两端读取相同首次结果。
- 放弃、存储空间不足、身份切换后的迟到响应与缓存离线查看：状态真实，不误报已保存。
- 原普通聊天、目标问答、取消和前后台切换继续执行原回归。
