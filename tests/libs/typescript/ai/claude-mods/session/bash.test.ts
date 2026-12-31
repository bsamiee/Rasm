import { expect, layer } from '@effect/vitest';
import { runProcess } from '@rasm/process/run';
import { DateTime, Effect, FileSystem, Path, Schema } from 'effect';
import { PluginSession } from '#/plugin-session';

// --- [OPERATIONS] ----------------------------------------------------------------------

const { evaluate, runsAfter } = PluginSession;

const decodeFailed = Schema.decodeUnknownEffect(Schema.Struct({ value: Schema.Struct({ message: Schema.String, pid: Schema.Int }) }));
const decodeId = Schema.decodeUnknownEffect(Schema.Struct({ value: Schema.String }));

// --- [TESTS] ---------------------------------------------------------------------------

layer(PluginSession.layer({ plugin: 'shell-plugin' }), { excludeTestServices: true })('commands of a running session', (it) => {
    it.effect(
        'runs one simple command, and refuses every other form',
        Effect.fnUntraced(function* () {
            const unsupportedCommands = ['echo blue; echo green', 'echo blue | cat', 'COLOR=blue echo green', 'echo blue &', '! true', 'if true; then echo blue; fi'];

            expect(yield* evaluate('Commands.run', 'echo "$(printf blue)"')).toStrictEqual({ value: { code: 0, stdout: 'blue\n' } });
            expect(yield* Effect.forEach(unsupportedCommands, (source) => evaluate('Commands.run', source))).toMatchObject(unsupportedCommands.map(() => ({ failure: { _tag: 'BadArgument' } })));
        }),
    );

    it.effect(
        'keeps the selected startup files for each command and picks up changes to hooks and sessions on the next parse',
        Effect.fnUntraced(function* () {
            const [fs, path, { text }] = yield* Effect.all([FileSystem.FileSystem, Path.Path, runProcess(['bash', '-c', 'echo "$BASH"'])]);
            const folder = yield* fs.makeTempDirectoryScoped();
            const launch = path.join(folder, 'launch.sh');
            const session = yield* PluginSession.make({ plugin: 'shell-plugin', home: folder, env: { CLAUDE_CODE_SHELL: text, CLAUDE_ENV_FILE: launch } });
            const { value } = yield* session.evaluate('Engine.session.id').pipe(Effect.flatMap(decodeId));
            const snapshots = path.join(folder, 'config', 'shell-snapshots');
            const hooks = path.join(folder, 'config', 'session-env', value);
            const resumed = path.join(path.dirname(hooks), 'resumed');
            const tomorrow = yield* Effect.map(DateTime.now, DateTime.add({ days: 1 }));
            const later = DateTime.toDate(tomorrow);
            yield* Effect.forEach([snapshots, hooks, resumed], (folderPath) => fs.makeDirectory(folderPath, { recursive: true }));
            yield* fs.writeFileString(path.join(resumed, '1-hook-1.sh'), 'shopt -s dotglob\nexport ORDER="$ORDER resumed"');
            yield* Effect.forEach(
                [
                    [path.join(snapshots, 'snapshot-bash-2.sh'), 'newest'],
                    [path.join(snapshots, 'snapshot-bash-9.sh'), 'older'],
                    [path.join(snapshots, 'snapshot-sh-9.sh'), 'foreign'],
                    [launch, 'launch'],
                    [path.join(hooks, '3-hook-10.sh'), 'tenth'],
                    [path.join(hooks, '3-hook-2.sh'), 'second'],
                ] as const,
                ([file, word]) => fs.writeFileString(file, `export ORDER="$ORDER ${word}"\n`),
            );
            yield* Effect.forEach(['snapshot-bash-2.sh', 'snapshot-sh-9.sh'], (name) => fs.utimes(path.join(snapshots, name), later, later));

            expect(yield* session.evaluate('Commands.run', 'printenv ORDER')).toStrictEqual({ value: { code: 0, stdout: ' newest launch second tenth\n' } });
            expect(yield* session.evaluate('Commands.spawnsOfSecond', 'true')).toStrictEqual({ value: 1 });
            expect(yield* session.evaluate('Commands.acrossHooks', 'printenv ORDER', path.basename(resumed), path.join(hooks, '3-hook-11.sh'), 'shopt -s dotglob', 'shopt -u dotglob\nexport ORDER="$ORDER last"')).toStrictEqual({
                value: [
                    { dotglob: false, stdout: ' newest launch second tenth\n' },
                    { dotglob: true, stdout: ' newest launch second tenth\n' },
                    { dotglob: false, stdout: ' newest launch second tenth last\n' },
                    { dotglob: true, stdout: ' newest launch resumed\n' },
                ],
            });
        }),
    );

    it.effect(
        'reads the files of a program a mod describes, and records those of a command that ran, none of one denied',
        Effect.fnUntraced(function* () {
            expect(yield* evaluate('Bash.analyze', 'paint --out /colors/new')).toMatchObject({ value: { changes: [{ path: '/colors/new', removed: false }] } });
            expect(yield* evaluate('Calls.bash', 'touch /colors/new; rm /colors/old', { result: {} })).toMatchObject({
                value: {
                    outcome: 'ended',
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
            expect(yield* evaluate('Calls.bash', 'touch /colors/denied', { deny: 'forbidden' })).toStrictEqual({ value: { outcome: 'refused', programs: [], changes: [], opaque: false } });
        }),
    );

    it.effect.each([
        { variables: ['OTHER=1'], missing: ['SHELL', 'HOME'] },
        { variables: ['HOME=/home', 'SHELL='], missing: ['SHELL'] },
        { variables: ['SHELL=/bin/sh'], missing: ['HOME'] },
    ])(
        'names $missing missing from an environment of $variables',
        Effect.fnUntraced(function* ({ variables, missing }) {
            expect(yield* evaluate('Commands.runIn', ...variables)).toStrictEqual({ failure: { _tag: 'Unconfigured', missing } });
        }),
    );

    it.effect(
        'keeps leading redirects before exec and hides the whole command when a word is secret',
        Effect.fnUntraced(function* () {
            const source = '2>trace curl --oauth2-bearer cobalt https://example.invalid';
            const line: unknown = expect.stringMatching(/(?:^|\n)2>trace exec curl --oauth2-bearer cobalt https:\/\/example\.invalid$/v);

            expect(yield* evaluate('Commands.argumentsOf', source, 'cobalt')).toStrictEqual({ value: { plain: ['-c', line], redacted: ['-c', { secret: line }] } });
        }),
    );

    it.effect(
        'fails a command whose child the host names no process id for, leaving no child behind',
        Effect.fnUntraced(function* () {
            const { value } = yield* evaluate('Commands.runUnnamed', 'sleep 30').pipe(Effect.flatMap(decodeFailed));

            expect(value.message).toContain('missing child process id');
            expect(yield* runsAfter(value.pid, '10 seconds')).toBe(false);
        }),
    );
});
