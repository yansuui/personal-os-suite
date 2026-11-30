# Personal OS · 三端工程（新）

个人助手的独立仓库：**云端服务 / DSH 桌面插件 / iPhone 原生客户端**共用一套协议，
与旧的 `dsh-plugins/dsh-personal-os` 插件仓库**完全隔离**（旧仓库不再承接新功能）。

> 当前状态：P2-A 已由用户确认核心真机流程通过；P2-B 变更草案、确认事务和恢复流程已完成实现、独立审查及原生构建，提供 iPhone `0.1.0 (6)` 无签名 IPA。P2-B 尚未部署或真机验收。
> P2-B 规则见[冻结契约](packages/contracts/PHASE-2B-GOAL-PROPOSALS.md)，实际测试、构建与尚未执行的边界见[验证记录](docs/P2-B-VALIDATION.md)。

## 目录

```
.
├── apps/
│   ├── iphone/        原生客户端（SwiftUI + XcodeGen，Windows 上可开发）
│   ├── cloud/         v2 API、SQLite、模型 worker 与隔离回归
│   └── dsh-plugin/    DSH 插件（占位，旧实现待迁入）
├── packages/
│   └── contracts/     最小 v2、P2-A 与 P2-B 冻结契约
└── .github/workflows/ CI：测试 + 无签名 IPA
```

## iPhone 客户端

- 工程入口：`apps/iphone/project.yml`（XcodeGen 生成，不提交 `.xcodeproj`）
- 接口契约：`apps/iphone/CONTRACT.md`
- 构建与装机：`apps/iphone/README.md`
- 本机（Windows）没有 Swift 工具链，**编译与单测以 CI 为准**

最短路径：

1. push 到 `main` → Actions 自动跑 `ios-ipa`；
2. 下载 `POSApp-unsigned-ipa`；
3. 用 Sideloadly 装到 iPhone（免费账号 7 天签名）。

## 与旧仓库的边界

| 内容 | 位置 |
|---|---|
| 旧插件（只读，冻结） | `C:\Users\QUIZ\Desktop\project\dsh-plugins\dsh-personal-os` |
| 拆分判断与四份审计 | 旧仓库 `docs/split/` |
| 新功能与新代码 | 本仓库，`apps/**` |

旧仓库不再新增功能；需要迁移的部分按审计报告（`01`~`04`）逐块搬入本仓库。
