import { describe, expect, it } from '@effect/vitest';
import { makePlatform } from '@rasm/claude-harness/host/platform';
import { Bash } from '@rasm/claude-harness/session/bash';
import { Ledger } from '@rasm/claude-harness/session/ledger';
import { Shell } from '@rasm/shell/shell';
import { Dialect } from '@rasm/shell/syntax/dialect';
import type { ToolCallInput, ToolCallResult } from 'claude-code';
import { Effect, HashMap, Option, Path, SubscriptionRef } from 'effect';
import { processor } from 'sh-syntax/sync';
import { HarnessFixture } from '#/fake-engine';

// --- [TESTS] ---------------------------------------------------------------------------

describe(Ledger, () => {
    it.effect.each([
        { input: { tool: 'Write', tool_use_id: 'write-1', file_path: '/fixture/one.txt', content: 'blue' }, result: { result: { filePath: '/fixture/one.txt' } }, changes: [{ path: '/fixture/one.txt', removed: false }], commit: Option.none(), background: Option.none(), end: 'Some' },
        { input: { tool: 'Edit', tool_use_id: 'edit-1', file_path: '/fixture/two.txt', old_string: 'blue', new_string: 'green' }, result: { result: { filePath: '/fixture/two.txt', staged: true } }, changes: [], commit: Option.none(), background: Option.none(), end: 'Some' },
        { input: { tool: 'Write', tool_use_id: 'write-2', file_path: '/fixture/three.txt', content: 'cyan' }, result: { result: { filePath: '/fixture/three.txt' }, isError: true }, changes: [], commit: Option.none(), background: Option.none(), end: 'Some' },
        { input: { tool: 'Bash', tool_use_id: 'bash-1', command: 'echo sample' }, result: { result: { gitOperation: { commit: { sha: 'abc123' } } } }, changes: [], commit: Option.some('abc123'), background: Option.none(), end: 'Some' },
        { input: { tool: 'Bash', tool_use_id: 'bash-2', command: 'sleep 600' }, result: { result: { backgroundTaskId: 'task-1', backgroundedByUser: true } }, changes: [], commit: Option.none(), background: Option.some({ task: 'task-1', byUser: true }), end: 'None' },
    ] satisfies readonly {
        readonly input: ToolCallInput;
        readonly result: ToolCallResult;
        readonly changes: readonly { readonly path: string; readonly removed: boolean }[];
        readonly commit: Option.Option<string>;
        readonly background: Option.Option<{ readonly task: string; readonly byUser: boolean }>;
        readonly end: Option.Option<unknown>['_tag'];
    }[])('records facts from successful tool answers only, and leaves a backgrounded call running: $input.tool_use_id', ({ input, result, changes, commit, background, end }) =>
        Effect.gen(function* () {
            const ledger = yield* Ledger.make;
            yield* ledger.track(input, Effect.succeed(result));
            yield* ledger.track(input, Effect.succeed({ result: { filePath: '/fixture/wrong.txt' } }));
            const uses = yield* SubscriptionRef.get(ledger.uses);

            expect(HashMap.size(uses)).toBe(1);
            expect(Option.getOrUndefined(HashMap.get(uses, input.tool_use_id))).toMatchObject({ tool: input.tool, changes, commit, background, end: { _tag: end } });
        }),
    );

    it.effect('records parsed invocations and their declared writes and removals without running the command', () =>
        Effect.gen(function* () {
            const host = HarnessFixture.host({ process: { open: () => Promise.reject(new Error('process.open failed: ENOENT')) }, fs: { stat: (file) => (file === '/fixture' ? Promise.resolve({ kind: 'dir', size: 0, mtimeMs: 0, isLink: false, realPath: file }) : Promise.reject(new Error('stat failed: ENOENT'))) } });
            const run = Effect.gen(function* () {
                const path = yield* Path.Path;
                const shell = yield* Shell.make({ processor });
                const ledger = yield* Ledger.make;
                const session: Bash['Service'] = {
                    shell: () => {
                        const at = { dialect: Dialect.posix('/bin/sh', {}), cwd: '/fixture' };
                        return Effect.succeed({ path, environment: Effect.succeed(at), read: (source) => shell.read(source, at), command: () => Effect.die('fixture must never build a command'), exec: () => Effect.die('fixture must never execute a command') });
                    },
                };
                yield* ledger.track({ tool: 'Bash', tool_use_id: 'parse-1', command: 'touch /fixture/new.txt; rm /fixture/old.txt' }, Effect.succeed({ result: {} })).pipe(Effect.provideService(Bash, session));
                const use = HashMap.get(yield* SubscriptionRef.get(ledger.uses), 'parse-1');

                expect(use).toMatchObject({
                    _tag: 'Some',
                    value: {
                        programs: [
                            { program: 'touch', operands: ['/fixture/new.txt'], cwd: Option.some('/fixture') },
                            { program: 'rm', operands: ['/fixture/old.txt'], cwd: Option.some('/fixture') },
                        ],
                        changes: [
                            { path: '/fixture/new.txt', removed: false },
                            { path: '/fixture/old.txt', removed: true },
                        ],
                    },
                });
            });
            yield* run.pipe(Effect.provide(makePlatform(host)));
        }),
    );
});
