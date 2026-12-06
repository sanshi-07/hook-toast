# hook-toast

给编码 agent 的 hook 加一张**可点击的桌面通知卡片**：任务完成、等待授权、需要你选择时，屏幕右下角滑出一张卡片。点一下就能回到对应的终端 / VS Code / IDE 窗口。

A clickable desktop notification card for coding agent hooks — Claude Code, Codex, or any command. Windows (WPF) + macOS (AppKit), no third-party runtime dependencies.

<p align="center">
  <img src="docs/demo-dark.png" alt="深色主题">
</p>

<p align="center">
  <img src="docs/demo-light.png" alt="浅色主题">
</p>

## 1. 它做什么

- **不漏掉阻塞事件**：权限确认、`AskUserQuestion`、`ExitPlanMode` 都会弹卡，不会让你干等到切回窗口才发现。
- **点击回到宿主窗口**：左侧 3/4 把发起提醒的窗口切到前台；右侧 1/4 或右上角 ✕ 关闭。进度条走完自动消失。
- **多窗口也能找对**：多个 VS Code 窗口时，按项目名 / 上层工作区名匹配具体窗口。
- **跟随系统主题**：亮色 / 暗色自动切换，也可用 `AGENT_NOTIFY_THEME=light|dark` 强制。
- **不阻塞会话**：hook 读完 stdin 就退出，卡片由后台进程渲染。
- **本地运行**：不发网络请求，无遥测。

| 事件 | 触发点 | 卡片 |
|---|---|---|
| `Stop` | 回合 / 会话结束 | 绿色 ✓，默认停留 10s |
| `Prompt` | 权限请求、选择框、计划审核 | 黄色 ?，默认停留 30s |
| `Notification` | 其他通知 | 蓝色 i，默认停留 20s |

支持 **Claude Code**（`settings.json` hooks）和 **Codex**（`~/.codex/hooks.json`，`Stop` / `PermissionRequest`），也可以用 `hook-toast notify` 从任意脚本调用。

## 2. 安装

要求：Node.js 18+。Windows 自带 PowerShell 5.1；macOS 建议装 Xcode Command Line Tools（`xcode-select --install`），没有也能回退到系统通知。

### Claude Code

```bash
npx hook-toast install --settings ~/.claude/settings.json
```

它会做三件事：

1. 把渲染脚本复制到 `~/.claude/hooks/`；
2. 把 `Notification` / `Stop` / `PermissionRequest` 三条 hook 合并进 `settings.json`；
3. 修改前自动备份原文件（`settings.json.bak-<时间戳>`），重复执行不会重复添加。

装完**重启 Claude Code**，或打开一次 `/hooks` 让配置重新加载。

### Codex

```bash
npx hook-toast install --target codex
```

脚本装到 `~/.codex/hooks/`，hook 合并进 `~/.codex/hooks.json`。Codex 首次加载时可能需要在 `/hooks` 里确认信任。

### 手动安装 / 离线使用

克隆仓库后，用本地 CLI 安装（把 `<repo>` 换成实际路径）：

```bash
node <repo>/bin/hook-toast.js install --settings ~/.claude/settings.json
```

只想看需要合并的 JSON（脚本仍会复制到 hooks 目录，但不会改 `settings.json`）：

```bash
node <repo>/bin/hook-toast.js install
```

也可以直接抄 [examples/](examples/) 里的配置。

### 先验证一下

```bash
npx hook-toast notify --title "构建完成" --message "耗时 42 秒" --event Stop
```

没有弹卡时，手动跑一次 hook 命令并把 JSON 喂给它：

```bash
echo '{"message":"test"}' | powershell -NoProfile -ExecutionPolicy Bypass -File "$HOME/.claude/hooks/notify.ps1" -EventName Stop
```

（macOS 把 PowerShell 那半段换成 `node "$HOME/.claude/hooks/notify-mac.js" Stop`。）

## 3. 实现方式

整条链路只有三层，没有常驻服务：

```
hook 命令
  └─ 读 stdin JSON → 归一化事件/标题/正文（Node）
       └─ 脱离父进程启动渲染器 → 立即退出（不阻塞 agent）
            └─ 原生卡片：Windows PowerShell + WPF / macOS Swift + AppKit
```

- **归一化**：`Stop` 取 `last_assistant_message`；`PermissionRequest` 根据 `tool_name` / `tool_input` 生成「需要授权 Bash：…」「计划已生成…」等文案。
- **为什么用原生代码画卡**：无边框、透明、置顶、点击分区、倒计时这些能力，纯 Node 需要 Electron（约 100MB）；Windows 用 WPF、macOS 用 AppKit 零依赖就能做到。
- **点击聚焦**：Windows 沿父进程链找宿主 PID，再用窗口标题匹配项目名选中具体窗口；macOS 通过 `NSRunningApplication` 激活对应 `.app`。
- **macOS 首次运行**：`notify-mac.js` 用 `swiftc` 把 `notify-mac.swift` 编译到 `.cache/`；编译失败时回退到 `terminal-notifier` 或 `osascript`，不会静默失败。

```
hook-toast/
├── bin/hook-toast.js     # CLI：install / notify / hook 分发
├── windows/notify.ps1     # Windows：hook 入口 + WPF 卡片
├── macos/notify-mac.js    # macOS：hook 入口（Node）
├── macos/notify-mac.swift # macOS：AppKit 卡片
└── examples/              # Claude / Codex 配置示例
```

运行测试：

```bash
npm test
```

## License

[MIT](LICENSE)