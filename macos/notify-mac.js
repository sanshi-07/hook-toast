#!/usr/bin/env node
'use strict';

/**
 * 编码 agent 通知（macOS）
 *
 * 读取 hook stdin JSON，派生后台 Swift 浮层进程后立即退出。
 * 首次运行用 swiftc 编译 notify-mac.swift；编译不可用时回退到
 * terminal-notifier / osascript。
 */

const fs = require('fs');
const path = require('path');
const { spawn, spawnSync } = require('child_process');

const HOOKS_DIR = __dirname;
const SRC = path.join(HOOKS_DIR, 'notify-mac.swift');
const CACHE_DIR = path.join(HOOKS_DIR, '.cache');
const BIN = path.join(CACHE_DIR, 'notify-mac');
const LOG = path.join(HOOKS_DIR, 'notify-click.log');

const TITLES = {
  Stop: '已完成',
  Prompt: '等待你的操作',
  Notification: '需要你确认',
};
const HOLDS = { Stop: 10, Prompt: 30, Notification: 20 };

const TERM_BUNDLES = {
  vscode: 'com.microsoft.VSCode',
  'iTerm.app': 'com.googlecode.iterm2',
  Apple_Terminal: 'com.apple.Terminal',
  WezTerm: 'com.github.wez.wezterm',
  Hyper: 'co.zeit.hyper',
  WarpTerminal: 'dev.warp.Warp-Stable',
  ghostty: 'com.mitchellh.ghostty',
};

function readPayload() {
  try {
    if (process.stdin.isTTY) return {};
    const raw = fs.readFileSync(0, 'utf8').replace(/^﻿/, '');
    return raw.trim() ? JSON.parse(raw) : {};
  } catch (err) {
    return {};
  }
}

function composeEvent(event, data) {
  let message = String(data.message || '');
  if (event === 'Stop' && !message && data.last_assistant_message) {
    message = String(data.last_assistant_message);
  }

  const notifyType = String(data.notification_type || '');
  const tool = String(data.tool_name || '');
  const input = data.tool_input || {};

  if (event === 'Notification' &&
      (/permission/.test(notifyType) ||
       /permission|approv|authoriz|权限|授权|批准/i.test(message))) {
    event = 'Prompt';
    if (!message) message = '正在等待你的授权';
  } else if (event === 'Prompt') {
    if (tool === 'AskUserQuestion') {
      const questions = (Array.isArray(input.questions) ? input.questions : [])
        .map((q) => String((q && q.question) || ''))
        .filter(Boolean);
      if (questions.length) {
        message = questions[0];
        if (questions.length > 1) message += '（共 ' + questions.length + ' 个问题）';
      }
    } else if (tool === 'ExitPlanMode') {
      message = '计划已生成，等待你审核确认';
    } else if (tool) {
      const detail = String(input.command || input.description || '');
      message = detail ? '需要授权 ' + tool + '：' + detail : '需要授权：' + tool;
    }
    if (!message) message = '正在等待你的操作';
  }

  return { event, message };
}

function projectOf(data) {
  const cwd = String(data.cwd || process.env.CLAUDE_PROJECT_DIR || process.cwd())
    .replace(/\/+$/, '');
  return cwd ? path.basename(cwd) : '';
}

function hostBundleAndPid() {
  let bundle = process.env.__CFBundleIdentifier || '';
  if (!bundle) {
    bundle = TERM_BUNDLES[process.env.TERM_PROGRAM || ''] || '';
  }

  let pid = process.ppid;
  const seen = new Set();
  for (let depth = 0; depth < 12; depth += 1) {
    if (!pid || pid <= 1 || seen.has(pid)) break;
    seen.add(pid);

    let output = '';
    try {
      output = spawnSync('ps', ['-o', 'ppid=,comm=', '-p', String(pid)],
        { encoding: 'utf8', timeout: 2000 }).stdout || '';
    } catch (err) {
      break;
    }
    const match = /^(\d+)\s+(.+)$/m.exec(output.trim());
    if (!match) break;

    const parent = parseInt(match[1], 10);
    const comm = match[2];
    const app = /^(.*?\.app)\/Contents\/MacOS\//.exec(comm);
    if (app) {
      if (!bundle) {
        try {
          const info = spawnSync(
            'defaults', ['read', app[1] + '/Contents/Info', 'CFBundleIdentifier'],
            { encoding: 'utf8', timeout: 2000 }).stdout || '';
          bundle = info.trim();
        } catch (err) {
          // 拿不到 bundle 时仍可按 pid 尝试激活
        }
      }
      return { bundle, pid };
    }
    pid = parent;
  }
  return { bundle, pid: 0 };
}

function ensureBinary() {
  if (!fs.existsSync(SRC)) return null;
  try {
    fs.mkdirSync(CACHE_DIR, { recursive: true });
    if (fs.existsSync(BIN) && fs.statSync(BIN).mtimeMs >= fs.statSync(SRC).mtimeMs) {
      return BIN;
    }
    const swiftc = fs.existsSync('/usr/bin/swiftc') ? '/usr/bin/swiftc' : 'swiftc';
    const tmp = BIN + '.tmp';
    const result = spawnSync(swiftc,
      ['-O', '-parse-as-library', '-framework', 'Cocoa', '-o', tmp, SRC],
      { encoding: 'utf8', timeout: 60000 });
    if (result.error || result.status !== 0) {
      try {
        fs.appendFileSync(path.join(HOOKS_DIR, 'render-error.log'),
          'swiftc failed:\n' + (result.stderr || String(result.error || '')) + '\n');
      } catch (err) {
        // 忽略日志失败
      }
      return null;
    }
    fs.renameSync(tmp, BIN);
    return BIN;
  } catch (err) {
    return null;
  }
}

function findTerminalNotifier() {
  const candidates = [
    'terminal-notifier',
    '/opt/homebrew/bin/terminal-notifier',
    '/usr/local/bin/terminal-notifier',
  ];
  for (const candidate of candidates) {
    if (candidate.includes('/')) {
      if (fs.existsSync(candidate)) return candidate;
    } else {
      const found = spawnSync('which', [candidate], { encoding: 'utf8' });
      if (!found.error && found.status === 0 && found.stdout.trim()) {
        return found.stdout.trim();
      }
    }
  }
  return null;
}

function spawnDetached(cmd, args) {
  const child = spawn(cmd, args, { detached: true, stdio: 'ignore' });
  child.unref();
}

function appleQuote(text) {
  return '"' + String(text)
    .replace(/\\/g, '\\\\')
    .replace(/"/g, '\\"')
    .replace(/[\r\n]+/g, ' ') + '"';
}

function fallback(title, subtitle, message, bundle) {
  const notifier = findTerminalNotifier();
  if (notifier) {
    const args = ['-title', title, '-subtitle', subtitle, '-message', message,
      '-group', 'hook-toast'];
    if (bundle) args.push('-activate', bundle);
    try {
      spawnDetached(notifier, args);
      return;
    } catch (err) {
      // 继续尝试 osascript
    }
  }

  const script = 'display notification ' + appleQuote(message) +
    ' with title ' + appleQuote(title) + ' subtitle ' + appleQuote(subtitle);
  try {
    spawnDetached('/usr/bin/osascript', ['-e', script]);
  } catch (err) {
    // 没有可用的通知通道时静默退出
  }
}

function main() {
  const eventArg = process.argv[2] || 'Notification';
  const data = readPayload();
  const composed = composeEvent(eventArg, data);
  const event = TITLES[composed.event] ? composed.event : 'Notification';
  const message = composed.message;

  const title = process.env.AGENT_NOTIFY_TITLE || TITLES[event];
  const project = process.env.AGENT_NOTIFY_PROJECT || projectOf(data);
  const session = (process.env.AGENT_NOTIFY_SESSION ||
    String(data.session_id || '')).slice(0, 8);
  const appName = process.env.AGENT_NOTIFY_APP || 'Agent';

  let subtitle = project ? '项目 ' + project : appName;
  if (session) subtitle += ' · 会话 ' + session;

  const host = hostBundleAndPid();

  let hold = HOLDS[event];
  const holdOverride = process.env.AGENT_NOTIFY_HOLD || '';
  if (/^\d+$/.test(holdOverride)) hold = Math.max(1, parseInt(holdOverride, 10));

  let theme = (process.env.AGENT_NOTIFY_THEME ||
    process.env.CLAUDE_NOTIFY_THEME || '').toLowerCase();
  if (theme !== 'light' && theme !== 'dark') theme = 'auto';

  const binary = ensureBinary();
  if (binary) {
    const args = [
      '--title', title, '--subtitle', subtitle, '--message', message,
      '--event', event, '--project', project, '--bundle', host.bundle,
      '--hostpid', String(host.pid), '--seconds', String(hold),
      '--theme', theme, '--log', LOG,
    ];
    try {
      spawnDetached(binary, args);
      return;
    } catch (err) {
      // 编译产物无法执行时走回退
    }
  }

  fallback(title, subtitle, message, host.bundle);
}

if (require.main === module) {
  main();
}

module.exports = { composeEvent, projectOf, TERM_BUNDLES };