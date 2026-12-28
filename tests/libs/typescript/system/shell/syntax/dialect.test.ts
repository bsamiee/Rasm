import { assert, layer } from '@effect/vitest';
import { Shell } from '@rasm/shell/shell';
import { Dialect } from '@rasm/shell/syntax/dialect';
import { Array, type Duration, Effect, Fiber, FileSystem, Formatter, Option, Schedule, Struct } from 'effect';
import { Assert } from 'effect/testing';
import { InstalledDialects } from '#/installed-dialects';

// --- [FIXTURES] ------------------------------------------------------------------------

const hang = Effect.fnUntraced(function* (timeout: Duration.Input) {
    const [{ shell, installedShell }, fs] = yield* Effect.all([InstalledDialects, FileSystem.FileSystem]);
    const [binary, sleep, file] = yield* Effect.all([installedShell.locate('bash'), installedShell.locate('sleep'), installedShell.write('pid', '')]);
    const startupFile = yield* installedShell.write('startup', `echo "$$" > "$PID_FILE"; exec ${sleep} 60`);
    const fiber = yield* Effect.forkChild(shell.probeDialect({ binary, environment: { PID_FILE: file }, startupFile, timeout }));
    const pid = yield* fs.readFileString(file).pipe(
        Effect.filterOrFail((text) => text !== ''),
        Effect.retry(Schedule.spaced('5 millis')),
    );
    return { fiber, isAlive: Effect.map(installedShell.run([binary, '-c', `kill -0 ${pid}`]), ({ exit }) => exit === 0) };
});

// --- [TESTS] ---------------------------------------------------------------------------

layer(InstalledDialects.layer, { excludeTestServices: true })('installed dialects', (suite) => {
    // --- [STARTUP]

    suite.effect.each<{ readonly shell: string; readonly startup: string; readonly probed: (dialect: Dialect) => unknown; readonly expected: unknown; readonly source: string; readonly args: readonly string[] }>([
        { shell: 'zsh', startup: String.raw`print -r -- '"'; printf '\0shell-probe\n\0'; setopt nonomatch`, probed: ({ options }) => options.nomatch, expected: false, source: 'rec zz*', args: ['zz*'] },
        { shell: 'zsh', startup: String.raw`print -r -- '"'; printf '\0shell-probe\n\0'; setopt nullglob`, probed: ({ options }) => options.nullglob, expected: true, source: 'rec zz*', args: [] },
        { shell: 'bash', startup: String.raw`printf 'noise\0shell-probe\n\0'; set -- replacement; set -u; shopt -s nullglob`, probed: ({ options }) => options.nullglob, expected: true, source: 'rec zz*', args: [] },
        { shell: 'zsh', startup: String.raw`alias quoted='it'\''s'`, probed: ({ aliases }) => aliases.get('quoted'), expected: { text: "it's", global: false }, source: 'rec quoted', args: ['quoted'] },
        { shell: 'zsh', startup: String.raw`alias tabbed=$'rec \tt'`, probed: ({ aliases }) => aliases.get('tabbed'), expected: { text: 'rec \tt', global: false }, source: 'tabbed', args: ['t'] },
        ...(['bash', 'zsh'] as const).map((shell) => ({
            shell,
            startup: 'typeset -i n=3; typeset -r r=1; export e=2',
            probed: ({ variables }: Dialect) => [...'nre'].map((name) => [...(variables.get(name)?.attributes ?? [])].filter((attribute) => attribute !== 'scalar')),
            expected: [['integer'], ['readonly'], ['export']],
            source: 'n=1+1; rec "$n"',
            args: ['2'],
        })),
        { shell: 'bash', startup: ':', probed: ({ variables }) => variables.get('VITEST'), expected: undefined, source: 'rec "${VITEST-unset}"', args: ['unset'] },
        { shell: 'bash', startup: `shopt -s expand_aliases; alias q='rec "b c" d'`, probed: ({ aliases }) => aliases.get('q'), expected: { text: 'rec "b c" d', global: false }, source: 'q', args: ['b c', 'd'] },
    ])(
        '$shell probes $expected after $startup, and runs $source with $args',
        Effect.fnUntraced(function* ({ shell, startup, probed, expected, source, args }) {
            const { installedShell, start } = yield* InstalledDialects;
            const { dialect, environment } = yield* start(shell, { startup });
            const run = yield* installedShell.runShell(shell, source, environment);
            assert.deepStrictEqual([probed(dialect), run.exit, run.records.map(Struct.get('args'))], [expected, 0, [args]]);
        }),
    );

    suite.effect.each([
        { startup: '', expected: [['-l', 'head'], ['ll', 'mid', 'a.txt'], ['a.b.txt'], ['no-suffix']] },
        { startup: '; unsetopt aliases', expected: [['ll', 'G', 'a.txt'], ['no-suffix']] },
    ])(
        'honors command, global, and suffix aliases in zsh with startup suffix $startup',
        Effect.fnUntraced(function* ({ startup, expected }) {
            const { shell, installedShell, start } = yield* InstalledDialects;
            const { dialect, environment } = yield* start('zsh', { startup: `alias ll='rec -l'; alias -g G=mid; alias -s txt=rec${startup}` });
            const source = 'll head\nrec ll G a.txt\na.b.txt\ntxt || rec no-suffix';
            const [calls, { exit, records }] = yield* Effect.all([Effect.flatMap(shell.parse(source, { dialect }), Struct.get('invocations')), installedShell.runShell('zsh', source, environment)]);
            assert.deepStrictEqual([exit, records.map(Struct.get('args'))], [0, expected]);
            assert.deepStrictEqual(calls.filter((call) => call.runs('rec')).map(Struct.get('args')), expected.map(Option.some));
        }),
    );

    suite.effect(
        'dash probes aliases defined in an explicitly sourced startup file',
        Effect.fnUntraced(function* () {
            const { installedShell, start } = yield* InstalledDialects;
            const source = yield* installedShell.write('sourced', `alias s='rec "s t"'`);
            const { dialect } = yield* start('dash', { sourced: source });
            const run = yield* installedShell.run([dialect.binary, '-c', '. "$1"\ns', dialect.binary, source]);
            assert.deepStrictEqual([dialect.aliases.get('s'), run.exit, run.records.map(Struct.get('args'))], [{ text: 'rec "s t"', global: false }, 0, [['s t']]]);
        }),
    );

    // --- [LANGUAGES]

    suite.effect.each(['bash', 'dash', 'zsh'] as const)(
        'predicts the calls of %s from its environment without probing it',
        Effect.fnUntraced(function* (program) {
            const { shell, installedShell } = yield* InstalledDialects;
            const variables = { APP: '/srv/app', HOME: '/' };
            const dialect = Dialect.of(program === 'dash' ? 'sh' : program, { binary: yield* installedShell.locate(program), environment: { ...installedShell.environment, ...variables } });
            const script = yield* shell.parse('rec "$APP/cache" ~ "<$MISSING>"; cd dir && rec "$PWD"; cd ~; set -- a "b c"; for x; do rec "$x"; done; for x in; do rec none; done; for x in 1 2; do rec same; done; exit 0; rec never', { dialect, cwd: installedShell.workspace });
            const [calls, run] = yield* Effect.all([script.invocations, installedShell.run(script.argv(), variables, installedShell.workspace)]);
            const external = calls.flatMap(({ program: { _tag }, args }) => (_tag === 'External' ? [args] : []));
            assert.deepStrictEqual(external, Array.dedupe(run.records.map(({ args }) => Option.some(args))));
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
            const external = calls.flatMap((call) => (call.program._tag === 'External' ? [call.args] : []));
            assert.deepStrictEqual(
                external,
                args.map((each) => Option.some([...each])),
            );
            assert.deepStrictEqual(
                refusals.map(({ reason }) => reason._tag),
                others.map(() => refusal),
            );
        }),
    );

    // --- [FAILURES]

    suite.effect.each(['missing', 'false', 'true'])(
        'fails naming the program when %s answers no probe',
        Effect.fnUntraced(function* (program) {
            const { shell, installedShell } = yield* InstalledDialects;
            const binary = yield* Effect.orElseSucceed(installedShell.locate(program), () => program);
            const { reason, subject } = yield* Effect.flip(shell.probeDialect({ binary, environment: {} }));
            assert.deepStrictEqual([reason, subject], [{ _tag: 'Unavailable' }, binary]);
        }),
    );

    suite.effect(
        'fails a hung probe at its deadline, ending its process',
        Effect.fnUntraced(function* () {
            const { fiber, isAlive } = yield* hang('400 millis');
            const before = yield* isAlive;
            const { reason, cause } = yield* fiber.pipe(Fiber.join, Effect.flip);
            assert.deepStrictEqual([reason, before, yield* isAlive], [{ _tag: 'Unavailable' }, true, false]);
            assert.include(Formatter.format(cause), 'timed out after 400ms');
        }),
    );

    suite.effect(
        'stays interrupted when its probe is, ending its process',
        Effect.fnUntraced(function* () {
            const { fiber, isAlive } = yield* hang('1 minute');
            const before = yield* isAlive;
            yield* Fiber.interrupt(fiber);
            Assert.hasInterruptsOnly(yield* Fiber.await(fiber));
            assert.deepStrictEqual([before, yield* isAlive], [true, false]);
        }),
    );
});
