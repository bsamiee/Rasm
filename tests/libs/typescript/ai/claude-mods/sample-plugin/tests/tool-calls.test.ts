import type { ToolCallArgs, ToolCallResult } from 'claude-code';
import { type Engine, expect } from 'claude-code/testing';
import { Schema } from 'effect';
import { it } from '#/sample-plugin/tests/it';
import { operate } from '#/sample-plugin/tests/operate';

// --- [TYPES] ---------------------------------------------------------------------------

const Held = Schema.Struct({ _tag: Schema.String, value: Schema.optionalKey(Schema.Json) });
const Uses = Schema.Struct({ value: Schema.Array(Schema.Struct({ tool: Schema.String, outcome: Schema.String, changes: Schema.Json, commit: Held, background: Held, end: Held, opaque: Schema.Boolean })) });

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeTask = Schema.decodeUnknownSync(Schema.Struct({ task: Schema.String }));
const decodeUses = Schema.decodeUnknownSync(Uses);

const readUses = async ($: Engine) => {
    const { value } = decodeUses(await operate($, 'ToolCalls.read'));
    return value;
};

// --- [FIXTURES] ------------------------------------------------------------------------

const NONE = { _tag: 'None' };

const changed = (path: string) => ({ changes: [{ path, removed: false }], opaque: false });

const ANSWERS: readonly { readonly answer: string; readonly call: ToolCallArgs & { readonly tool: string }; readonly result: ToolCallResult; readonly facts: object }[] = [
    { answer: 'a write', call: { tool: 'Write', file_path: '/colors/one', content: 'blue' }, result: { result: { filePath: '/colors/one' } }, facts: changed('/colors/one') },
    { answer: 'an edit staged for review', call: { tool: 'Edit', file_path: '/colors/two', old_string: 'blue', new_string: 'red' }, result: { result: { filePath: '/colors/two', staged: true } }, facts: { opaque: false } },
    { answer: 'a failed write', call: { tool: 'Write', file_path: '/colors/three', content: 'cyan' }, result: { result: { filePath: '/colors/three' }, isError: true }, facts: { outcome: 'failed' } },
    { answer: 'a denied write', call: { tool: 'Write', file_path: '/colors/four', content: 'red' }, result: { deny: 'blocked' }, facts: { outcome: 'refused', opaque: false } },
    { answer: 'a notebook edit', call: { tool: 'NotebookEdit', notebook_path: '/colors/a.ipynb', new_source: '1' }, result: { result: { notebook_path: '/colors/a.ipynb' } }, facts: changed('/colors/a.ipynb') },
    { answer: 'a refused notebook edit', call: { tool: 'NotebookEdit', notebook_path: '/colors/b.ipynb', new_source: '1' }, result: { result: { notebook_path: '/colors/b.ipynb', error: 'no such cell' } }, facts: { opaque: false } },
    { answer: 'a commit', call: { tool: 'Bash', command: 'git commit' }, result: { result: { gitOperation: { commit: { sha: 'abc123' } } } }, facts: { commit: { _tag: 'Some', value: 'abc123' } } },
];

// --- [TESTS] ---------------------------------------------------------------------------

it('records of a finished call how it ended, the file changes and the commit its answer states', async ($, on) => {
    const results = ANSWERS.values();
    on('tool.call', () => results.next().value?.result ?? { deny: 'no answer' });
    const recorded = await Array.fromAsync(ANSWERS, async ({ answer, call }) => {
        const before = await readUses($);
        await $.tool.call(call);
        const after = await readUses($);
        return after.filter(({ end }) => before.every((use) => use.end.value !== end.value)).map(({ tool, outcome, changes, commit, end, opaque }) => ({ answer, tool, outcome, changes, commit, opaque, end: end._tag }));
    });

    expect(recorded.flat()).toStrictEqual(ANSWERS.map(({ answer, call: { tool }, facts }) => ({ answer, tool, outcome: 'ended', changes: [], commit: NONE, opaque: true, ...facts, end: 'Some' })));
});

it('ends a call sent to the background as the notification of its own task says it ended', async ($, on) => {
    const tasks = ['task-1', 'task-2', 'task-3'].values();
    on('tool.call', () => ({ result: { backgroundTaskId: tasks.next().value, backgroundedByUser: true } }));
    on('prompt.submit', (_, { text }) => ({ text }));
    await $.tool.call({ tool: 'Bash', command: 'sleep 1' });
    await $.tool.call({ tool: 'Bash', command: 'sleep 2' });
    await $.tool.call({ tool: 'Bash', command: 'sleep 3' });
    const outcomesAfter = async (kind: 'composer' | 'task-notification', task: string, status: string) => {
        await $.prompt.submit({ text: `<task-notification>\n<task-id>${task}</task-id>\n<tool-use-id>toolu_1</tool-use-id>\n<status>${status}</status>\n</task-notification>`, wait: true, origin: { kind } });
        const uses = await readUses($);
        return Object.fromEntries(uses.map(({ background, outcome }) => [decodeTask(background.value).task, outcome]));
    };

    expect([await outcomesAfter('composer', 'task-1', 'completed'), await outcomesAfter('task-notification', 'task-1', 'completed'), await outcomesAfter('task-notification', 'task-2', 'failed'), await outcomesAfter('task-notification', 'task-1', 'failed')]).toStrictEqual([
        { 'task-1': 'running', 'task-2': 'running', 'task-3': 'running' },
        { 'task-1': 'ended', 'task-2': 'running', 'task-3': 'running' },
        { 'task-1': 'ended', 'task-2': 'failed', 'task-3': 'running' },
        { 'task-1': 'ended', 'task-2': 'failed', 'task-3': 'running' },
    ]);
});
