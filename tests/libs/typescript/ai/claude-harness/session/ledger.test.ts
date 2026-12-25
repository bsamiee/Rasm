import { describe, expect, it } from '@effect/vitest';
import { makePlatform } from '@rasm/claude-harness/host/platform';
import { Bash } from '@rasm/claude-harness/session/bash';
import { Ledger } from '@rasm/claude-harness/session/ledger';
import { Shell } from '@rasm/shell/shell';
import { Dialect } from '@rasm/shell/syntax/dialect';
import type { ToolCallInput, ToolCallResult } from 'claude-code';
import { Array, DateTime, Effect, HashMap, Option, Path, SubscriptionRef } from 'effect';
import { TestClock } from 'effect/testing';
import { processor } from 'sh-syntax/sync';
import { FakeEngine } from '#/fake-engine';

// --- [OPERATIONS] ----------------------------------------------------------------------

const useOf = ({ uses }: Ledger['Service'], call: string) =>
    uses.pipe(
        SubscriptionRef.get,
        Effect.flatMap((held) => held.pipe(HashMap.get(call), Effect.fromOption)),
    );

// --- [FIXTURES] ------------------------------------------------------------------------

const BARE = { changes: Array.empty<{ readonly path: string; readonly removed: boolean }>(), commit: Option.none<string>(), background: Option.none<{ readonly task: string; readonly byUser: boolean }>(), end: { _tag: 'Some' } };

// --- [TESTS] ---------------------------------------------------------------------------

describe(Ledger, () => {
    it.effect.each<{ readonly answer: string; readonly input: ToolCallInput; readonly result: ToolCallResult; readonly facts: Partial<typeof BARE> }>([
        { answer: 'a write', input: { tool: 'Write', tool_use_id: 'call', file_path: '/sample/one.txt', content: 'blue' }, result: { result: { filePath: '/sample/one.txt' } }, facts: { changes: [{ path: '/sample/one.txt', removed: false }] } },
        { answer: 'a staged edit', input: { tool: 'Edit', tool_use_id: 'call', file_path: '/sample/two.txt', old_string: 'blue', new_string: 'green' }, result: { result: { filePath: '/sample/two.txt', staged: true } }, facts: {} },
        { answer: 'a failed write', input: { tool: 'Write', tool_use_id: 'call', file_path: '/sample/three.txt', content: 'cyan' }, result: { result: { filePath: '/sample/three.txt' }, isError: true }, facts: {} },
        { answer: 'a denied write', input: { tool: 'Write', tool_use_id: 'call', file_path: '/sample/four.txt', content: 'red' }, result: { deny: 'blocked' }, facts: {} },
        { answer: 'a notebook edit', input: { tool: 'NotebookEdit', tool_use_id: 'call', notebook_path: '/sample/a.ipynb', new_source: '1' }, result: { result: { notebook_path: '/sample/a.ipynb' } }, facts: { changes: [{ path: '/sample/a.ipynb', removed: false }] } },
        { answer: 'a failed notebook edit', input: { tool: 'NotebookEdit', tool_use_id: 'call', notebook_path: '/sample/b.ipynb', new_source: '1' }, result: { result: { notebook_path: '/sample/b.ipynb', error: 'bad cell' } }, facts: {} },
        { answer: 'a commit', input: { tool: 'Bash', tool_use_id: 'call', command: 'echo sample' }, result: { result: { gitOperation: { commit: { sha: 'abc123' } } } }, facts: { commit: Option.some('abc123') } },
        { answer: 'a command sent to the background', input: { tool: 'Bash', tool_use_id: 'call', command: 'sleep 600' }, result: { result: { backgroundTaskId: 'task-1', backgroundedByUser: true } }, facts: { background: Option.some({ task: 'task-1', byUser: true }), end: { _tag: 'None' } } },
    ])('records of $answer what the answer states: $facts', ({ input, result, facts }) =>
        Effect.gen(function* () {
            const ledger = yield* Ledger.make;
            yield* ledger.track(input, Effect.succeed(result));

            expect(yield* useOf(ledger, 'call')).toMatchObject({ tool: input.tool, ...BARE, ...facts });
        }),
    );

    it.effect('keeps the first record of a call whose id is tracked again', () =>
        Effect.gen(function* () {
            const ledger = yield* Ledger.make;
            const write = { tool: 'Write', tool_use_id: 'call', file_path: '/sample/one.txt', content: 'blue' } as const;
            yield* ledger.track(write, Effect.succeed({ result: { filePath: '/sample/one.txt' } }));
            yield* ledger.track(write, Effect.succeed({ result: { filePath: '/sample/other.txt' } }));

            expect(HashMap.size(yield* SubscriptionRef.get(ledger.uses))).toBe(1);
            expect((yield* useOf(ledger, 'call')).changes).toStrictEqual([{ path: '/sample/one.txt', removed: false }]);
        }),
    );

    it.effect('ends a background call once, at the first notification of its own task', () =>
        Effect.gen(function* () {
            const ledger = yield* Ledger.make;
            const background = (call: string, task: string) => ledger.track({ tool: 'Bash', tool_use_id: call, command: 'sleep 10' }, Effect.succeed({ result: { backgroundTaskId: task, backgroundedByUser: false } }));
            const ends = Effect.map(Effect.all([useOf(ledger, 'first'), useOf(ledger, 'second')]), (uses) => uses.map(({ end }) => Option.map(end, DateTime.toEpochMillis)));
            const notify = (kind: 'composer' | 'task-notification') => TestClock.adjust('5 seconds').pipe(Effect.andThen(ledger.settle({ text: 'Finished <task-id>task-1</task-id>', wait: true, origin: { kind } })));
            yield* background('first', 'task-1');
            yield* background('second', 'task-2');
            yield* notify('composer');

            expect(yield* ends).toStrictEqual([Option.none(), Option.none()]);

            yield* notify('task-notification');

            expect(yield* ends).toStrictEqual([Option.some(10_000), Option.none()]);

            yield* notify('task-notification');

            expect(yield* ends).toStrictEqual([Option.some(10_000), Option.none()]);
        }),
    );

    it.effect('records the programs and file changes of a Bash command that ran, and none of one denied', () =>
        Effect.gen(function* () {
            const host = FakeEngine.make({ process: { open: () => Promise.reject(new Error('process.open failed: ENOENT')) }, fs: { stat: (file) => (file === '/sample' ? Promise.resolve({ kind: 'dir', size: 0, mtimeMs: 0, isLink: false, realPath: file }) : Promise.reject(new Error('stat failed: ENOENT'))) } });
            const run = Effect.gen(function* () {
                const path = yield* Path.Path;
                const shell = yield* Shell.make({ processor });
                const ledger = yield* Ledger.make;
                const session: Bash['Service'] = {
                    shell: () => {
                        const at = { dialect: Dialect.posix('/bin/sh', {}), cwd: '/sample' };
                        return Effect.succeed({ path, environment: Effect.succeed(at), read: (source) => shell.parse(source, at), command: () => Effect.die('sample must never build a command'), exec: () => Effect.die('sample must never execute a command') });
                    },
                };
                yield* ledger.track({ tool: 'Bash', tool_use_id: 'parse-1', command: 'touch /sample/new.txt; rm /sample/old.txt' }, Effect.succeed({ result: {} })).pipe(Effect.provideService(Bash, session));
                yield* ledger.track({ tool: 'Bash', tool_use_id: 'parse-2', command: 'touch /sample/denied.txt' }, Effect.succeed({ deny: 'forbidden' })).pipe(Effect.provideService(Bash, session));
                const uses = yield* SubscriptionRef.get(ledger.uses);

                expect(HashMap.get(uses, 'parse-1')).toMatchObject({
                    _tag: 'Some',
                    value: {
                        programs: [
                            { program: 'touch', operands: ['/sample/new.txt'], cwd: Option.some('/sample') },
                            { program: 'rm', operands: ['/sample/old.txt'], cwd: Option.some('/sample') },
                        ],
                        changes: [
                            { path: '/sample/new.txt', removed: false },
                            { path: '/sample/old.txt', removed: true },
                        ],
                    },
                });
                expect(Option.getOrUndefined(HashMap.get(uses, 'parse-2'))).toMatchObject({ programs: [], changes: [] });
            });
            yield* run.pipe(Effect.provide(makePlatform(host)));
        }),
    );
});
