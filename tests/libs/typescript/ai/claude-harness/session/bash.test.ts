import { assert, describe, expect, it } from '@effect/vitest';
import { makePlatform } from '@rasm/claude-harness/host/platform';
import { Bash } from '@rasm/claude-harness/session/bash';
import { Engine } from '@rasm/claude-harness/session/engine';
import { Shell } from '@rasm/shell/shell';
import { Dialect } from '@rasm/shell/syntax/dialect';
import { Array, Effect, Match, MutableRef, Option, Redacted } from 'effect';
import { processor } from 'sh-syntax/sync';
import { FakeEngine } from '#/fake-engine';

// --- [CONSTANTS] -----------------------------------------------------------------------

const DIALECT = Dialect.posix('/bin/sh', {});

// --- [OPERATIONS] ----------------------------------------------------------------------

const sessionOf = Effect.fnUntraced(function* ({
    variables = 'HOME=/sample\0SHELL=/bin/sh\0',
    pid = 7,
    probe = () => Effect.succeed(DIALECT),
    fs,
    signal,
}: { readonly variables?: string; readonly pid?: number; readonly probe?: Shell['Service']['dialect'] } & Pick<NonNullable<Parameters<typeof FakeEngine.make>[0]>, 'fs'> & Pick<NonNullable<NonNullable<Parameters<typeof FakeEngine.make>[0]>['process']>, 'signal'> = {}) {
    const { opened, noun } = FakeEngine.children((argv) =>
        Match.value(argv).pipe(
            Match.when(Array.contains('carapace'), () => new Error('process.open carapace failed to start: ENOENT')),
            Match.when(Array.contains('-0'), () => ({ stdout: variables })),
            Match.orElse(() => ({ pid })),
        ),
    );
    const host = FakeEngine.make({
        process: { ...noun, hookEnv: () => Promise.resolve({ CLAUDE_PLUGIN_DATA: '/sample/data', CLAUDE_PID: '12' }), ...(signal !== undefined && { signal }) },
        session: { id: () => Promise.resolve('sample-session'), cwd: () => Promise.resolve('/sample') },
        fs: { list: () => Promise.resolve([]), stat: () => Promise.reject(new Error('stat failed: ENOENT')), ...fs },
    });
    return yield* Effect.gen(function* () {
        const shell = yield* Shell.make({ processor });
        const { service } = yield* FakeEngine.engine(host);
        const bash = yield* Bash.make({ read: shell.read, dialect: probe }).pipe(Effect.provideService(Engine, service));
        return { opened, shell, context: yield* bash.shell(Option.none()) };
    }).pipe(Effect.provide(makePlatform(host)));
});

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('Bash session', () => {
    it.effect.each(['echo blue; echo green', 'echo blue | cat', 'COLOR=blue echo green', 'echo blue &'])('rejects a non-simple command without opening a child: %s', (source) =>
        Effect.gen(function* () {
            const { context, opened } = yield* sessionOf();
            const script = yield* context.read(source);

            expect(yield* Effect.flip(context.exec(script))).toMatchObject({ reason: { _tag: 'BadArgument' } });
            expect(MutableRef.get(opened).map(({ argv }) => argv)).toStrictEqual([['env', '-0']]);
        }),
    );

    it.effect.each([
        { variables: 'OTHER=1\0', missing: ['SHELL', 'HOME'] },
        { variables: 'HOME=/sample\0SHELL=\0', missing: ['SHELL'] },
        { variables: 'SHELL=/bin/sh\0', missing: ['HOME'] },
    ])('refuses an environment without $missing', ({ variables, missing }) =>
        Effect.gen(function* () {
            expect(yield* Effect.flip(sessionOf({ variables }))).toMatchObject({ reason: { _tag: 'Unconfigured', missing } });
        }),
    );

    it.effect('prefers the shell and config folder Claude Code names over SHELL and HOME', () =>
        Effect.gen(function* () {
            const listed = MutableRef.make<readonly string[]>([]);
            const probed = MutableRef.make<readonly string[]>([]);
            const { context } = yield* sessionOf({
                variables: 'HOME=/sample\0SHELL=/bin/sh\0CLAUDE_CODE_SHELL=/bin/zsh\0CLAUDE_CONFIG_DIR=/custom/cfg\0',
                probe: ({ shell }) =>
                    Effect.sync(() => {
                        MutableRef.update(probed, Array.append(shell));
                        return DIALECT;
                    }),
                fs: {
                    list: (folder = '') => {
                        MutableRef.update(listed, Array.append(folder));
                        return Promise.resolve([]);
                    },
                },
            });
            yield* context.environment;

            expect(MutableRef.get(probed)).toStrictEqual(['/bin/zsh']);
            expect(new Set(MutableRef.get(listed))).toStrictEqual(new Set(['/custom/cfg/shell-snapshots', '/custom/cfg/session-env/sample-session']));
        }),
    );

    it.effect('sources the newest shell snapshot, the launch file, then hooks by number, and probes once while none changes', () =>
        Effect.gen(function* () {
            const written = MutableRef.make<readonly { readonly path: string; readonly text: string }[]>([]);
            const probed = MutableRef.make<readonly (string | undefined)[]>([]);
            const home = '/sample/.claude';
            const files = new Map<string, number>([
                [`${home}/shell-snapshots/snapshot-sh-first`, 20],
                [`${home}/shell-snapshots/snapshot-sh-last`, 80],
                ['/sample/launch.sh', 1],
                [`${home}/session-env/sample-session/3-hook-10.sh`, 40],
                [`${home}/session-env/sample-session/3-hook-2.sh`, 60],
            ]);
            const { context } = yield* sessionOf({
                variables: 'HOME=/sample\0SHELL=/bin/sh\0CLAUDE_ENV_FILE=/sample/launch.sh\0',
                probe: ({ source }) =>
                    Effect.sync(() => {
                        MutableRef.update(probed, Array.append(source));
                        return DIALECT;
                    }),
                fs: {
                    stat: (file) => {
                        const mtimeMs = files.get(file);
                        return mtimeMs === undefined ? Promise.reject(new Error('stat failed: ENOENT')) : Promise.resolve({ kind: 'file', isLink: false, size: 1, mtimeMs });
                    },
                    list: (folder = '') => Promise.resolve([...files.entries()].flatMap(([file, mtimeMs]) => (file.slice(0, file.lastIndexOf('/')) === folder ? [{ name: file.slice(file.lastIndexOf('/') + 1), kind: 'file' as const, isLink: false, size: 1, mtimeMs }] : []))),
                    write: (path, text, options) => {
                        assert(typeof text === 'string');
                        MutableRef.update(written, Array.append({ path, text }));
                        return Promise.resolve(options === undefined ? undefined : { isSet: true, version: 1 });
                    },
                },
            });

            expect((yield* context.environment).cwd).toBe('/sample');

            yield* context.environment;

            expect(MutableRef.get(written).map(({ text }) => text.split('\n'))).toStrictEqual([[`. ${home}/shell-snapshots/snapshot-sh-last`, '. /sample/launch.sh', `. ${home}/session-env/sample-session/3-hook-2.sh`, `. ${home}/session-env/sample-session/3-hook-10.sh`]]);
            expect(MutableRef.get(probed)).toStrictEqual(MutableRef.get(written).map(({ path }) => path));
        }),
    );

    it.effect('hands a simple command to the shell, hidden whole where a word of it is secret', () =>
        Effect.gen(function* () {
            const { context, shell } = yield* sessionOf();
            const shown = yield* Effect.flatMap(context.read('echo hello'), context.command);
            const hidden = yield* Effect.flatMap(shell.script(DIALECT)`curl --oauth2-bearer ${Redacted.make('cobalt')} https://example.invalid`, context.command);

            expect(shown).toMatchObject({ command: '/bin/sh', args: ['-c', 'exec -- echo hello'], options: { cwd: '/sample', extendEnv: false } });
            expect(hidden.args.map((word) => (Redacted.isRedacted(word) ? ['hidden', Redacted.value(word)] : word))).toStrictEqual(['-c', ['hidden', expect.stringMatching(/^exec -- curl .*cobalt/v)]]);
        }),
    );

    it.effect('kills a child opened without a process id, and fails', () =>
        Effect.gen(function* () {
            const signals = MutableRef.make<readonly string[]>([]);
            const { context } = yield* sessionOf({
                pid: 0,
                signal: ({ signal }) => {
                    MutableRef.update(signals, Array.append(signal));
                    return Promise.resolve();
                },
            });
            const failed = yield* context.read('echo hello').pipe(Effect.flatMap(context.exec), Effect.flip);

            expect(failed).toMatchObject({ reason: { _tag: 'Unknown', description: 'missing child process id' } });
            expect(MutableRef.get(signals)).toStrictEqual(['SIGKILL']);
        }),
    );
});
