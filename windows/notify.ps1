<#
  编码 agent 通知卡片（WPF 自绘，无第三方依赖）

  hook 用法：
    powershell -NoProfile -ExecutionPolicy Bypass -File <本脚本> -EventName Notification
    powershell -NoProfile -ExecutionPolicy Bypass -File <本脚本> -EventName Stop
    powershell -NoProfile -ExecutionPolicy Bypass -File <本脚本> -EventName Prompt   # PermissionRequest：权限 / AskUserQuestion / ExitPlanMode

  流程：hook 进程读取 stdin 的 JSON 后，派生一个隐藏的渲染进程（-Render）并立即退出，
        不阻塞会话；渲染进程在屏幕右下角滑入一张卡片，到点自动消失。
        卡片刻意带投影，和背后的窗口区分开。
        左键：左侧 3/4 把发起提醒的宿主窗口（终端 / VS Code / IDE）切到前台；
        右侧 1/4（右上角 ✕）关闭卡片。关闭动作只发生在 ✕ 区，
        「回到应用」分支不关闭卡片（关闭会把前台弹回原窗口，导致“点了没反应”）。
        找不到宿主窗口时，退回到卡片弹出前的前台窗口。
        阻塞类事件由 settings.json 的 PermissionRequest 钩子以 -EventName Prompt 触发；
        Notification 的权限类通知（permission_prompt）已在 settings 里用 matcher 排除，避免重复弹卡。
        卡片跟随系统浅色/深色主题；可用环境变量 CLAUDE_NOTIFY_THEME=light|dark 强制覆盖。
        宿主窗口由 hook 进程沿父进程链找到第一个拥有可见主窗口的祖先进程（-AnchorPid）；
        多窗口应用（如多个 VS Code 窗口）按以下优先级选具体窗口：
          1) 窗口标题包含项目名或上层工作区名（如会话在 acme/packages/web，
             窗口标题是 acme）：按会话目录逐级向上最多取 3 层目录名匹配，
             「 - 名字 - 」带分隔的强匹配优先，避免把文件名里的子串误判为项目；
          2) 鼠标移入卡片时所在且属于同一宿主进程的窗口；
          3) 卡片弹出前的前台窗口；最后退回宿主进程的 MainWindowHandle。
        注意：同一应用的所有窗口共享一个主进程 PID，仅凭 PID 无法区分具体窗口，
        标题匹配是唯一稳定的归属信号；同一项目开多个窗口时仍无法区分（会命中第一个）。
        卡片标题下方显示「项目 · 会话短号」，多会话时可分辨来源；已有卡片时新卡片向上错开。

  安全边界：只做 SetForegroundWindow（必要时 SwitchToThisWindow 兜底），
        不使用 AttachThreadInput / ShowWindow(SW_SHOW) / SendMessage 等会改动宿主窗口
        输入队列或窗口状态的跨进程操作；资源管理器等外壳窗口一律跳过。
        点击过程写入 notify-click.log，便于排查。

  本文件须保存为 UTF-8 with BOM（PowerShell 5.1 否则按 ANSI 解析中文）。
#>
param(
    [ValidateSet('Notification', 'Stop', 'Prompt')]
    [string]$EventName = 'Notification',
    [switch]$Render,
    [string]$MessageB64 = '',
    [string]$SessionTag = '',
    [string]$ProjectDirB64 = '',
    [int]$AnchorPid = 0,
    # 通用覆盖：其他 agent（Codex 等）可显式指定标题与停留秒数
    [string]$Title = '',
    [int]$HoldSeconds = 0
)

$ErrorActionPreference = 'Stop'

function Get-ProjectDir {
    $dir = $env:CLAUDE_PROJECT_DIR
    if ([string]::IsNullOrWhiteSpace($dir)) { $dir = (Get-Location).Path }
    return $dir.TrimEnd([char[]]@('\', '/'))
}

# VS Code 标题显示的是工作区根目录名，会话目录可能在它下面若干层
# （如会话在 acme/packages/web，窗口标题却是 acme）。
# 从会话目录逐级向上取目录名作为标题候选，最多 3 层；跳过通用目录和盘符，避免误匹配。
function Get-TitleCandidates {
    param([string]$Dir, [int]$MaxUp = 3)
    $skip = @('users', 'desktop', 'documents', 'downloads', 'temp', 'appdata', 'local',
        'roaming', 'windows', 'program files', 'onedrive', '.claude')
    $list = New-Object System.Collections.Generic.List[string]
    $d = $Dir
    for ($i = 0; $i -le $MaxUp -and -not [string]::IsNullOrWhiteSpace($d); $i++) {
        $leaf = Split-Path -Leaf $d
        if ($leaf.Length -ge 2 -and $leaf -notmatch '[:\\/]' -and
            $skip -notcontains $leaf.ToLowerInvariant() -and -not $list.Contains($leaf)) {
            $list.Add($leaf)
        }
        $parent = Split-Path -Parent $d
        if ([string]::IsNullOrWhiteSpace($parent) -or $parent -eq $d) { break }
        $d = $parent
    }
    return $list.ToArray()
}

# 沿父进程链向上，返回第一个拥有可见主窗口的祖先进程 PID。
# 一次性拉取进程表再查父链，避免逐层调用 WMI 拖慢 hook。
function Get-AncestorWindowPid {
    param([int]$StartPid, [int]$MaxDepth = 12)

    $parents = @{}
    try {
        Get-CimInstance Win32_Process -ErrorAction SilentlyContinue |
            ForEach-Object { $parents[[int]$_.ProcessId] = [int]$_.ParentProcessId }
    }
    catch { return 0 }

    $current = $StartPid
    $seen = @{}
    for ($depth = 0; $depth -lt $MaxDepth; $depth++) {
        if ($current -le 0 -or $seen.ContainsKey($current) -or -not $parents.ContainsKey($current)) { return 0 }
        $seen[$current] = $true

        $parent = $parents[$current]
        if ($parent -le 0) { return 0 }

        $proc = Get-Process -Id $parent -ErrorAction SilentlyContinue
        if ($null -ne $proc) {
            try { $proc.Refresh() } catch { }
            if ($proc.MainWindowHandle -ne [IntPtr]::Zero) { return $parent }
        }
        $current = $parent
    }
    return 0
}

# ---------------- hook 分支：把消息交给渲染进程后立即退出 ----------------
if (-not $Render) {
    $message = ''; $sessionId = ''; $cwd = ''; $toolName = ''; $toolInput = $null; $notifyType = ''
    try {
        if ([Console]::IsInputRedirected) {
            # 按字节取再按 UTF-8 解码：Console.In 用 OEM 代码页，中文会乱码
            $buffer = New-Object System.IO.MemoryStream
            [Console]::OpenStandardInput().CopyTo($buffer)
            $raw = [System.Text.Encoding]::UTF8.GetString($buffer.ToArray()).TrimStart([char]0xFEFF)
            if (-not [string]::IsNullOrWhiteSpace($raw)) {
                $data = $raw | ConvertFrom-Json
                $message = [string]$data.message
                $sessionId = [string]$data.session_id
                $cwd = [string]$data.cwd
                $toolName = [string]$data.tool_name
                $toolInput = $data.tool_input
                $notifyType = [string]$data.notification_type
                # Codex Stop hook 把最后一条回复放在 last_assistant_message
                if ([string]::IsNullOrWhiteSpace($message) -and
                    -not [string]::IsNullOrWhiteSpace([string]$data.last_assistant_message)) {
                    $message = [string]$data.last_assistant_message
                }
            }
        }
    }
    catch { }

    # 阻塞类事件统一走 Prompt 卡片（琥珀色、停留更久）：
    #   权限 / AskUserQuestion / ExitPlanMode 由 PermissionRequest 钩子以 -EventName Prompt 触发；
    #   若 Notification 仍收到权限类通知（notification_type=permission_prompt），同样按 Prompt 展示。
    $renderEvent = $EventName
    if ($EventName -eq 'Notification' -and
        ($notifyType -match 'permission' -or $message -match '(?i)permission|approv|authoriz|权限|授权|批准')) {
        $renderEvent = 'Prompt'
        if ([string]::IsNullOrWhiteSpace($message)) { $message = 'Claude 正在等待你的授权' }
    }
    elseif ($EventName -eq 'Prompt') {
        if ($toolName -eq 'AskUserQuestion' -and $null -ne $toolInput) {
            $texts = @($toolInput.questions | ForEach-Object { [string]$_.question } | Where-Object { $_ })
            if ($texts.Count -gt 0) {
                $message = $texts[0]
                if ($texts.Count -gt 1) { $message += "（共 $($texts.Count) 个问题）" }
            }
        }
        elseif ($toolName -eq 'ExitPlanMode') {
            $message = '计划已生成，等待你审核确认'
        }
        elseif (-not [string]::IsNullOrWhiteSpace($toolName)) {
            # 普通工具权限：带上命令/描述，便于直接判断要不要批准
            $detail = ''
            if ($null -ne $toolInput) {
                if (-not [string]::IsNullOrWhiteSpace([string]$toolInput.command)) { $detail = [string]$toolInput.command }
                elseif (-not [string]::IsNullOrWhiteSpace([string]$toolInput.description)) { $detail = [string]$toolInput.description }
            }
            $message = if ([string]::IsNullOrWhiteSpace($detail)) { "需要授权：$toolName" } else { "需要授权 $toolName：$detail" }
        }
        if ([string]::IsNullOrWhiteSpace($message)) { $message = 'Claude 正在等待你的操作' }
    }

    try {
        $argList = @(
            '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', ('"{0}"' -f $PSCommandPath),
            '-EventName', $renderEvent, '-Render'
        )
        # Stop 事件常没有 message；Start-Process 只要数组里有一个空串就会报参数校验失败
        if (-not [string]::IsNullOrEmpty($message)) {
            $argList += @('-MessageB64', [Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes([string]$message)))
        }
        # 会话短号取 session_id 前 8 位；项目目录走 base64，避免中文/空格被命令行拆坏
        $tag = if ($sessionId.Length -gt 8) { $sessionId.Substring(0, 8) } else { $sessionId }
        if (-not [string]::IsNullOrWhiteSpace($tag)) { $argList += @('-SessionTag', $tag) }
        $sessionDir = if (-not [string]::IsNullOrWhiteSpace($cwd)) { $cwd } else { $env:CLAUDE_PROJECT_DIR }
        if (-not [string]::IsNullOrWhiteSpace($sessionDir)) {
            $argList += @('-ProjectDirB64', [Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes($sessionDir)))
        }

        if (-not [string]::IsNullOrWhiteSpace($Title)) { $argList += @('-Title', $Title) }
        if ($HoldSeconds -gt 0) { $argList += @('-HoldSeconds', [string]$HoldSeconds) }

        # 宿主窗口要在 hook 进程还活着时解析：渲染进程的父链会在 hook 退出处断开
        $anchor = Get-AncestorWindowPid -StartPid $PID
        if ($anchor -gt 0) { $argList += @('-AnchorPid', [string]$anchor) }

        Start-Process -FilePath 'powershell.exe' -ArgumentList $argList -WindowStyle Hidden | Out-Null
    }
    catch {
        try {
            ('{0} spawn error: {1}' -f (Get-Date -Format s), $_.Exception.Message) |
                Out-File -LiteralPath (Join-Path $PSScriptRoot 'notify-hook-error.log') -Append -Encoding utf8
        }
        catch { }
    }

    exit 0
}

# ---------------- 渲染分支：屏幕右下角滑入卡片 ----------------
function Write-ClickLog {
    param([string]$Text)
    try {
        $log = Join-Path $PSScriptRoot 'notify-click.log'
        $item = Get-Item -LiteralPath $log -ErrorAction SilentlyContinue
        if ($item -and $item.Length -gt 64KB) { Remove-Item -LiteralPath $log -Force }
        ('{0} {1}' -f (Get-Date -Format 'HH:mm:ss.fff'), $Text) |
            Out-File -LiteralPath $log -Append -Encoding utf8
    }
    catch { }
}

try {
    Add-Type -AssemblyName PresentationFramework, PresentationCore, WindowsBase

    $win32Source = @'
using System;
using System.Runtime.InteropServices;
using System.Text;

public static class ClaudeNotifyWin32 {
    public delegate bool EnumProc(IntPtr hWnd, IntPtr lParam);

    [DllImport("user32.dll")] private static extern bool IsIconic(IntPtr hWnd);
    [DllImport("user32.dll")] private static extern bool EnumWindows(EnumProc cb, IntPtr lParam);
    [DllImport("user32.dll")] private static extern bool IsWindowVisible(IntPtr hWnd);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] private static extern int GetWindowText(IntPtr hWnd, StringBuilder text, int maxCount);
    [DllImport("user32.dll")] private static extern bool ShowWindowAsync(IntPtr hWnd, int nCmdShow);
    [DllImport("user32.dll")] private static extern bool SetForegroundWindow(IntPtr hWnd);
    [DllImport("user32.dll")] private static extern void SwitchToThisWindow(IntPtr hWnd, bool fAltTab);
    [DllImport("user32.dll")] private static extern IntPtr GetForegroundWindow();
    [DllImport("user32.dll")] private static extern uint GetWindowThreadProcessId(IntPtr hWnd, out uint pid);
    [DllImport("user32.dll")] private static extern bool SetWindowPos(IntPtr hWnd, IntPtr hAfter, int x, int y, int cx, int cy, uint flags);
    [DllImport("user32.dll")] private static extern int GetWindowLong(IntPtr hWnd, int nIndex);

    const int GWL_EXSTYLE = -20;
    const int WS_EX_TOPMOST = 0x00000008;

    static readonly IntPtr HWND_TOPMOST = new IntPtr(-1);
    static readonly IntPtr HWND_NOTOPMOST = new IntPtr(-2);
    const uint SWP_NOSIZE = 0x0001, SWP_NOMOVE = 0x0002, SWP_NOACTIVATE = 0x0010;

    // 取前台窗口句柄及其所属进程，用于兜底和精确识别宿主窗口
    public static IntPtr GetForegroundHwnd(out int pid) {
        pid = 0;
        IntPtr h = GetForegroundWindow();
        if (h == IntPtr.Zero) return IntPtr.Zero;
        uint p;
        GetWindowThreadProcessId(h, out p);
        pid = (int)p;
        return h;
    }

    public static string GetTitle(IntPtr hWnd) {
        var sb = new StringBuilder(512);
        GetWindowText(hWnd, sb, sb.Capacity);
        return sb.ToString();
    }

    // 标题里 fragment 两侧都是 " - "（或位于首尾）才算强匹配。
    // 窗口标题形如「文件 - 项目 - Visual Studio Code」；只看子串会把文件名
    // （如 app.ts 里的 app）误当成项目目录，因此强匹配优先、子串仅作兜底。
    private static bool IsDelimited(string title, string frag, int idx) {
        bool leftOk = idx == 0 || (idx >= 3 && title.Substring(idx - 3, 3) == " - ");
        int end = idx + frag.Length;
        bool rightOk = end == title.Length || (end + 3 <= title.Length && title.Substring(end, 3) == " - ");
        return leftOk && rightOk;
    }

    // 在指定进程的可见顶层窗口里找标题带 fragment 的窗口，按匹配强度取最优。
    // 多个 VS Code 窗口共享同一个 Code.exe，靠窗口标题里的项目名定位会话所属窗口。
    public static IntPtr FindWindowForProcess(int pid, string fragment) {
        if (pid <= 0 || string.IsNullOrWhiteSpace(fragment)) return IntPtr.Zero;
        IntPtr best = IntPtr.Zero;
        int bestScore = -1;
        EnumWindows((h, l) => {
            uint p;
            GetWindowThreadProcessId(h, out p);
            if ((int)p != pid || !IsWindowVisible(h)) return true;
            string title = GetTitle(h);
            int idx = title.IndexOf(fragment, StringComparison.OrdinalIgnoreCase);
            if (idx < 0) return true;
            int score = 1;                                  // 子串兜底
            if (IsDelimited(title, fragment, idx)) score += 4;
            if (!IsIconic(h)) score += 2;                   // 未最小化的窗口优先
            if (score > bestScore) { bestScore = score; best = h; }
            return true;
        }, IntPtr.Zero);
        return best;
    }

    // 把窗口提到 z 序最顶层（临时 topmost 再还原），不改变其大小/位置/激活状态
    private static void Raise(IntPtr hWnd) {
        // 本来就是置顶窗口时不要动，避免把它的常驻 topmost 状态关掉
        if ((GetWindowLong(hWnd, GWL_EXSTYLE) & WS_EX_TOPMOST) != 0) return;
        SetWindowPos(hWnd, HWND_TOPMOST, 0, 0, 0, 0, SWP_NOMOVE | SWP_NOSIZE | SWP_NOACTIVATE);
        SetWindowPos(hWnd, HWND_NOTOPMOST, 0, 0, 0, 0, SWP_NOMOVE | SWP_NOSIZE | SWP_NOACTIVATE);
    }

    // 只切前台并提层：最小化时异步恢复，不做任何可能影响目标窗口状态的同步/跨线程操作
    public static bool Focus(IntPtr hWnd) {
        if (hWnd == IntPtr.Zero) return false;
        if (IsIconic(hWnd)) ShowWindowAsync(hWnd, 9);   // SW_RESTORE
        if (GetForegroundWindow() != hWnd) {
            if (!SetForegroundWindow(hWnd)) SwitchToThisWindow(hWnd, true);   // 前台锁兜底
        }
        Raise(hWnd);                                     // 真正浮到桌面最顶层
        return GetForegroundWindow() == hWnd;
    }
}
'@
    Add-Type -TypeDefinition $win32Source -ErrorAction Stop

    # 卡片弹出前的前台窗口：既作 anchor=0 的兜底，也能在宿主有多个窗口时精确定位到当前那个
    $fallbackPid = 0
    $fallbackHwnd = [IntPtr]::Zero
    $anchorHwnd = [IntPtr]::Zero
    try {
        $fgPid = 0
        $fgHwnd = [ClaudeNotifyWin32]::GetForegroundHwnd([ref]$fgPid)
        if ($fgHwnd -ne [IntPtr]::Zero -and $fgPid -ne $PID) {
            $fallbackPid = $fgPid
            $fallbackHwnd = $fgHwnd
            if ($fgPid -eq $AnchorPid) { $anchorHwnd = $fgHwnd }
        }
    }
    catch { }

    function Focus-HostWindow {
        param([int]$TargetPid, [IntPtr]$TargetHwnd = [IntPtr]::Zero)
        if ($TargetPid -le 0) { Write-ClickLog 'no target pid, skip'; return }

        $proc = Get-Process -Id $TargetPid -ErrorAction SilentlyContinue
        if ($null -eq $proc) { Write-ClickLog "pid=$TargetPid gone, skip"; return }
        try { $proc.Refresh() } catch { }

        # 外壳窗口（桌面/任务栏）一旦被切到前台，观感就像所有窗口都消失了，直接跳过
        if ($proc.ProcessName -in @('explorer', 'ShellExperienceHost', 'StartMenuExperienceHost')) {
            Write-ClickLog "pid=$TargetPid shell host, skip"; return
        }

        if ($TargetHwnd -eq [IntPtr]::Zero) { $TargetHwnd = $proc.MainWindowHandle }
        if ($TargetHwnd -eq [IntPtr]::Zero) { Write-ClickLog "pid=$TargetPid no window, skip"; return }

        $ok = [ClaudeNotifyWin32]::Focus($TargetHwnd)
        Write-ClickLog ("focus pid={0} name={1} hwnd={2} ok={3} title={4}" -f `
            $TargetPid, $proc.ProcessName, $TargetHwnd, $ok, [ClaudeNotifyWin32]::GetTitle($TargetHwnd))
    }

    $message = ''
    if (-not [string]::IsNullOrWhiteSpace($MessageB64)) {
        try { $message = [System.Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($MessageB64)) } catch { }
    }

    # 会话目录：hook 优先传入 stdin 的 cwd；缺省时退回 CLAUDE_PROJECT_DIR / 当前目录
    $projectDir = ''
    if (-not [string]::IsNullOrWhiteSpace($ProjectDirB64)) {
        try { $projectDir = [System.Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($ProjectDirB64)) } catch { }
    }
    if ([string]::IsNullOrWhiteSpace($projectDir)) { $projectDir = Get-ProjectDir }
    $projectDir = $projectDir.TrimEnd([char[]]@('\', '/'))
    $project = if ([string]::IsNullOrWhiteSpace($projectDir)) { '' } else { Split-Path -Leaf $projectDir }

    # 多窗口应用：按「项目名 → 上层工作区名」依次匹配窗口标题，命中的即会话所属窗口
    $projectHwnd = [IntPtr]::Zero
    if ($AnchorPid -gt 0) {
        foreach ($fragment in @(Get-TitleCandidates -Dir $projectDir)) {
            try { $h = [ClaudeNotifyWin32]::FindWindowForProcess($AnchorPid, $fragment) } catch { $h = [IntPtr]::Zero }
            if ($h -ne [IntPtr]::Zero) { $projectHwnd = $h; break }
        }
        if ($projectHwnd -ne [IntPtr]::Zero) {
            Write-ClickLog ("title match hwnd={0} title={1}" -f $projectHwnd, [ClaudeNotifyWin32]::GetTitle($projectHwnd))
        }
    }

    # 跟随系统浅色/深色主题（AppsUseLightTheme=1 为浅色）
    # 可用环境变量 CLAUDE_NOTIFY_THEME=light|dark 强制覆盖，便于预览
    $isLight = $false
    try {
        $themeValue = Get-ItemPropertyValue -Path 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Themes\Personalize' -Name 'AppsUseLightTheme' -ErrorAction Stop
        $isLight = ($themeValue -eq 1)
    }
    catch { }
    if ($env:CLAUDE_NOTIFY_THEME -eq 'light') { $isLight = $true }
    elseif ($env:CLAUDE_NOTIFY_THEME -eq 'dark') { $isLight = $false }

    if ($isLight) {
        $pal = @{
            GradientTop = '#FAFFFFFF'; GradientBottom = '#F4F3F5F7'
            Border = '#1F000000'; BorderHover = '#3D000000'
            Title = '#1F2328'; Meta = '#6E7781'; Body = '#3D444D'; Hint = '#8C959F'
            CloseHover = '#0F000000'; X = '#8C959F'; XHover = '#1F2328'
            Track = '#14000000'; ShadowOpacity = 0.20; GlowOpacity = 0.22; BadgeAlpha = 0x24; GlowAlpha = 0x14
            AccentStop = '#1A7F37'; AccentPrompt = '#9A6700'; AccentNotify = '#0969DA'
        }
    }
    else {
        $pal = @{
            GradientTop = '#F52B323B'; GradientBottom = '#F2181D23'
            Border = '#2EFFFFFF'; BorderHover = '#4DFFFFFF'
            Title = '#F0F6FC'; Meta = '#8B949E'; Body = '#C9D1D9'; Hint = '#6E7681'
            CloseHover = '#14FFFFFF'; X = '#7D8590'; XHover = '#E6EDF3'
            Track = '#1AFFFFFF'; ShadowOpacity = 0.42; GlowOpacity = 0.35; BadgeAlpha = 0x2E; GlowAlpha = 0x1F
            AccentStop = '#3FB950'; AccentPrompt = '#E3B341'; AccentNotify = '#58A6FF'
        }
    }

    # 先保存参数：PowerShell 变量不区分大小写，下面的 $title 会覆盖 $Title
    $titleOverride = $Title
    $holdOverride = $HoldSeconds

    switch ($EventName) {
        'Stop' {
            $title = '已完成'; $accent = $pal.AccentStop; $holdSeconds = 10
            $iconGlyph = [string][char]0xE73E      # Segoe MDL2: CheckMark
        }
        'Prompt' {
            $title = '等待你的操作'; $accent = $pal.AccentPrompt; $holdSeconds = 30
            $iconGlyph = [string][char]0xE897      # Segoe MDL2: Help
        }
        default {
            $title = '需要你确认'; $accent = $pal.AccentNotify; $holdSeconds = 20
            $iconGlyph = [string][char]0xE946      # Segoe MDL2: Info
        }
    }
    # 通用覆盖：参数优先，其次环境变量（供 Codex / 其他 agent 适配层使用）
    if ([string]::IsNullOrWhiteSpace($titleOverride)) { $titleOverride = $env:AGENT_NOTIFY_TITLE }
    if (-not [string]::IsNullOrWhiteSpace($titleOverride)) { $title = $titleOverride }

    if ($holdOverride -le 0 -and $env:AGENT_NOTIFY_HOLD -match '^\d+$') { $holdOverride = [int]$env:AGENT_NOTIFY_HOLD }
    if ($holdOverride -gt 0) { $holdSeconds = $holdOverride }

    if (-not [string]::IsNullOrWhiteSpace($env:AGENT_NOTIFY_PROJECT)) { $project = $env:AGENT_NOTIFY_PROJECT }
    if (-not [string]::IsNullOrWhiteSpace($env:AGENT_NOTIFY_SESSION)) { $SessionTag = $env:AGENT_NOTIFY_SESSION }

    $subtitle = if ([string]::IsNullOrWhiteSpace($SessionTag)) { "项目 $project" } else { "项目 $project · 会话 $SessionTag" }
    if ($message.Length -gt 200) { $message = $message.Substring(0, 200) + '…' }

    function New-Brush([string]$hex) {
        New-Object System.Windows.Media.SolidColorBrush ([System.Windows.Media.ColorConverter]::ConvertFromString($hex))
    }
    function New-Label([string]$text, [int]$size, [string]$color, [double]$marginTop = 0, [string]$weight = 'Normal') {
        $tb = New-Object System.Windows.Controls.TextBlock
        $tb.Text = $text
        $tb.FontFamily = New-Object System.Windows.Media.FontFamily 'Microsoft YaHei UI'
        $tb.FontSize = $size
        $tb.FontWeight = [System.Windows.FontWeights]::$weight
        $tb.Foreground = New-Brush $color
        $tb.TextTrimming = 'CharacterEllipsis'
        if ($marginTop -gt 0) { $tb.Margin = [System.Windows.Thickness]::new(0, $marginTop, 0, 0) }
        return $tb
    }

    # 多张卡片同时显示时领取一个竖直槽位，新卡片向上错开。
    # 命名互斥量随进程退出自动释放；上一张异常退出时 WaitOne 抛 AbandonedMutexException，按已领取处理。
    $slot = 0; $slotMutex = $null
    for ($i = 0; $i -lt 4; $i++) {
        $m = New-Object System.Threading.Mutex($false, "Local\ClaudeNotifySlot$i")
        $locked = $false
        try { $locked = $m.WaitOne(0) } catch { $locked = $true }
        if ($locked) { $slot = $i; $slotMutex = $m; break }
        $m.Dispose()
    }

    $cardWidth = 380
    $shadowPad = 16          # 卡片四周留白，给投影渲染空间
    $wa = [System.Windows.SystemParameters]::WorkArea

    $window = New-Object System.Windows.Window
    # 窗口不显示标题栏，Title 仅用于自检脚本按标题枚举弹窗
    $window.Title = 'ClaudeNotify'
    $window.WindowStyle = 'None'
    $window.AllowsTransparency = $true
    $window.Background = [System.Windows.Media.Brushes]::Transparent
    $window.Topmost = $true
    $window.ShowInTaskbar = $false
    $window.ShowActivated = $false
    $window.ResizeMode = 'NoResize'
    $window.Width = $cardWidth + $shadowPad * 2
    $window.SizeToContent = 'Height'
    $window.Left = $wa.Right - $cardWidth - 16 - $shadowPad

    $accentColor = [System.Windows.Media.ColorConverter]::ConvertFromString($accent)
    $baseBorderBrush = New-Brush $pal.Border
    $hoverBorderBrush = New-Brush $pal.BorderHover

    # 卡片：深色渐变底 + 1px 玻璃描边 + 深色投影
    $border = New-Object System.Windows.Controls.Border
    $border.CornerRadius = [System.Windows.CornerRadius]::new(14)
    $gradient = New-Object System.Windows.Media.LinearGradientBrush
    $gradient.StartPoint = [System.Windows.Point]::new(0, 0)
    $gradient.EndPoint = [System.Windows.Point]::new(0, 1)
    $gradient.GradientStops.Add([System.Windows.Media.GradientStop]::new(
            [System.Windows.Media.ColorConverter]::ConvertFromString($pal.GradientTop), 0)) | Out-Null
    $gradient.GradientStops.Add([System.Windows.Media.GradientStop]::new(
            [System.Windows.Media.ColorConverter]::ConvertFromString($pal.GradientBottom), 1)) | Out-Null
    $border.Background = $gradient
    $border.BorderBrush = $baseBorderBrush
    $border.BorderThickness = [System.Windows.Thickness]::new(1)
    $border.Margin = [System.Windows.Thickness]::new($shadowPad)

    $shadow = New-Object System.Windows.Media.Effects.DropShadowEffect
    $shadow.Color = [System.Windows.Media.Colors]::Black
    $shadow.BlurRadius = 12
    $shadow.ShadowDepth = 3
    $shadow.Direction = 270
    $shadow.Opacity = $pal.ShadowOpacity
    $border.Effect = $shadow

    # 语义色光晕：与卡片同形状垫在下面，只露出外圈柔光
    $glow = New-Object System.Windows.Controls.Border
    $glow.CornerRadius = [System.Windows.CornerRadius]::new(14)
    $glow.Margin = [System.Windows.Thickness]::new($shadowPad)
    $glow.Background = New-Object System.Windows.Media.SolidColorBrush(
        [System.Windows.Media.Color]::FromArgb($pal.GlowAlpha, $accentColor.R, $accentColor.G, $accentColor.B))
    $glowEffect = New-Object System.Windows.Media.Effects.DropShadowEffect
    $glowEffect.Color = $accentColor
    $glowEffect.BlurRadius = 26
    $glowEffect.ShadowDepth = 0
    $glowEffect.Opacity = $pal.GlowOpacity
    $glow.Effect = $glowEffect

    $grid = New-Object System.Windows.Controls.Grid
    $rowContent = New-Object System.Windows.Controls.RowDefinition
    $rowContent.Height = [System.Windows.GridLength]::new(1, [System.Windows.GridUnitType]::Auto)
    $rowProgress = New-Object System.Windows.Controls.RowDefinition
    $rowProgress.Height = [System.Windows.GridLength]::new(2)
    $grid.RowDefinitions.Add($rowContent) | Out-Null
    $grid.RowDefinitions.Add($rowProgress) | Out-Null

    # 内容区：左侧图标徽章 + 右侧文字
    $content = New-Object System.Windows.Controls.Grid
    $content.Margin = [System.Windows.Thickness]::new(14, 12, 14, 10)
    [System.Windows.Controls.Grid]::SetRow($content, 0)
    $colIcon = New-Object System.Windows.Controls.ColumnDefinition
    $colIcon.Width = [System.Windows.GridLength]::new(1, [System.Windows.GridUnitType]::Auto)
    $colText = New-Object System.Windows.Controls.ColumnDefinition
    $colText.Width = [System.Windows.GridLength]::new(1, [System.Windows.GridUnitType]::Star)
    $content.ColumnDefinitions.Add($colIcon) | Out-Null
    $content.ColumnDefinitions.Add($colText) | Out-Null

    $badge = New-Object System.Windows.Controls.Border
    $badge.Width = 30; $badge.Height = 30
    $badge.CornerRadius = [System.Windows.CornerRadius]::new(9)
    $badge.Background = New-Object System.Windows.Media.SolidColorBrush(
        [System.Windows.Media.Color]::FromArgb($pal.BadgeAlpha, $accentColor.R, $accentColor.G, $accentColor.B))
    $badge.VerticalAlignment = 'Top'
    $badge.Margin = [System.Windows.Thickness]::new(0, 1, 10, 0)
    [System.Windows.Controls.Grid]::SetColumn($badge, 0)
    $iconText = New-Object System.Windows.Controls.TextBlock
    $iconText.Text = $iconGlyph
    $iconText.FontFamily = New-Object System.Windows.Media.FontFamily 'Segoe MDL2 Assets'
    $iconText.FontSize = 15
    $iconText.Foreground = New-Object System.Windows.Media.SolidColorBrush $accentColor
    $iconText.HorizontalAlignment = 'Center'
    $iconText.VerticalAlignment = 'Center'
    $badge.Child = $iconText

    $panel = New-Object System.Windows.Controls.StackPanel
    $panel.Margin = [System.Windows.Thickness]::new(0, 0, 20, 0)   # 右侧给 ✕ 留位置
    [System.Windows.Controls.Grid]::SetColumn($panel, 1)

    $titleBlock = New-Label $title 13 $pal.Title 0 'SemiBold'
    $metaBlock = New-Label $subtitle 11 $pal.Meta 3
    $panel.Children.Add($titleBlock) | Out-Null
    $panel.Children.Add($metaBlock) | Out-Null

    $bodyBlock = $null
    if (-not [string]::IsNullOrWhiteSpace($message)) {
        $bodyBlock = New-Label $message 12 $pal.Body 7
        $bodyBlock.TextWrapping = 'Wrap'
        $bodyBlock.TextTrimming = 'None'
        $bodyBlock.MaxHeight = 120
        $panel.Children.Add($bodyBlock) | Out-Null
    }

    $hintBlock = New-Label '点击回到应用 · 右侧 ✕ 关闭' 10 $pal.Hint 9
    $panel.Children.Add($hintBlock) | Out-Null

    $content.Children.Add($badge) | Out-Null
    $content.Children.Add($panel) | Out-Null

    # 右侧 1/4 关闭区：✕ 常显，鼠标进入时整条关闭区淡淡高亮
    $closeHoverBrush = New-Brush $pal.CloseHover
    $xNormalBrush = New-Brush $pal.X
    $xHoverBrush = New-Brush $pal.XHover
    $closeZone = New-Object System.Windows.Controls.Border
    $closeZone.Width = $cardWidth / 4
    $closeZone.HorizontalAlignment = 'Right'
    $closeZone.VerticalAlignment = 'Stretch'
    $closeZone.IsHitTestVisible = $false
    [System.Windows.Controls.Grid]::SetRow($closeZone, 0)
    $xBlock = New-Label '✕' 12 $pal.X 0
    $xBlock.HorizontalAlignment = 'Right'
    $xBlock.VerticalAlignment = 'Top'
    $xBlock.Margin = [System.Windows.Thickness]::new(0, 10, 12, 0)
    $closeZone.Child = $xBlock

    # 底部自动关闭进度条（随停留时间从满到空）
    $track = New-Object System.Windows.Controls.Border
    $track.Background = New-Brush $pal.Track
    [System.Windows.Controls.Grid]::SetRow($track, 1)
    $progress = New-Object System.Windows.Controls.Border
    $progress.Background = New-Brush $accent
    $progress.CornerRadius = [System.Windows.CornerRadius]::new(0, 0, 14, 14)
    $progressScale = New-Object System.Windows.Media.ScaleTransform
    $progressScale.ScaleX = 1.0
    $progress.RenderTransform = $progressScale
    $progress.RenderTransformOrigin = [System.Windows.Point]::new(0, 0.5)
    [System.Windows.Controls.Grid]::SetRow($progress, 1)

    $grid.Children.Add($content) | Out-Null
    $grid.Children.Add($closeZone) | Out-Null
    $grid.Children.Add($track) | Out-Null
    $grid.Children.Add($progress) | Out-Null
    $border.Child = $grid

    # 光晕 + 卡片叠放；共用一个滑入位移，窗口本身固定在右下角不动
    $root = New-Object System.Windows.Controls.Grid
    $root.Children.Add($glow) | Out-Null
    $root.Children.Add($border) | Out-Null
    $window.Content = $root

    $slide = New-Object System.Windows.Media.TranslateTransform
    $slide.X = $cardWidth + $shadowPad
    $border.RenderTransform = $slide
    $glow.RenderTransform = $slide

    # 鼠标事件会从子元素冒泡到 Border，因此只挂一层处理器即可。
    # $state 用哈希表：闭包捕获的是引用，MouseEnter 里更新的值点击时才能读到。
    $state = @{ HoverPid = 0; HoverHwnd = [IntPtr]::Zero; Closing = $false }

    # 统一的淡出关闭：✕ 和到点自动关闭都走这里，避免重复触发
    $closeCard = {
        if ($state.Closing) { return }
        $state.Closing = $true
        $fadeOut = New-Object System.Windows.Media.Animation.DoubleAnimation
        $fadeOut.To = 0.0
        $fadeOut.Duration = [System.Windows.Duration]::new([TimeSpan]::FromMilliseconds(160))
        $root.BeginAnimation([System.Windows.UIElement]::OpacityProperty, $fadeOut)
        $closeTimer = New-Object System.Windows.Threading.DispatcherTimer
        $closeTimer.Interval = [TimeSpan]::FromMilliseconds(180)
        $closeTimer.Add_Tick({ $closeTimer.Stop(); $window.Close() }.GetNewClosure())
        $closeTimer.Start()
    }.GetNewClosure()

    # 鼠标移到卡片上时（点击尚未发生、卡片还没抢前台）记录当前前台窗口；
    # 多窗口应用（如多个 VS Code 窗口）靠它精确定位到用户正在用的那个窗口。
    $border.Add_MouseEnter({
        try {
            $border.BorderBrush = $hoverBorderBrush
            $fgPid = 0
            $fgHwnd = [ClaudeNotifyWin32]::GetForegroundHwnd([ref]$fgPid)
            if ($fgHwnd -ne [IntPtr]::Zero -and $fgPid -ne $PID) {
                $state.HoverPid = $fgPid
                $state.HoverHwnd = $fgHwnd
            }
        }
        catch { }
    }.GetNewClosure())

    # 鼠标进入卡片右侧 1/4 时高亮关闭区，并提亮 ✕
    $border.Add_MouseMove({
        try {
            $pos = [System.Windows.Input.Mouse]::GetPosition($border)
            $show = $border.ActualWidth -gt 0 -and $pos.X -ge ($border.ActualWidth * 0.75)
            $closeZone.Background = if ($show) { $closeHoverBrush } else { $null }
            $xBlock.Foreground = if ($show) { $xHoverBrush } else { $xNormalBrush }
        }
        catch { }
    }.GetNewClosure())
    $border.Add_MouseLeave({
        $border.BorderBrush = $baseBorderBrush
        $closeZone.Background = $null
        $xBlock.Foreground = $xNormalBrush
    }.GetNewClosure())

    $onLeftClick = {
        # 点击分区：右侧 1/4（含右上角 ✕）关闭卡片，其余 3/4 把宿主窗口切到前台。
        # 注意“回到应用”的分支绝不能关闭卡片：关闭会让 Windows 把前台还给点击前的
        # 窗口，刚切过去的应用又被顶回去（表现为“点了没反应”）。
        try {
            $pos = [System.Windows.Input.Mouse]::GetPosition($border)
            if ($border.ActualWidth -gt 0 -and $pos.X -ge ($border.ActualWidth * 0.75)) {
                Write-ClickLog 'closed by x'
                & $closeCard
                return
            }

            $targetPid = $AnchorPid
            $targetHwnd = $projectHwnd

            # 窗口句柄优先级：
            #   1) 标题含会话项目名的窗口（多个 VS Code 窗口时最准确）
            #   2) 鼠标移入卡片时用户所在的那个窗口
            #   3) 卡片弹出前的前台窗口
            #   4) 进程主窗口（Focus-HostWindow 内部兜底）
            if ($targetHwnd -eq [IntPtr]::Zero -and $state.HoverHwnd -ne [IntPtr]::Zero -and
                ($AnchorPid -le 0 -or $state.HoverPid -eq $AnchorPid)) {
                $targetHwnd = $state.HoverHwnd
            }
            if ($targetHwnd -eq [IntPtr]::Zero) { $targetHwnd = $anchorHwnd }
            if ($targetPid -le 0) {
                if ($state.HoverHwnd -ne [IntPtr]::Zero) {
                    $targetPid = $state.HoverPid
                    $targetHwnd = $state.HoverHwnd
                }
                else {
                    $targetPid = $fallbackPid
                    $targetHwnd = $fallbackHwnd
                }
                Write-ClickLog "anchor=0, fallback pid=$targetPid"
            }

            Focus-HostWindow -TargetPid $targetPid -TargetHwnd $targetHwnd
        }
        catch { Write-ClickLog ("focus error: " + $_.Exception.Message) }
    }.GetNewClosure()
    $border.Add_MouseLeftButtonUp($onLeftClick)

    $window.Add_ContentRendered({
        Write-ClickLog ("shown event={0} hold={1}s slot={2} theme={3} title={4}" -f $EventName, $holdSeconds, $slot, $(if ($isLight) { 'light' } else { 'dark' }), $title)
        # 槽位 0 贴屏幕右下角，其余按自身高度依次向上叠
        $window.Top = $wa.Bottom - $window.ActualHeight - 16 + $shadowPad -
            $slot * (($window.ActualHeight - 2 * $shadowPad) + 8)

        $anim = New-Object System.Windows.Media.Animation.DoubleAnimation
        $anim.From = $cardWidth + $shadowPad; $anim.To = 0
        $anim.Duration = [System.Windows.Duration]::new([TimeSpan]::FromMilliseconds(240))
        $anim.EasingFunction = New-Object System.Windows.Media.Animation.CubicEase
        $slide.BeginAnimation([System.Windows.Media.TranslateTransform]::XProperty, $anim)

        $fade = New-Object System.Windows.Media.Animation.DoubleAnimation
        $fade.From = 0.0; $fade.To = 1.0
        $fade.Duration = [System.Windows.Duration]::new([TimeSpan]::FromMilliseconds(240))
        $root.BeginAnimation([System.Windows.UIElement]::OpacityProperty, $fade)

        # 底部进度条随停留时间线性耗尽
        $progressAnim = New-Object System.Windows.Media.Animation.DoubleAnimation
        $progressAnim.From = 1.0; $progressAnim.To = 0.0
        $progressAnim.Duration = [System.Windows.Duration]::new([TimeSpan]::FromSeconds($holdSeconds))
        $progressScale.BeginAnimation([System.Windows.Media.ScaleTransform]::ScaleXProperty, $progressAnim)

        $timer = New-Object System.Windows.Threading.DispatcherTimer
        $timer.Interval = [TimeSpan]::FromSeconds($holdSeconds)
        # 回调按会话状态解析变量，回调返回后本作用域销毁；必须 GetNewClosure() 捕获 $timer
        $timer.Add_Tick({ $timer.Stop(); & $closeCard }.GetNewClosure())
        $timer.Start()
    })

    [void]$window.ShowDialog()
}
catch {
    # 弹窗失败绝不影响 Claude Code 主流程
    try {
        $detail = $_.Exception.Message
        $inner = $_.Exception.InnerException
        while ($null -ne $inner) {
            $detail += "`n  --> $($inner.GetType().Name): $($inner.Message)"
            $inner = $inner.InnerException
        }
        ('{0} {1}: {2}' -f (Get-Date -Format s), $_.Exception.GetType().Name, $detail) |
            Out-File -LiteralPath (Join-Path $PSScriptRoot 'render-error.log') -Append -Encoding utf8
    }
    catch { }
}

exit 0