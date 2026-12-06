'use strict';

const test = require('node:test');
const assert = require('node:assert');
const { composeEvent, projectOf } = require('../macos/notify-mac.js');

test('Stop uses last_assistant_message when message is empty', () => {
  const out = composeEvent('Stop', {
    last_assistant_message: '重构完成，测试全部通过',
  });
  assert.deepEqual(out, { event: 'Stop', message: '重构完成，测试全部通过' });
});

test('Stop prefers message over last_assistant_message', () => {
  const out = composeEvent('Stop', {
    message: '自定义',
    last_assistant_message: '长文本',
  });
  assert.equal(out.message, '自定义');
});

test('permission notifications become Prompt cards', () => {
  const out = composeEvent('Notification', {
    notification_type: 'permission_prompt',
    message: 'Claude needs your permission to use Bash',
  });
  assert.equal(out.event, 'Prompt');
  assert.match(out.message, /permission/i);
});

test('AskUserQuestion shows the first question and the count', () => {
  const out = composeEvent('Prompt', {
    tool_name: 'AskUserQuestion',
    tool_input: { questions: [{ question: '用哪个包管理器？' }, { question: '要加测试吗？' }] },
  });
  assert.equal(out.message, '用哪个包管理器？（共 2 个问题）');
});

test('ExitPlanMode gets a readable message', () => {
  const out = composeEvent('Prompt', { tool_name: 'ExitPlanMode' });
  assert.equal(out.event, 'Prompt');
  assert.equal(out.message, '计划已生成，等待你审核确认');
});

test('tool permission includes the command detail', () => {
  const out = composeEvent('Prompt', {
    tool_name: 'Bash',
    tool_input: { command: 'npm publish' },
  });
  assert.equal(out.message, '需要授权 Bash：npm publish');
});

test('Prompt without details still has a fallback message', () => {
  const out = composeEvent('Prompt', {});
  assert.equal(out.message, '正在等待你的操作');
});

test('projectOf returns the last path segment', () => {
  assert.equal(projectOf({ cwd: '/work/my-app/' }), 'my-app');
  assert.equal(projectOf({ cwd: 'C:/work/my-app' }), 'my-app');
});