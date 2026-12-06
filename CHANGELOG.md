# Changelog

## 0.1.0 - 2026-12-07

首个公开版本。

### 新增

- **工具无关**：Claude Code hooks、Codex hooks、任意命令共用同一套渲染器
- **Node CLI**（`hook-toast`）：hook 分发、安装、Claude / Codex 配置合并
- Windows：PowerShell 5.1 + WPF 自绘通知卡片（圆角、渐变、投影、进度条）
- macOS：Node hook 入口 + Swift / AppKit 原生浮层，首次运行自动编译
- 事件：`Stop` / `PermissionRequest` / 普通 `Notification`，权限类通知自动归并
- 点击左侧 3/4 聚焦宿主窗口，右侧 1/4 或 ✕ 关闭
- 多窗口按项目名 / 上层工作区名匹配
- 亮暗主题自适应，支持 `AGENT_NOTIFY_THEME=light|dark`
- macOS 回退链：Swift 浮层 → terminal-notifier → osascript
- `install` 自动备份配置文件，支持重复执行
- GitHub Actions：Node 测试、PowerShell 语法检查、Swift 编译检查