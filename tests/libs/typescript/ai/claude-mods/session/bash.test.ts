import { expect, layer } from '@effect/vitest';
import { DateTime, Effect, FileSystem, Path, Schema } from 'effect';
import { HeadlessSession } from '#/headless-session';

// --- [OPERATIONS] ----------------------------------------------------------------------

const evaluate = (operation: string, ...args: readonly Schema.Json[]) => HeadlessSession.use((session) => session.evaluate(operation, ...args));
const decodeId = Schema.decodeUnknownEffect(Schema.Struct({ value: Schema.String }));

// --- [TESTS] ---------------------------------------------------------------------------

layer(HeadlessSession.layer({ plugin: 'shell-plugin' }), { excludeTestServices: true })('commands of a running session', (it) => {
    it.effect(
        'runs one simple command, and refuses every other form',
        Effect.fnUntraced(function* () {
            const refused = ['echo blue; echo green', 'echo blue | cat', 'COLOR=blue echo green', 'echo blue &', '! true', 'if true; then echo blue; fi'];

            expect(yield* evaluate('Bash.run', 'echo "$(printf blue)"')).toStrictEqual({ value: { code: 0, stdout: 'blue\n' } });
            expect(yield* Effect.forEach(refused, (source) => evaluate('Bash.run', source))).toMatchObject(refused.map(() => ({ failure: { _tag: 'BadArgument' } })));
        }),
    );

    it.effect(
        "sources the session's newest shell snapshot, then its hooks by number, before a command",
        Effect.fnUntraced(function* () {
            const [fs, path, { folder }] = yield* Effect.all([FileSystem.FileSystem, Path.Path, HeadlessSession]);
            const { value } = yield* evaluate('Engine.id').pipe(Effect.flatMap(decodeId));
            const snapshots = path.join(folder, 'config', 'shell-snapshots');
            const hooks = path.join(folder, 'config', 'session-env', value);
            const tomorrow = yield* Effect.map(DateTime.now, DateTime.add({ days: 1 }));
            const later = DateTime.toDate(tomorrow);
            yield* Effect.forEach([snapshots, hooks], (at) => fs.makeDirectory(at, { recursive: true }));
            yield* Effect.forEach(
                [
                    [path.join(snapshots, 'snapshot-sh-2.sh'), 'newest'],
                    [path.join(snapshots, 'snapshot-sh-9.sh'), 'older'],
                    [path.join(hooks, '3-hook-10.sh'), 'tenth'],
                    [path.join(hooks, '3-hook-2.sh'), 'second'],
                ] as const,
                ([file, word]) => fs.writeFileString(file, `export ORDER="$ORDER ${word}"\n`),
            );
            yield* fs.utimes(path.join(snapshots, 'snapshot-sh-2.sh'), later, later);

            expect(yield* evaluate('Bash.run', 'printenv ORDER')).toStrictEqual({ value: { code: 0, stdout: ' newest second tenth\n' } });
        }),
    );

    it.effect(
        'records the programs and file changes of a command that ran, and none of one denied',
        Effect.fnUntraced(function* () {
            expect(yield* evaluate('Calls.bash', 'touch /colors/new; rm /colors/old', { result: {} })).toMatchObject({
                value: {
                    programs: [
                        { program: 'touch', operands: ['/colors/new'] },
                        { program: 'rm', operands: ['/colors/old'] },
                    ],
                    changes: [
                        { path: '/colors/new', removed: false },
                        { path: '/colors/old', removed: true },
                    ],
                },
            });
            expect(yield* evaluate('Calls.bash', 'touch /colors/denied', { deny: 'forbidden' })).toStrictEqual({ value: { programs: [], changes: [] } });
        }),
    );

    it.effect.each([
        { variables: ['OTHER=1'], missing: ['SHELL', 'HOME'] },
        { variables: ['HOME=/home', 'SHELL='], missing: ['SHELL'] },
        { variables: ['SHELL=/bin/sh'], missing: ['HOME'] },
    ])(
        'names $missing missing from an environment of $variables',
        Effect.fnUntraced(function* ({ variables, missing }) {
            expect(yield* evaluate('Bash.runIn', ...variables)).toStrictEqual({ failure: { _tag: 'Unconfigured', missing } });
        }),
    );

    it.effect(
        'hides a command whole where a word of it is secret',
        Effect.fnUntraced(function* () {
            const source = 'curl --oauth2-bearer cobalt https://example.invalid';
            const line: unknown = expect.stringMatching(/(?:^|\n)exec curl --oauth2-bearer cobalt https:\/\/example\.invalid$/v);

            expect(yield* evaluate('Bash.argumentsOf', source, 'cobalt')).toStrictEqual({ value: { shown: ['-c', line], hidden: ['-c', { secret: line }] } });
        }),
    );

    it.effect(
        'fails a command whose child the host names no process id for, leaving no child behind',
        Effect.fnUntraced(function* () {
            const [fs, path, { folder }] = yield* Effect.all([FileSystem.FileSystem, Path.Path, HeadlessSession]);
            const late = path.join(folder, 'late');

            expect(yield* evaluate('Bash.runUnnamed', `sh -c 'sleep 0.3; echo late > ${late}'`)).toMatchObject({ failure: { _tag: 'Unknown', description: 'missing child process id' } });

            yield* Effect.sleep('600 millis');

            expect(yield* fs.exists(late)).toBe(false);
        }),
    );
});
