import { assert, describe, it, layer } from '@effect/vitest';
import { assertDefined, assertTrue, assertUndefined } from '@effect/vitest/utils';
import { Shell } from '@rasm/shell/shell';
import { Dialect } from '@rasm/shell/syntax/dialect';
import { Array, Deferred, Effect, Fiber, FileSystem, Formatter, Option, Ref, Sink, Stream, Struct } from 'effect';
import { ChildProcessSpawner } from 'effect/process';
import { Assert, TestClock } from 'effect/testing';
import { processor } from 'sh-syntax/sync';
import { InstalledDialects } from '#/installed-dialects';
import { InstalledShell } from '#/installed-shell';

// --- [FIXTURES] ------------------------------------------------------------------------

const hang = Effect.gen(function* () {
    const [started, released] = yield* Effect.all([Deferred.make<void>(), Ref.make(false)]);
    const handle = ChildProcessSpawner.makeHandle({
        pid: ChildProcessSpawner.ProcessId(1),
        exitCode: Effect.never,
        exitStatus: started.pipe(Deferred.succeed<void>(undefined), Effect.andThen(Effect.never)),
        isRunning: Effect.succeed(true),
        kill: () => Effect.void,
        stdin: Sink.drain,
        stdout: Stream.empty,
        stderr: Stream.empty,
        all: Stream.empty,
        getInputFd: () => Sink.drain,
        getOutputFd: () => Stream.empty,
        unref: Effect.succeed(Effect.void),
    });
    const spawner = ChildProcessSpawner.make(() => Effect.acquireRelease(Effect.succeed(handle), () => Ref.set(released, true)));
    const shell = yield* Shell.make({ processor }).pipe(Effect.provide(FileSystem.layerNoop({})), Effect.provideService(ChildProcessSpawner.ChildProcessSpawner, spawner));
    const fiber = yield* Effect.forkChild(shell.dialect({ binary: 'hung', environment: {}, timeout: '10 millis' }));
    yield* Deferred.await(started);
    return { fiber, released: Ref.get(released) };
});

// --- [TESTS] ---------------------------------------------------------------------------

layer(InstalledDialects.layer, { excludeTestServices: true })('installed dialects', (suite) => {
    suite.effect.each<{ readonly shell: string; readonly startup: string; readonly probed: (dialect: Dialect) => unknown; readonly expected: unknown; readonly source: string; readonly args: readonly string[] }>([
        { shell: 'zsh', startup: String.raw`print -r -- '"'; printf '\0shell-probe\n\0'; setopt nonomatch`, probed: ({ options }) => options.nomatch, expected: false, source: 'rec zz*', args: ['zz*'] },
        { shell: 'zsh', startup: String.raw`print -r -- '"'; printf '\0shell-probe\n\0'; setopt nullglob`, probed: ({ options }) => options.nullglob, expected: true, source: 'rec zz*', args: [] },
        { shell: 'bash', startup: String.raw`printf 'noise\0shell-probe\n\0'; shopt -s nullglob`, probed: ({ options }) => options.nullglob, expected: true, source: 'rec zz*', args: [] },
        { shell: 'zsh', startup: String.raw`alias quoted='it'\''s'`, probed: ({ aliases }) => aliases.get('quoted'), expected: { text: "it's", global: false }, source: 'rec quoted', args: ['quoted'] },
        { shell: 'zsh', startup: String.raw`alias tabbed=$'rec \tt'`, probed: ({ aliases }) => aliases.get('tabbed'), expected: { text: 'rec \tt', global: false }, source: 'tabbed', args: ['t'] },
        { shell: 'zsh', startup: 'alias -g G=mid', probed: ({ aliases }) => aliases.get('G'), expected: { text: 'mid', global: true }, source: 'rec a G', args: ['a', 'mid'] },
        { shell: 'zsh', startup: 'alias -s txt=rec', probed: ({ suffixes }) => suffixes.get('txt'), expected: 'rec', source: 'x.txt', args: ['x.txt'] },
        { shell: 'bash', startup: ':', probed: ({ variables }) => variables.get('VITEST'), expected: undefined, source: 'rec "${VITEST-unset}"', args: ['unset'] },
        { shell: 'bash', startup: `shopt -s expand_aliases; alias q='rec "b c" d'`, probed: ({ aliases }) => aliases.get('q'), expected: { text: 'rec "b c" d', global: false }, source: 'q', args: ['b c', 'd'] },
    ])(
        '$shell probes $expected after $startup, and runs $source with $args',
        Effect.fnUntraced(function* ({ shell, startup, probed, expected, source, args }) {
            const [installedShell, { start }] = yield* Effect.all([InstalledShell, InstalledDialects]);
            const { dialect, environment } = yield* start(shell, { startup });
            const ran = yield* installedShell.runShell(shell, source, environment);
            assert.deepStrictEqual([probed(dialect), ran.exit, ran.records.map(Struct.get('args'))], [expected, 0, [args]]);
        }),
    );

    suite.effect(
        'dash probes aliases defined in an explicitly sourced startup file',
        Effect.fnUntraced(function* () {
            const [installedShell, { start }] = yield* Effect.all([InstalledShell, InstalledDialects]);
            const source = yield* installedShell.write('sourced', `alias s='rec "s t"'`);
            const { dialect } = yield* start('dash', { sourced: source });
            const ran = yield* installedShell.run([dialect.binary, '-c', '. "$1"\ns', dialect.binary, source]);
            assert.deepStrictEqual([dialect.aliases.get('s'), ran.exit, ran.records.map(Struct.get('args'))], [{ text: 'rec "s t"', global: false }, 0, [['s t']]]);
        }),
    );

    suite.effect.each([
        { speaks: 'bash', program: 'bash' },
        { speaks: 'sh', program: 'dash' },
        { speaks: 'zsh', program: 'zsh' },
    ] as const)(
        'foresees the calls of $program from its environment, without starting it',
        Effect.fnUntraced(function* ({ speaks, program }) {
            const [shell, installedShell] = yield* Effect.all([Shell, InstalledShell]);
            const given = { APP: '/srv/app', HOME: '/' };
            const dialect = Dialect.of(speaks, { binary: yield* installedShell.locate(program), environment: { ...installedShell.environment, ...given } });
            const script = yield* shell.parse('rec "$APP/cache" ~ "<$MISSING>"; cd dir && rec "$PWD"; cd ~; set -- a "b c"; for x; do rec "$x"; done; for x in; do rec none; done; for x in 1 2; do rec same; done; exit 0; rec never', { dialect, cwd: installedShell.workspace });
            const [calls, ran] = yield* Effect.all([script.invocations, installedShell.run(script.argv(), given, installedShell.workspace)]);
            assert.deepStrictEqual(
                calls.flatMap(({ program: { _tag }, args }) => (_tag === 'External' ? [args] : [])),
                Array.dedupe(ran.records.map(({ args }) => Option.some(args))),
            );
        }),
    );

    suite.effect.each([
        { speaks: 'bats', refusal: 'Syntax', others: ['bash', 'mksh', 'sh', 'zsh'], source: '@test "adds" { rec a; }\n@test "drops" { rec b; }', args: [['a'], ['b']] },
        { speaks: 'mksh', refusal: 'Dialect', others: ['bash', 'bats', 'sh', 'zsh'], source: 'x=a; : "${%x}"; rec "$x"', args: [['a']] },
    ] as const)(
        'reads the commands of $speaks that no other dialect takes',
        Effect.fnUntraced(function* ({ speaks, others, refusal, source, args }) {
            const { parse } = yield* Shell;
            const calls = yield* Effect.flatMap(parse(source, { dialect: Dialect.of(speaks) }), Struct.get('invocations'));
            const refusals = yield* Effect.forEach(others, (other) => Effect.flip(parse(source, { dialect: Dialect.of(other) })));
            assert.deepStrictEqual(
                calls.flatMap((call) => (call.program._tag === 'External' ? [call.args] : [])),
                args.map((each) => Option.some([...each])),
            );
            assert.deepStrictEqual(
                refusals.map(({ reason }) => reason._tag),
                others.map(() => refusal),
            );
        }),
    );

    suite.effect.each(['missing', 'false', 'true'])(
        'fails naming the program when %s answers no probe',
        Effect.fnUntraced(function* (program) {
            const [shell, installedShell] = yield* Effect.all([Shell, InstalledShell]);
            const binary = yield* Effect.orElseSucceed(installedShell.locate(program), () => program);
            const { reason, subject } = yield* Effect.flip(shell.dialect({ binary, environment: {} }));
            assert.deepStrictEqual([reason, subject], [{ _tag: 'Unavailable' }, binary]);
        }),
    );
});

describe('dialect', () => {
    const aliases = new Map([
        ['ll', { text: 'ls -l', global: false }],
        ['G', { text: 'mid', global: true }],
    ]);
    const base = Dialect.of('sh', { environment: {} });

    it.each([
        { word: 'll', command: true, enabled: true, expected: Option.some('ls -l') },
        { word: 'll', command: false, enabled: true, expected: Option.none() },
        { word: 'G', command: false, enabled: true, expected: Option.some('mid') },
        { word: 'G', command: true, enabled: false, expected: Option.none() },
        { word: 'a.b.txt', command: true, enabled: true, expected: Option.some('rec a.b.txt') },
        { word: 'a.txt', command: false, enabled: true, expected: Option.none() },
        { word: 'txt', command: true, enabled: true, expected: Option.none() },
    ])('resolves $word as $expected with command=$command and aliases=$enabled', ({ word, command, enabled, expected }) => {
        const dialect = new Dialect({ ...base, settings: new Map([['posix', enabled]]), aliases, suffixes: new Map([['txt', 'rec']]) });
        assert.deepStrictEqual(dialect.alias(word, command), expected);
    });

    it.effect(
        'fails a hung probe at its exact deadline, releasing its process',
        Effect.fnUntraced(function* () {
            const { fiber, released } = yield* hang;
            yield* TestClock.adjust('9 millis');
            assertUndefined(fiber.pollUnsafe());
            yield* TestClock.adjust('1 millis');
            assertDefined(fiber.pollUnsafe());
            const { reason, subject, cause } = yield* fiber.pipe(Fiber.join, Effect.flip);
            assert.deepStrictEqual([reason, subject, yield* released], [{ _tag: 'Unavailable' }, 'hung', true]);
            assert.include(Formatter.format(cause), 'timed out after 10ms');
        }),
    );

    it.effect(
        'stays interrupted when its probe is, releasing its process',
        Effect.fnUntraced(function* () {
            const { fiber, released } = yield* hang;
            yield* Fiber.interrupt(fiber);
            const exit = yield* Fiber.await(fiber);
            Assert.hasInterruptsOnly(exit);
            assertTrue(yield* released);
        }),
    );
});
