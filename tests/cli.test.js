'use strict';

const test = require('node:test');
const assert = require('node:assert');
const os = require('node:os');
const path = require('node:path');
const cli = require('../bin/hook-toast.js');

const WIN_DIR = 'C:\\Users\\me\\.claude\\hooks';
const MAC_DIR = '/Users/me/.claude/hooks';

function commandsOf(hooks, event) {
  return hooks[event].flatMap((group) => group.hooks.map((hook) => hook.command));
}

test('Claude hooks cover Notification / Stop / PermissionRequest', () => {
  const built = cli.buildClaudeHooks('win32', WIN_DIR);

  assert.deepEqual(Object.keys(built.hooks).sort(),
    ['Notification', 'PermissionRequest', 'Stop']);
  assert.equal(built.hooks.Notification[0].matcher, '^(?!permission_prompt$).*$');
  assert.equal(built.hooks.PermissionRequest[0].hooks[0].async, true);
  assert.equal(built.hooks.PermissionRequest[0].hooks[0].timeout, 10);

  assert.match(commandsOf(built.hooks, 'Notification')[0], /notify\.ps1.*Notification$/);
  assert.match(commandsOf(built.hooks, 'Stop')[0], /notify\.ps1.*Stop$/);
  assert.match(commandsOf(built.hooks, 'PermissionRequest')[0], /notify\.ps1.*Prompt$/);
});

test('macOS commands use the current node binary and notify-mac.js', () => {
  const built = cli.buildClaudeHooks('darwin', MAC_DIR);

  for (const event of ['Notification', 'Stop', 'Prompt']) {
    const command = built.hooks[event === 'Prompt' ? 'PermissionRequest' : event]
      .flatMap((group) => group.hooks)[0].command;
    assert.ok(command.includes(process.execPath), event + ' should run node');
    assert.ok(command.includes(path.join(MAC_DIR, 'notify-mac.js')));
    assert.match(command, new RegExp(' ' + event + '$'));
  }
});

test('Codex only gets Stop and PermissionRequest', () => {
  const built = cli.buildCodexHooks('win32', 'C:\\Users\\me\\.codex\\hooks');

  assert.deepEqual(Object.keys(built.hooks).sort(), ['PermissionRequest', 'Stop']);
  assert.equal(built.hooks.PermissionRequest[0].hooks[0].async, true);
  assert.match(commandsOf(built.hooks, 'Stop')[0], /notify\.ps1.*Stop$/);
});

test('mergeHooks is idempotent and keeps unrelated hooks', () => {
  const built = cli.buildClaudeHooks('win32', WIN_DIR);
  const settings = {
    permissions: { allow: ['Read'] },
    hooks: {
      Stop: [{ hooks: [{ type: 'command', command: 'echo existing' }] }],
    },
  };

  cli.mergeHooks(settings, built.hooks, built.marker);
  cli.mergeHooks(settings, built.hooks, built.marker);

  assert.deepEqual(settings.permissions, { allow: ['Read'] });

  const stopCommands = commandsOf(settings.hooks, 'Stop');
  assert.equal(stopCommands.filter((c) => c.includes('notify.ps1')).length, 1);
  assert.ok(stopCommands.includes('echo existing'));

  const notificationCommands = commandsOf(settings.hooks, 'Notification');
  assert.equal(notificationCommands.length, 1);
  assert.equal(settings.hooks.Notification[0].matcher, '^(?!permission_prompt$).*$');
});

test('mergeHooks drops a group left empty after removing old entries', () => {
  const settings = {
    hooks: {
      Stop: [
        { hooks: [{ type: 'command', command: 'powershell -File notify.ps1 -EventName Stop' }] },
      ],
    },
  };

  cli.mergeHooks(settings, { Stop: [] }, 'notify.ps1');

  assert.deepEqual(settings.hooks.Stop, []);
});

test('expandHome only expands a leading tilde', () => {
  assert.equal(cli.expandHome('~/.claude'), os.homedir() + '/.claude');
  assert.equal(cli.expandHome('/tmp/~x'), '/tmp/~x');
  assert.equal(cli.expandHome(''), '');
});

test('commandFor quotes paths and ends with the event name', () => {
  assert.equal(
    cli.commandFor('win32', WIN_DIR, 'Stop'),
    'powershell -NoProfile -ExecutionPolicy Bypass -File "' +
      path.join(WIN_DIR, 'notify.ps1') + '" -EventName Stop');
});