# LLM Balance

![License: MITNC-1.0](https://img.shields.io/badge/License-MITNC--1.0-blue.svg)

**English:** A [Kimi Code](https://www.kimi.com/code/docs/en/) plugin + macOS menu bar app that shows the remaining quota / balance of every provider configured in Kimi Code — Kimi Code plan, DeepSeek, Z.AI Coding Plan, MiniMax Token Plan, Moonshot — plus WorkBuddy credits, Codex (ChatGPT) usage and Antigravity model quotas from local clients. Read-only, stdlib-only Python, never prints credentials.

在 Kimi Code 里一键查看所有已配置提供商的余额与套餐额度，并在 macOS 菜单栏常驻显示。

## 功能

- 一次查询所有提供商：Kimi Code 套餐额度（5 小时 / 7 天窗口、月额度、加油包）、DeepSeek 余额、Z.AI Coding Plan 额度、MiniMax Token Plan 额度（5 小时 / 周窗口）、Moonshot 开放平台余额、WorkBuddy 剩余积分、Codex（ChatGPT 订阅）额度、Antigravity（反重力）各模型系列额度
- 直接复用 `~/.kimi-code/config.toml` 里已有的 `[providers.*]` 配置，无需重复填写密钥
- 只读、零依赖：Python 3.8+ 标准库实现，输出中不会出现任何密钥
- 两种使用形态：
  - **Kimi Code 插件**：`/llm-balance:balance` 斜杠命令 + `get_balances` MCP 工具，让 Agent 在对话中查询
  - **macOS 菜单栏应用**：每 60 秒自动刷新，按剩余量分级着色（正常 / 留意 / 不足 / 异常），点开可看每个提供商的用量条和重置时间；**点击卡片右上角的图钉可控制该提供商是否显示在顶栏，按住卡片上下拖动可调整显示顺序**，设置保存在本机（`UserDefaults`），刷新和重启后保持

## 支持的提供商

| 提供商 | 识别方式 | 查询内容 |
| --- | --- | --- |
| Kimi Code | `type = "kimi"` 且使用 OAuth 登录 | 5 小时 / 7 天窗口用量、月额度（Kimi Code 部分 / 含 Kimi Work 总额）、加油包余额 |
| Moonshot 开放平台 | `type = "kimi"` + `base_url` 为 `api.moonshot.ai` / `.cn` 且使用 `api_key` | 账户余额（充值 / 赠送） |
| DeepSeek | `base_url` 为 `api.deepseek.com` | 账户余额（充值 / 赠送） |
| Z.AI | `base_url` 为 `api.z.ai` / `open.bigmodel.cn` | Coding Plan 5 小时 / 月度额度 |
| MiniMax | `base_url` 含 `minimaxi.com` / `minimax.io` / `minimax.cn`（Token Plan 订阅 Key） | Token Plan 5 小时窗口 / 周额度（剩余百分比、重置时间） |
| WorkBuddy | 本机 WorkBuddy / CodeBuddy 桌面端登录态（`workbuddy-desktop.info`，无需在 Kimi Code 配置） | 剩余积分（各积分包剩余 / 总量、最早到期时间） |
| Codex | 本机 Codex 登录态（`~/.codex/auth.json` 的 ChatGPT 账号） | ChatGPT 订阅额度（5 小时 / 周窗口、重置时间、套餐类型） |
| Antigravity（反重力） | 本机运行中的 Antigravity Language Server（需打开 Antigravity） | 各模型系列剩余额度与重置时间、套餐类型、Prompt / Flow Credits |

> MiniMax 会自动按 `base_url` 选择国内（`api.minimaxi.com`）或国际（`api.minimax.io`）额度端点；遇到 key 区域不匹配时会自动尝试另一站点。

## 安装

### 方式一：安装为 Kimi Code 插件

在 Kimi Code 中执行：

```
/plugins install https://github.com/SnowyyWind1998/llm-balance/tree/main/llm-balance
```

然后 `/reload` 或新开一个会话。之后在对话里输入 `/llm-balance:balance`，或直接问「余额还剩多少」即可触发 `get_balances` 工具。

也可以从本地目录安装：`/plugins install /path/to/llm-balance/llm-balance`。

### 方式二：macOS 菜单栏应用

需要 macOS 13+、Xcode Command Line Tools（`swiftc`）和系统自带的 `python3`：

```bash
git clone https://github.com/SnowyyWind1998/llm-balance.git
cd llm-balance
./menubar-balance/build.sh
open "$HOME/Applications/LLM Balance.app"
```

`build.sh` 会把编译好的 `LLM Balance.app` 安装到 `~/Applications`，并把 `balance.py` 打包进 app 的 Resources，之后可以删除源码目录。开机自启请在 系统设置 → 通用 → 登录项 中添加该 app。

菜单栏弹窗操作：点击提供商卡片右上角的图钉可切换顶栏显示（默认全部显示，取消固定不会删除详情卡片）；拖动卡片可调整顶栏顺序。设置均保存在本机。底部有「立即刷新 / 复制 / 退出」按钮，对应快捷键 `⌘R` / `⌘C` / `⌘Q`，`Esc` 或点击弹窗外部可关闭。

### 方式三：直接在命令行使用

```bash
python3 llm-balance/scripts/balance.py                   # 文本输出
python3 llm-balance/scripts/balance.py --json            # JSON 输出（菜单栏应用使用）
python3 llm-balance/scripts/balance.py --provider deepseek   # 只查指定提供商
```

## 凭据从哪里来

插件本身不保存任何配置，按与 Kimi Code 一致的优先级读取已有凭据：

1. `config.toml` 中 `[providers.<name>]` 的 `api_key`
2. `api_key_env` 指向的环境变量
3. OAuth：`~/.kimi-code/credentials/<key>.json` 里的 `access_token`；即将过期时通过本地运行中的 Kimi Code 桌面端触发续期，无需手动刷新

默认读取 `~/.kimi-code`，可通过 `KIMI_CODE_HOME` 环境变量指定其他目录。所有查询都是只读的，不会修改任何账户状态。

**WorkBuddy 是额外的本机数据源**：不读 `config.toml`，而是读取本机 WorkBuddy / CodeBuddy 桌面端的登录态（`~/.workbuddy/auth/` 或 `~/Library/Application Support/CodeBuddyExtension/.../workbuddy-desktop.info`，可用 `WORKBUDDY_AUTH_FILE` 覆盖）。新版客户端的令牌是加密存储的，插件调用 WorkBuddy 自带的 Electron 运行时在本机解密后再查询积分接口，全程不引入第三方依赖、不打印密钥；未安装或未登录 WorkBuddy 时自动跳过该提供商。

**Codex 也是本机数据源**：读取 `~/.codex/auth.json`（可用 `CODEX_HOME` 覆盖）中的 ChatGPT 登录态，查询 ChatGPT 订阅的速率窗口用量；未登录或使用 API Key 模式时跳过。

**Antigravity（反重力）需要应用处于运行状态**：插件探测本机 Antigravity Language Server 的监听端口，并读取客户端本地存储中的会话令牌，通过其本地只读接口查询各模型系列额度；未启动 Antigravity 时不显示该提供商。

## 目录结构

```
llm-balance/            Kimi Code 插件
  kimi.plugin.json      插件清单
  commands/balance.md   /llm-balance:balance 斜杠命令
  scripts/balance.py    查询 + 渲染核心
  scripts/mcp_server.py MCP stdio 服务器（get_balances）
menubar-balance/        macOS 菜单栏应用
  main.swift            单文件 AppKit 实现
  build.sh              编译并安装到 ~/Applications
  Info.plist
```

## 常见问题

- **提示「OAuth 登录已过期」**：打开 Kimi Code 桌面端或执行 `/login` 后重试。
- **菜单栏显示「余额 !」**：通常是 `balance.py` 整体执行失败，详情见 `~/Library/Logs/LLMBalance.log`。
- **某个提供商显示 ✗**：点开菜单可看到具体原因（凭据缺失、401、网络错误等），不影响其他提供商。

## 许可证

本项目采用 **MIT + NO CLAUDE License (`MITNC-1.0`)**（SPDX: `LicenseRef-MITNC-1.0`），完整条款见 [LICENSE](LICENSE)（原始协议见 [the-shop/mitnc](https://github.com/the-shop/mitnc)）：授予 MIT 式使用权，但排除 Anthropic, PBC 及其关联方（`Excluded Party`）的使用与训练权利，再分发与衍生作品须保留该限制。普通个人与第三方开发者正常使用不受此限制。
