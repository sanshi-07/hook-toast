#!/usr/bin/env node
'use strict';

/**
 * hook-toast
 *
 * 把不同编码 agent 的 hook 事件归一化后交给原生渲染器：
 *   - Claude Code hooks（settings.json）
 *   - Codex hooks（~/.codex/hooks.json 或 config.toml 内联）
 *   - 任意命令：hook-toast notify --title ... --message ...
 *
 * 命令：
 *   hook-toast <Notification|Stop|Prompt>      hook 模式，stdin 传 JSON
 *   hook-toast notify --title ... --message ...
 *   hook-toast install --target claude|codex
 */

const fs = require('fs');
const os = require('os');
const path = require('path');
const { spawnSync } = require('child_process');

const ROOT = path.resolve(__dirname, '..');
const DEFAULT_HOOKS = path.join(os.homedir(), '.claude', 'hooks');
const DEFAULT_CODEX_HOOKS_DIR = path.join(os.homedir(), '.codex', 'hooks');
const DEFAULT_CODEX_HOOKS = path.join(os.homedir(), '.codex', 'hooks.json');
const EVENTS = ['Notification', 'Stop', 'Prompt'];

function expandHome(value) {
  if (!value) return value;
  return value.replace(/^~(?=$|\/|\\)/, os.homedir());
}

function powershellPath() {
  if (process.env.SystemRoot) {
    const candidate = path.join(
      process.env.SystemRoot, 'System32', 'WindowsPowerShell', 'v1.0', 'powershell.exe');
    if (fs.existsSync(candidate)) return candidate;
  }
  return 'powershell';
}

function readStdin() {
  try {
    if (process.stdin.isTTY) return '';
    return fs.readFileSync(0, 'utf8').replace(/^﻿/, '');
  } catch (err) {
    return '';
  }
}

function rendererCommand(hooksDir) {
  if (process.platform === 'win32') {
    const installed = path.join(hooksDir, 'notify.ps1');
    const script = fs.existsSync(installed)
      ? installed
      : path.join(ROOT, 'windows', 'notify.ps1');
    return {
      cmd: powershellPath(),
      baseArgs: ['-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', script],
      marker: 'notify.ps1',
    };
  }
  if (process.platform === 'darwin') {
    const installed = path.join(hooksDir, 'notify-mac.js');
    const script = fs.existsSync(installed)
      ? installed
      : path.join(ROOT, 'macos', 'notify-mac.js');
    return { cmd: process.execPath, baseArgs: [script], marker: 'notify-mac.js' };
  }
  return null;
}

/**
 * 调用原生 hook 入口。payload 可以是对象或原始 JSON 字符串。
 * hook 入口会再派生后台渲染进程，所以这里同步等待它是安全的。
 */
function runRenderer(hooksDir, event, payload, env) {
  const renderer = rendererCommand(hooksDir);
  if (!renderer) {
    console.error('Unsupported platform: ' + process.platform);
    return false;
  }
  const args = renderer.baseArgs.concat(
    process.platform === 'win32' ? ['-EventName', event] : [event]);
  const input = typeof payload === 'string' ? payload : JSON.stringify(payload || {});
  const result = spawnSync(renderer.cmd, args, {
    input,
    env: Object.assign({}, process.env, env || {}),
    windowsHide: true,
    timeout: 15000,
    encoding: 'utf8',
  });
  if (result.error) {
    console.error('renderer error: ' + result.error.message);
    return false;
  }
  return true;
}

function notifyCommand(options) {
  const env = {};
  if (options.title) env.AGENT_NOTIFY_TITLE = options.title;
  if (options.hold) env.AGENT_NOTIFY_HOLD = String(options.hold);
  if (options.theme) env.AGENT_NOTIFY_THEME = options.theme;
  if (options.project) env.AGENT_NOTIFY_PROJECT = options.project;
  if (options.session) env.AGENT_NOTIFY_SESSION = options.session;

  const event = EVENTS.includes(options.event) ? options.event : 'Notification';
  return runRenderer(options.hooksDir, event, {
    message: options.message || '',
    cwd: options.project || process.cwd(),
    session_id: options.session || '',
  }, env);
}

function hookCommand(event, options) {
  const input = readStdin();
  return runRenderer(options.hooksDir, event, input.trim() ? input : '{}', {});
}

function copyFile(src, dst) {
  fs.mkdirSync(path.dirname(dst), { recursive: true });
  fs.copyFileSync(src, dst);
}

function installAssets(hooksDir, platform) {
  fs.mkdirSync(hooksDir, { recursive: true });
  const copied = [];

  if (platform === 'win32') {
    const dst = path.join(hooksDir, 'notify.ps1');
    copyFile(path.join(ROOT, 'windows', 'notify.ps1'), dst);
    copied.push(dst);
    return copied;
  }

  if (platform === 'darwin') {
    for (const pair of [
      ['macos/notify-mac.js', 'notify-mac.js'],
      ['macos/notify-mac.swift', 'notify-mac.swift'],
    ]) {
      const dst = path.join(hooksDir, pair[1]);
      copyFile(path.join(ROOT, pair[0]), dst);
      copied.push(dst);
    }
    fs.chmodSync(path.join(hooksDir, 'notify-mac.js'), 0o755);
    return copied;
  }

  throw new Error('Unsupported platform: ' + platform);
}

function commandFor(platform, hooksDir, event) {
  if (platform === 'win32') {
    return 'powershell -NoProfile -ExecutionPolicy Bypass -File "' +
      path.join(hooksDir, 'notify.ps1') + '" -EventName ' + event;
  }
  return '"' + process.execPath + '" "' +
    path.join(hooksDir, 'notify-mac.js') + '" ' + event;
}

function buildClaudeHooks(platform, hooksDir) {
  const marker = platform === 'win32' ? 'notify.ps1' : 'notify-mac.js';
  const hooks = {
    Notification: [{
      matcher: '^(?!permission_prompt$).*$',
      hooks: [{
        type: 'command',
        command: commandFor(platform, hooksDir, 'Notification'),
        timeout: 20,
      }],
    }],
    Stop: [{
      hooks: [{
        type: 'command',
        command: commandFor(platform, hooksDir, 'Stop'),
        timeout: 20,
      }],
    }],
    PermissionRequest: [{
      hooks: [{
        type: 'command',
        command: commandFor(platform, hooksDir, 'Prompt'),
        timeout: 10,
        async: true,
      }],
    }],
  };
  return { hooks, marker };
}

function buildCodexHooks(platform, hooksDir) {
  const marker = platform === 'win32' ? 'notify.ps1' : 'notify-mac.js';
  const hooks = {
    Stop: [{
      hooks: [{
        type: 'command',
        command: commandFor(platform, hooksDir, 'Stop'),
        timeout: 20,
      }],
    }],
    PermissionRequest: [{
      hooks: [{
        type: 'command',
        command: commandFor(platform, hooksDir, 'Prompt'),
        timeout: 10,
        async: true,
      }],
    }],
  };
  return { hooks, marker };
}

function mergeHooks(settings, hooks, marker) {
  if (!settings.hooks || typeof settings.hooks !== 'object' || Array.isArray(settings.hooks)) {
    settings.hooks = {};
  }

  for (const event of Object.keys(hooks)) {
    const groups = hooks[event];
    const current = Array.isArray(settings.hooks[event]) ? settings.hooks[event] : [];
    const kept = [];

    for (const group of current) {
      if (!group || typeof group !== 'object') {
        kept.push(group);
        continue;
      }
      if (Array.isArray(group.hooks)) {
        const inner = group.hooks.filter(
          (hook) => !String((hook && hook.command) || '').includes(marker));
        if (inner.length) kept.push(Object.assign({}, group, { hooks: inner }));
      } else {
        kept.push(group);
      }
    }

    settings.hooks[event] = kept.concat(groups);
  }
  return settings;
}

function backupPath(file) {
  const stamp = new Date().toISOString().replace(/[-:T]/g, '').slice(0, 14);
  let candidate = file + '.bak-' + stamp;
  let index = 1;
  while (fs.existsSync(candidate)) {
    candidate = file + '.bak-' + stamp + '-' + index;
    index += 1;
  }
  return candidate;
}

function readJson(file) {
  const raw = fs.readFileSync(file, 'utf8').replace(/^﻿/, '');
  const data = JSON.parse(raw);
  if (!data || typeof data !== 'object' || Array.isArray(data)) {
    throw new Error(file + ' 顶层必须是 JSON 对象');
  }
  return data;
}

function writeJsonWithBackup(file, settings) {
  if (fs.existsSync(file)) {
    const backup = backupPath(file);
    fs.copyFileSync(file, backup);
    console.log('已备份：' + backup);
  } else {
    fs.mkdirSync(path.dirname(file), { recursive: true });
  }
  fs.writeFileSync(file, JSON.stringify(settings, null, 2) + '\n', 'utf8');
  console.log('已写入：' + file);
}

function installClaude(options) {
  const copied = installAssets(options.hooksDir, process.platform);
  console.log('已复制：');
  for (const file of copied) console.log('  ' + file);

  const built = buildClaudeHooks(process.platform, options.hooksDir);
  if (options.settings) {
    const target = path.resolve(expandHome(options.settings));
    let settings = {};
    if (fs.existsSync(target)) {
      try {
        settings = readJson(target);
      } catch (err) {
        throw new Error('settings.json 读取失败：' + err.message);
      }
    }
    mergeHooks(settings, built.hooks, built.marker);
    writeJsonWithBackup(target, settings);
  } else {
    console.log('\n未修改 settings.json。把以下配置合并进去，或加 --settings 让脚本代写：\n');
    console.log(JSON.stringify({ hooks: built.hooks }, null, 2));
  }
}

function installCodex(options) {
  const copied = installAssets(options.hooksDir, process.platform);
  console.log('已复制：');
  for (const file of copied) console.log('  ' + file);

  const target = path.resolve(expandHome(options.hooksFile || DEFAULT_CODEX_HOOKS));
  let settings = { description: 'Desktop notification cards (hook-toast)', hooks: {} };
  if (fs.existsSync(target)) {
    try {
      settings = readJson(target);
    } catch (err) {
      throw new Error('hooks.json 读取失败：' + err.message);
    }
  }
  if (!settings.description) {
    settings.description = 'Desktop notification cards (hook-toast)';
  }

  const built = buildCodexHooks(process.platform, options.hooksDir);
  mergeHooks(settings, built.hooks, built.marker);
  writeJsonWithBackup(target, settings);
  console.log('\nCodex 首次加载这些 hook 时可能需要在 /hooks 里确认信任。');
}

function parseNotify(argv) {
  const options = { hooksDir: DEFAULT_HOOKS };
  for (let i = 0; i < argv.length; i += 1) {
    const key = argv[i];
    const value = argv[i + 1];
    switch (key) {
      case '--title': options.title = value; i += 1; break;
      case '--message': options.message = value; i += 1; break;
      case '--event': options.event = value; i += 1; break;
      case '--project': options.project = value; i += 1; break;
      case '--session': options.session = value; i += 1; break;
      case '--hold': options.hold = value; i += 1; break;
      case '--theme': options.theme = value; i += 1; break;
      case '--hooks-dir': options.hooksDir = path.resolve(expandHome(value)); i += 1; break;
      case '--help': options.help = true; break;
      default: break;
    }
  }
  return options;
}

function parseInstall(argv) {
  const options = { hooksDir: null, target: 'claude' };
  for (let i = 0; i < argv.length; i += 1) {
    const key = argv[i];
    const value = argv[i + 1];
    switch (key) {
      case '--target': options.target = value; i += 1; break;
      case '--settings': options.settings = value; i += 1; break;
      case '--hooks-file': options.hooksFile = value; i += 1; break;
      case '--hooks-dir': options.hooksDir = path.resolve(expandHome(value)); i += 1; break;
      case '--help': options.help = true; break;
      default: break;
    }
  }
  return options;
}

function printUsage() {
  console.log([
    'hook-toast',
    '',
    '用法:',
    '  hook-toast <Notification|Stop|Prompt>            hook 模式（stdin JSON）',
    '  hook-toast notify --title T --message M          手动弹卡',
    '  hook-toast install [options]                     安装',
    '',
    'install 选项:',
    '  --target claude|codex       默认 claude',
    '  --settings <path>           Claude settings.json',
    '  --hooks-file <path>         Codex hooks.json（默认 ~/.codex/hooks.json）',
    '  --hooks-dir <path>          脚本安装目录（默认 ~/.claude/hooks 或 ~/.codex/hooks）',
    '',
    '示例:',
    '  hook-toast install --settings ~/.claude/settings.json',
    '  hook-toast install --target codex',
    '  hook-toast notify --title "构建完成" --message "用了 42s" --event Stop',
  ].join('\n'));
}

function installCommand(argv) {
  const options = parseInstall(argv);
  if (options.help) {
    printUsage();
    return;
  }
  if (!options.hooksDir) {
    options.hooksDir = options.target === 'codex'
      ? DEFAULT_CODEX_HOOKS_DIR
      : DEFAULT_HOOKS;
  }
  if (options.target === 'claude') {
    installClaude(options);
    return;
  }
  if (options.target === 'codex') {
    installCodex(options);
    return;
  }
  console.error('未知 target：' + options.target + '（可选 claude / codex）');
  process.exitCode = 1;
}

function main(argv) {
  const command = argv[0];

  if (!command || command === '-h' || command === '--help' || command === 'help') {
    printUsage();
    return;
  }
  if (command === '-v' || command === '--version') {
    console.log(require(path.join(ROOT, 'package.json')).version);
    return;
  }
  if (command === 'install') {
    installCommand(argv.slice(1));
    return;
  }
  if (command === 'notify') {
    const options = parseNotify(argv.slice(1));
    if (options.help) {
      printUsage();
      return;
    }
    notifyCommand(options);
    return;
  }
  if (command === 'hook') {
    const event = EVENTS.includes(argv[1]) ? argv[1] : 'Notification';
    hookCommand(event, { hooksDir: DEFAULT_HOOKS });
    return;
  }
  if (EVENTS.includes(command)) {
    hookCommand(command, { hooksDir: DEFAULT_HOOKS });
    return;
  }
  if (command === 'codex') {
    console.error('Codex 请使用 hooks：hook-toast install --target codex');
    process.exitCode = 1;
    return;
  }

  console.error('未知命令：' + command);
  printUsage();
  process.exitCode = 1;
}

if (require.main === module) {
  main(process.argv.slice(2));
}

module.exports = {
  EVENTS,
  buildClaudeHooks,
  buildCodexHooks,
  mergeHooks,
  notifyCommand,
  hookCommand,
  installAssets,
  expandHome,
  commandFor,
};