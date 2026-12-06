<p align="center">
  <img src="Resources/GeminiAXIcon.png" width="112" height="112" alt="Gemini AX 图标" />
</p>

<h1 align="center">Gemini AX</h1>

<p align="center">
  <strong>Gemini 桌面版（macOS）自动命令审批与本机脚本执行助手。</strong>
</p>

<p align="center">
  <a href="README.md">English</a> · 简体中文
</p>

---

## 为什么要做 Gemini AX？

用 Gemini macOS 桌面版写代码、跑工程，有两个非常折磨人的痛点：

1. **没有「Approve for me」和「Full access」模式**：几乎每条命令都会弹确认卡片，人必须一直守在电脑前不停点「允许」，非常消耗精力。
2. **沙盒限制无法执行联网 Bash（`POLICY_DECISION_DENY`）**：像 `git push`、`wrangler pages deploy`、线上验收这类外网命令会被沙盒直接拦截，最后还是得人手动把代码块复制粘贴到终端里跑。

**Gemini AX** 是一个原生 macOS 菜单栏工具（纯 Swift + Accessibility API），就是为了让 Gemini 真正替你干活，同时保留清晰的安全底线：常规非破坏性操作全自动放行/执行，只有高危或破坏性命令才弹窗请你人工拍板。

## 工作流与核心原理

无论是 Gemini 弹出的**「运行命令」确认卡片**，还是对话里带 `# gemini-ax:run` 标记的**本机执行脚本**，都统一走同一条**三层审批链**：

1. **第一层：`rules.json` 本地规则**
   - 命中放行规则（`allowedDiagnostics`、`allowedCommands`、`trustedADBHosts`）→ **立即自动放行/执行**。
   - 命中强制审核名单（`reviewCommands`）→ **直接弹窗人工审核**（绝不越权自动放行）。
2. **第二层：Jev AI 安全审核（可选）**
   - `rules.json` 未命中的命令，自动发送给 [TypeSafe Jev](https://api.typesafe.ai/v1/systemone)（`jev-latest`）审核。
   - 默认采用**「非破坏性默认放行、只拦高危操作」**策略：常规开发、构建、测试、本地 git、ADB 安装调试（`adb install -r`、`am start/force-stop`）、正常 `git push`、`wrangler pages deploy`、临时目录清理都会自动通过；破坏性删除（`rm -rf` 删除项目/用户文件）、`sudo`、`git reset --hard`、`git push --force`、窃取密钥/Keychain、`curl | sh` 等高危操作会被拦截。
3. **第三层：人工审核弹窗兜底**
   - 只有 Jev 未通过、接口不可用或关闭 Jev 时，才会弹出置顶审核窗口，并在顶部直接展示安全分或未通过原因，由你决定是否放行。

## 两种接管模式

### 1. 自动点击 Gemini 命令确认卡片
通过 macOS `AXObserver` 监听 Gemini 桌面版（`com.google.GeminiMacOS`），实时读取「运行命令」卡片中的命令正文，过审后自动通过 `AXPress` 点击「允许」。

### 2. 自动接管 `# gemini-ax:run` 本机脚本（安全突破沙盒限制）
当 `git push`、Cloudflare Pages 部署等命令被 Gemini 沙盒以 `POLICY_DECISION_DENY` 拦截时，让 Gemini 在正文引导句中提及 `# gemini-ax:run`，并在代码块首尾加上 `# gemini-ax:run` 与 `# gemini-ax:end`：

```bash
# gemini-ax:run
cd /path/to/your/project && git push origin main
# gemini-ax:end
```

`Gemini AX` 会自动完成：
- 检测已生成完毕的回复，无感提取完整脚本（自动备份并立即还原你原本的剪贴板）。
- 走同一套 `rules.json` → Jev 审核 → 未通过才弹窗的审批链。
- 在本机 `/bin/zsh -lc` 中执行（自动包含 `/opt/homebrew/bin`、完整外网与本机 git / Cloudflare / SSH 凭证）。
- 执行完毕播放 `Hero` 提示音，并在屏幕右上角弹出不抢焦点的原生毛玻璃 HUD 气泡（点击气泡可直接打开 `last-run.log`）；同时按 SHA-256 持久化去重，历史对话绝不重复触发。

## 快速开始

### 环境要求
- macOS 13+，已安装 Xcode Command Line Tools（`xcrun swiftc`）
- Gemini macOS 桌面版（`com.google.GeminiMacOS`）
- 钥匙串中有一个名为 **`Gemini AX Local Signing`** 的本机代码签名证书（确保每次重新打包后，macOS 辅助功能权限自动保留无需重授）

### 编译、安装与启动

```bash
git clone https://github.com/vorojar/gemini-ax.git
cd gemini-ax
./script/build_app.sh --launch
```

脚本会自动编译、签名、运行 `--check` 自检测试、更新 `dist/Gemini AX.app`、同步覆盖到 `/Applications/Gemini AX.app` 并启动菜单栏应用。

首次启动后，请在 **系统设置 → 隐私与安全性 → 辅助功能** 中为 **Gemini AX** 开启权限。

## 配置说明

### `rules.json`
配置文件位于 `~/Library/Application Support/Gemini AX/rules.json`（可直接从菜单栏「**授权规则 → 编辑 rules.json…**」打开）：

| 字段 | 说明 |
| --- | --- |
| `autoAllowBuiltInDiagnostics` | 自动放行内置只读诊断命令（`/usr/bin/true`、`/bin/pwd`、`/usr/bin/uname -m`）。 |
| `allowedCommands` | 手动点击「允许并记住」保存下来的安全命令。 |
| `trustedADBHosts` | 信任的局域网 ADB 设备 IP（无线调试端口变化后依然自动放行）。 |
| `reviewCommands` | 强制人工审核名单（命中后不会交由 Jev 自动放行）。 |
| `jevEnabled` | 开启「未命中规则时由 Jev 审核」。 |
| `jevConfigurationPath` | 包含 `TYPESAFE_API_KEY` 的 `.env` 文件路径（默认 `~/Library/Application Support/Gemini AX/.env`）。 |
| `jevThreshold` | 可选安全分通过阈值（`0.5`–`1.0`，默认 `0.80`）。 |
| `jevInstructions` | 可选自定义 Jev 审核提示词，用于覆盖默认审核策略。 |
| `autoRunMarkedScripts` | 是否自动接管 `# gemini-ax:run` 标记脚本（默认 `true`）。 |

### 配置 Jev API Key
在 `~/Library/Application Support/Gemini AX/.env` 中（或通过菜单栏「选择 Jev 配置文件…」指定）按 `KEY=VALUE` 格式填入环境变量名 `TYPESAFE_API_KEY` 与对应的 TypeSafe 密钥（格式为 `apikey_<id>_<secret>`）。

### 配合 Gemini 的推荐记忆/提示词
把下面这段存进 Gemini 的长期记忆，以后被沙盒拦下就会自动触发：

> 当需要本机执行的命令（如 `git push`、`wrangler pages deploy` 等）被 `POLICY_DECISION_DENY` 拦截时，请在代码块前的引导句中提到 `# gemini-ax:run`，并在 bash 代码块首行写 `# gemini-ax:run`、末行写 `# gemini-ax:end`，以便 Gemini AX 自动审核并在本机执行。普通教学或示例片段不要加这个标记。

## 命令行与调试

```bash
./script/build_and_run.sh --check       # 运行内置规则、Jev 与脚本解析单元测试
./script/build_and_run.sh --scan        # 单次扫描当前 Gemini 窗口
./script/build_and_run.sh --inspect-ax  # 打印最近会话的 AX 节点结构用于排障
```

## 目录结构

- `main.swift` — 程序入口、CLI 参数与 `--check` 自检用例
- `GeminiAX.swift` — macOS 辅助功能（`AXObserver`）监听、命令卡片识别与回复脚本提取
- `GeminiMenu.swift` — 菜单栏控制、三层审批状态机、人工审核弹窗与右上角毛玻璃 HUD 气泡
- `ApprovalRules.swift` — `rules.json` 规则匹配、迁移与持久化
- `JevReview.swift` — TypeSafe Jev（`jev-latest`）异步安全审核模块
- `LocalScriptRunner.swift` — `# gemini-ax:run` 提取、SHA-256 去重、`/bin/zsh -lc` 执行与日志落盘
- `script/build_app.sh` — `.app` 打包、签名、自检与 `/Applications` 同步安装脚本

## 开源协议

[MIT](LICENSE)
