import type { ToolCallArgs, ToolCallResult } from 'claude-code';
import { type Engine, expect } from 'claude-code/testing';
import { Schema } from 'effect';
import { evaluate } from '#/sample-plugin/tests/evaluate';
import { it } from '#/sample-plugin/tests/it';

// --- [TYPES] ---------------------------------------------------------------------------

const Held = Schema.Struct({ _tag: Schema.String, value: Schema.optionalKey(Schema.Json) });
const Uses = Schema.Struct({ value: Schema.Record(Schema.String, Schema.Struct({ tool: Schema.String, changes: Schema.Json, commit: Held, background: Held, end: Held })) });

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeUses = Schema.decodeUnknownSync(Uses);
const readUses = async ($: Engine) => {
    const outcome = await evaluate($, 'ToolCalls.read');
    return Object.values(decodeUses(outcome).value);
};

// --- [FIXTURES] ------------------------------------------------------------------------

const NONE = { _tag: 'None' };
const BARE = { changes: [], commit: NONE };
const ANSWERS: readonly { readonly answer: string; readonly call: ToolCallArgs & { readonly tool: string }; readonly result: ToolCallResult; readonly facts: object }[] = [
    { answer: 'a write', call: { tool: 'Write', file_path: '/colors/one', content: 'blue' }, result: { result: { filePath: '/colors/one' } }, facts: { changes: [{ path: '/colors/one', removed: false }] } },
    { answer: 'an edit staged for review', call: { tool: 'Edit', file_path: '/colors/two', old_string: 'blue', new_string: 'red' }, result: { result: { filePath: '/colors/two', staged: true } }, facts: {} },
    { answer: 'a failed write', call: { tool: 'Write', file_path: '/colors/three', content: 'cyan' }, result: { result: { filePath: '/colors/three' }, isError: true }, facts: {} },
    { answer: 'a denied write', call: { tool: 'Write', file_path: '/colors/four', content: 'red' }, result: { deny: 'blocked' }, facts: {} },
    { answer: 'a notebook edit', call: { tool: 'NotebookEdit', notebook_path: '/colors/a.ipynb', new_source: '1' }, result: { result: { notebook_path: '/colors/a.ipynb' } }, facts: { changes: [{ path: '/colors/a.ipynb', removed: false }] } },
    { answer: 'a refused notebook edit', call: { tool: 'NotebookEdit', notebook_path: '/colors/b.ipynb', new_source: '1' }, result: { result: { notebook_path: '/colors/b.ipynb', error: 'no such cell' } }, facts: {} },
    { answer: 'a commit', call: { tool: 'Bash', command: 'git commit' }, result: { result: { gitOperation: { commit: { sha: 'abc123' } } } }, facts: { commit: { _tag: 'Some', value: 'abc123' } } },
];

// --- [TESTS] ---------------------------------------------------------------------------

it('records of a finished call the file changes and the commit its answer states', async ($, on) => {
    const results = ANSWERS.values();
    on('tool.call', () => results.next().value?.result ?? { deny: 'no answer' });
    const recorded = await Array.fromAsync(ANSWERS, async ({ answer, call }) => {
        const before = await readUses($);
        await $.tool.call(call);
        const after = await readUses($);
        return after.filter(({ end }) => before.every((use) => use.end.value !== end.value)).map(({ tool, changes, commit, end }) => ({ answer, tool, changes, commit, end: end._tag }));
    });

    expect(recorded.flat()).toStrictEqual(ANSWERS.map(({ answer, call: { tool }, facts }) => ({ answer, tool, ...BARE, ...facts, end: 'Some' })));
});

it('ends a call sent to the background at the first notification of its own task', async ($, on) => {
    const tasks = ['task-1', 'task-2'].values();
    on('tool.call', () => ({ result: { backgroundTaskId: tasks.next().value, backgroundedByUser: true } }));
    on('prompt.submit', (_, { text }) => ({ text }));
    await $.tool.call({ tool: 'Bash', command: 'sleep 1' });
    await $.tool.call({ tool: 'Bash', command: 'sleep 2' });
    const endsAfter = async (kind: 'composer' | 'task-notification') => {
        await $.prompt.submit({ text: 'Finished <task-id>task-1</task-id>', wait: true, origin: { kind } });
        const uses = await readUses($);
        return uses.map(({ background, end }) => ({ background: background.value, end })).toSorted((left, right) => Number(right.end._tag === 'Some') - Number(left.end._tag === 'Some'));
    };
    const first = await endsAfter('composer');
    const second = await endsAfter('task-notification');

    expect(first.map(({ end }) => end)).toStrictEqual([NONE, NONE]);
    expect(second).toStrictEqual([
        { background: { task: 'task-1', byUser: true }, end: { _tag: 'Some', value: expect.any(String) } },
        { background: { task: 'task-2', byUser: true }, end: NONE },
    ]);
    expect(await endsAfter('task-notification')).toStrictEqual(second);
});
