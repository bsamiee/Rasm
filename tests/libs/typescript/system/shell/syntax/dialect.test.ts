import { assert, describe, it, layer } from '@effect/vitest';
import { assertDefined, assertTrue, assertUndefined } from '@effect/vitest/utils';
import { Shell } from '@rasm/shell/shell';
import { Dialect } from '@rasm/shell/syntax/dialect';
import { Cause, Deferred, Effect, Exit, Fiber, FileSystem, Layer, Option, PlatformError, Ref, Sink, Stream, Struct } from 'effect';
import { ChildProcessSpawner } from 'effect/process';
import { TestClock } from 'effect/testing';
import { processor } from 'sh-syntax/sync';
import { InstalledDialects } from '#/installed-dialects';
import { RealShell } from '#/real-shell';

// --- [OPERATIONS] ----------------------------------------------------------------------

const makeHandle = (overrides: Partial<Parameters<typeof ChildProcessSpawner.makeHandle>[0]>) =>
    ChildProcessSpawner.makeHandle({
        pid: ChildProcessSpawner.ProcessId(1),
        exitCode: Effect.succeed(ChildProcessSpawner.ExitCode(0)),
        exitStatus: Effect.succeed({ _tag: 'Exited', code: ChildProcessSpawner.ExitCode(0) }),
        isRunning: Effect.succeed(false),
        kill: () => Effect.void,
        stdin: Sink.drain,
        stdout: Stream.empty,
        stderr: Stream.empty,
        all: Stream.empty,
        getInputFd: () => Sink.drain,
        getOutputFd: () => Stream.empty,
        unref: Effect.succeed(Effect.void),
        ...overrides,
    });

const makeProbeShell = (spawn: Parameters<typeof ChildProcessSpawner.make>[0]) => Shell.make({ processor }).pipe(Effect.provide(FileSystem.layerNoop({})), Effect.provideService(ChildProcessSpawner.ChildProcessSpawner, ChildProcessSpawner.make(spawn)));

const startupEnvironment = { zsh: (realShell: RealShell['Service'], lines: string) => Effect.map(realShell.writeZshenv(lines), (ZDOTDIR) => ({ ZDOTDIR })), bash: (realShell: RealShell['Service'], lines: string) => Effect.map(realShell.writeStartup(lines), (BASH_ENV) => ({ BASH_ENV })) } as const;

// --- [COMPOSITION] ---------------------------------------------------------------------

layer(Layer.effectContext(InstalledDialects.open), { excludeTestServices: true })('dialect probing', (suite) => {
    suite.effect.each([
        { shell: 'zsh', startup: String.raw`print -r -- '"'; printf '\0shell-probe\n\0'; setopt nonomatch`, option: 'nomatch', expected: false, source: 'rec zz*', args: ['zz*'] },
        { shell: 'zsh', startup: String.raw`print -r -- '"'; printf '\0shell-probe\n\0'; setopt nullglob`, option: 'nullglob', expected: true, source: 'rec zz*', args: [] },
        { shell: 'bash', startup: String.raw`printf 'noise\0shell-probe\n\0'; shopt -s nullglob`, option: 'nullglob', expected: true, source: 'rec zz*', args: [] },
    ] as const)(
        '$shell probes $option=$expected despite startup output and decoy sentinel',
        Effect.fnUntraced(function* ({ shell, startup, option, expected, source, args }) {
            const [realShell, { probe }] = yield* Effect.all([RealShell, InstalledDialects]);
            const environment = yield* startupEnvironment[shell](realShell, startup);
            const [dialect, ran] = yield* Effect.all([probe(shell, environment), realShell.runShell(shell, source, environment)]);
            assert.strictEqual(dialect.options[option], expected);
            assert.strictEqual(ran.exit, 0);
            assert.deepStrictEqual<readonly (readonly string[])[]>(ran.records.map(Struct.get('args')), [args]);
        }),
    );

    suite.effect.each([
        { name: 'zsh quoted alias', shell: 'zsh', startup: String.raw`alias quoted='it'\''s'`, alias: 'quoted', text: "it's", global: false, source: 'rec quoted', args: ['quoted'] },
        { name: 'zsh tabbed alias', shell: 'zsh', startup: String.raw`alias tabbed=$'rec \tt'`, alias: 'tabbed', text: 'rec \tt', global: false, source: 'tabbed', args: ['t'] },
        { name: 'zsh global alias', shell: 'zsh', startup: 'alias -g G=mid', alias: 'G', text: 'mid', global: true, source: 'rec a G', args: ['a', 'mid'] },
        { name: 'bash startup alias', shell: 'bash', startup: `shopt -s expand_aliases; alias q='rec "b c" d'`, alias: 'q', text: 'rec "b c" d', global: false, source: 'q', args: ['b c', 'd'] },
    ] as const)(
        'probes $name preserving its spelling against the real shell',
        Effect.fnUntraced(function* ({ shell, startup, alias, text, global, source, args }) {
            const [realShell, { probe }] = yield* Effect.all([RealShell, InstalledDialects]);
            const environment = yield* startupEnvironment[shell](realShell, startup);
            const [dialect, ran] = yield* Effect.all([probe(shell, environment), realShell.runShell(shell, source, environment)]);
            assert.deepStrictEqual(dialect.aliases.get(alias), { text, global });
            assert.strictEqual(ran.exit, 0);
            assert.deepStrictEqual<readonly (readonly string[])[]>(ran.records.map(Struct.get('args')), [args]);
        }),
    );

    suite.effect(
        'zsh probes suffix aliases that dispatch a filename to a command',
        Effect.fnUntraced(function* () {
            const [realShell, { probe }] = yield* Effect.all([RealShell, InstalledDialects]);
            const environment = { ZDOTDIR: yield* realShell.writeZshenv('alias -s txt=rec') };
            const [dialect, ran] = yield* Effect.all([probe('zsh', environment), realShell.runShell('zsh', 'x.txt', environment)]);
            assert.strictEqual(dialect.suffixes.get('txt'), 'rec');
            assert.strictEqual(ran.exit, 0);
            assert.deepStrictEqual(ran.records.map(Struct.get('args')), [['x.txt']]);
        }),
    );

    suite.effect(
        'dash probes aliases defined in an explicitly sourced startup file',
        Effect.fnUntraced(function* () {
            const [realShell, { probe }] = yield* Effect.all([RealShell, InstalledDialects]);
            const sourced = yield* realShell.writeStartup(`alias s='rec "s t"'`);
            const binary = yield* realShell.locate('dash');
            const [dialect, ran] = yield* Effect.all([probe('dash', {}, sourced), realShell.run([binary, '-c', '. "$1"\ns', binary, sourced])]);
            assert.deepStrictEqual(dialect.aliases.get('s'), { text: 'rec "s t"', global: false });
            assert.strictEqual(ran.exit, 0);
            assert.deepStrictEqual(ran.records.map(Struct.get('args')), [['s t']]);
        }),
    );
});

describe('dialect alias resolution and probe failures', () => {
    const base = Dialect.posix('sh', {});
    const aliased = new Dialect({
        ...base,
        aliases: new Map([
            ['ll', { text: 'ls -l', global: false }],
            ['G', { text: 'mid', global: true }],
        ]),
        suffixes: new Map([['txt', 'rec']]),
    });
    const disabled = new Dialect({ ...aliased, options: { ...aliased.options, aliases: false } });

    it.each([
        { name: 'regular alias at command position', dialect: aliased, word: 'll', command: true, expected: 'ls -l' },
        { name: 'global alias at argument position', dialect: aliased, word: 'G', command: false, expected: 'mid' },
        { name: 'suffix alias using final extension at command position', dialect: aliased, word: 'a.b.txt', command: true, expected: 'rec a.b.txt' },
    ])('resolves $name', ({ dialect, word, command, expected }) => {
        assert.deepStrictEqual(dialect.alias(word, command), Option.some(expected));
    });

    it.each([
        { name: 'regular alias outside command position', dialect: aliased, word: 'll', command: false },
        { name: 'suffix alias outside command position', dialect: aliased, word: 'a.txt', command: false },
        { name: 'word without extension', dialect: aliased, word: 'txt', command: true },
        { name: 'any alias when options.aliases is false', dialect: disabled, word: 'G', command: true },
    ])('returns none for $name', ({ dialect, word, command }) => {
        assert.deepStrictEqual(dialect.alias(word, command), Option.none());
    });

    it.effect(
        'fails a hung dialect probe at its exact deadline',
        Effect.fnUntraced(function* () {
            const started = yield* Deferred.make<void>();
            const shell = yield* makeProbeShell(() => Effect.succeed(makeHandle({ exitCode: Effect.never, exitStatus: Deferred.succeed(started, undefined).pipe(Effect.andThen(Effect.never)), isRunning: Effect.succeed(true) })));
            const fiber = yield* shell.dialect({ shell: 'probe-shell', environment: {}, timeout: '10 millis' }).pipe(Effect.flip, Effect.forkChild);
            yield* Deferred.await(started);
            yield* TestClock.adjust('9 millis');
            assertUndefined(fiber.pollUnsafe());
            yield* TestClock.adjust('1 millis');
            assertDefined(fiber.pollUnsafe());
            const error = yield* Fiber.join(fiber);
            assert.deepStrictEqual(error.reason, { _tag: 'Host' });
            assert.strictEqual(error.subject, 'probe-shell');
            assertTrue(Cause.isTimeoutError(error.cause));
        }),
    );

    it.effect(
        'interrupts a running dialect probe cleanly and releases its process scope',
        Effect.fnUntraced(function* () {
            const started = yield* Deferred.make<void>();
            const released = yield* Ref.make(false);
            const shell = yield* makeProbeShell(() => Effect.acquireRelease(Effect.succeed(makeHandle({ exitCode: Effect.never, exitStatus: Deferred.succeed(started, undefined).pipe(Effect.andThen(Effect.never)), isRunning: Effect.succeed(true) })), () => Ref.set(released, true)));
            const fiber = yield* Effect.forkChild(shell.dialect({ shell: 'probe-shell', environment: {} }));
            yield* Deferred.await(started);
            yield* Fiber.interrupt(fiber);
            const exit = yield* Fiber.await(fiber);
            assertTrue(Exit.isFailure(exit) && Cause.hasInterruptsOnly(exit.cause));
            assertTrue(yield* Ref.get(released));
        }),
    );

    it.effect.each([
        { name: 'missing shell binary', spawn: () => PlatformError.systemError({ _tag: 'NotFound', module: 'ChildProcess', method: 'spawn' }) },
        { name: 'non-zero shell exit', spawn: () => Effect.succeed(makeHandle({ exitCode: Effect.succeed(ChildProcessSpawner.ExitCode(1)), exitStatus: Effect.succeed({ _tag: 'Exited', code: ChildProcessSpawner.ExitCode(1) }) })) },
        { name: 'zero exit missing probe sentinel', spawn: () => Effect.succeed(makeHandle({ stdout: Stream.encodeText(Stream.make('unexpected output\n')) })) },
    ])(
        'reports Host ShellError on $name',
        Effect.fnUntraced(function* ({ spawn }) {
            const shell = yield* makeProbeShell(spawn);
            const error = yield* Effect.flip(shell.dialect({ shell: 'broken-shell', environment: {} }));
            assert.deepStrictEqual(error.reason, { _tag: 'Host' });
            assert.strictEqual(error.subject, 'broken-shell');
        }),
    );
});
