import { assert, it } from '@effect/vitest';
import { ShellError } from '@rasm/shell/errors';
import { Shell } from '@rasm/shell/shell';
import { Array, Cause, Deferred, Effect, ErrorReporter, Fiber, FileSystem, Option, Path, Result, Schema, Sink, Stream, Struct } from 'effect';
import { ChildProcess, ChildProcessSpawner } from 'effect/process';
import { TestClock } from 'effect/testing';
import { processor } from 'sh-syntax/sync';
import { Dialects } from '#/dialects';
import { Oracle } from '#/oracle';

// --- [MODELS] --------------------------------------------------------------------------

const Hosted = Schema.fromJsonString(Schema.Struct({ reached: Schema.Array(Schema.String), left: Schema.Array(Schema.String), syntax: Schema.Unknown }));

// --- [COMPOSITION] ---------------------------------------------------------------------

it.layer(Dialects.layer, { excludeTestServices: true })('syntax', (suite) => {
    suite.effect.each([
        { binary: 'dash', source: '[[ -n x ]]' },
        { binary: '/bin/sh', source: '[[ -n x ]]' },
        { binary: 'bash', source: `: \${(f)x}` },
        { binary: 'zsh', source: `: \${(f)x}` },
    ] as const)(
        '$binary reads $source exactly when the shell accepts that dialect',
        Effect.fnUntraced(function* ({ binary, source }) {
            const [shell, oracle, { named }] = yield* Effect.all([Shell, Oracle, Dialects]);
            const [read, ran] = yield* Effect.all([Effect.result(shell.read(source, { dialect: named[binary] })), oracle.shell(binary, source)]);
            assert.strictEqual(Result.match(read, { onSuccess: () => 'read', onFailure: ({ reason }) => reason._tag }), ran.exit === 0 ? 'read' : 'Dialect');
        }),
    );

    suite.effect.each(
        Array.cartesianWith(
            Struct.keys(Oracle.charsets),
            [
                { source: 'echo "𝄞" "open', completion: '"', reason: { _tag: 'Syntax', offset: Option.some(10), incomplete: true } },
                { source: 'echo )', completion: '', reason: { _tag: 'Syntax', offset: Option.some(5), incomplete: false } },
            ] as const,
            (charset, row) => ({ charset, ...row }),
        ),
    )(
        '$charset: reports a UTF-16 syntax offset and completeness for $source',
        Effect.fnUntraced(function* ({ charset, source, completion, reason }) {
            const [shell, oracle, { localized }] = yield* Effect.all([Shell, Oracle, Dialects]);
            const [error, refused, completed] = yield* Effect.all([Effect.flip(shell.read(source, { dialect: localized[charset].bash })), oracle.shell('bash', source, Oracle.charsets[charset]), oracle.shell('bash', `${source}${completion}`, Oracle.charsets[charset])]);
            assert.deepStrictEqual(error.reason, reason);
            assert.notStrictEqual(refused.exit, 0);
            assert.strictEqual(completed.exit === 0, reason.incomplete);
        }),
    );

    suite.effect.each([
        { startup: 'setopt nonomatch', option: 'nomatch', expected: false, source: 'rec zz*', args: ['zz*'] },
        { startup: 'setopt nullglob', option: 'nullglob', expected: true, source: 'rec zz*', args: [] },
    ] as const)(
        'zsh probes $option=$expected despite startup output',
        Effect.fnUntraced(function* ({ startup, option, expected, source, args }) {
            const [oracle, { probed }] = yield* Effect.all([Oracle, Dialects]);
            const home = yield* oracle.zshenv(String.raw`print -r -- '"'; printf '\0shell-probe'; ${startup}`);
            const environment = { ZDOTDIR: home };
            const [dialect, ran] = yield* Effect.all([probed('zsh', environment), oracle.shell('zsh', source, environment)]);
            assert.strictEqual(dialect.options[option], expected);
            assert.strictEqual(ran.exit, 0);
            assert.deepStrictEqual(ran.records.map(Struct.get('args')), [args]);
        }),
    );

    suite.effect.each([
        { name: 'command', startup: "alias ll='rec -l'", alias: 'll', text: 'rec -l', global: false, source: 'll', args: ['-l'] },
        { name: 'quoted', startup: String.raw`alias quoted='it'\''s'`, alias: 'quoted', text: "it's", global: false, source: 'rec quoted', args: ['quoted'] },
        { name: 'tabbed', startup: String.raw`alias tabbed=$'rec \tt'`, alias: 'tabbed', text: 'rec \tt', global: false, source: 'tabbed', args: ['t'] },
        { name: 'global', startup: 'alias -g G=mid', alias: 'G', text: 'mid', global: true, source: 'rec a G', args: ['a', 'mid'] },
    ])(
        'zsh probes the $name alias and preserves its spelling',
        Effect.fnUntraced(function* ({ startup, alias, text, global, source, args }) {
            const [oracle, { probed }] = yield* Effect.all([Oracle, Dialects]);
            const home = yield* oracle.zshenv(startup);
            const environment = { ZDOTDIR: home };
            const [dialect, ran] = yield* Effect.all([probed('zsh', environment), oracle.shell('zsh', source, environment)]);
            assert.deepStrictEqual(dialect.aliases.get(alias), { text, global });
            assert.strictEqual(ran.exit, 0);
            assert.deepStrictEqual(ran.records.map(Struct.get('args')), [args]);
        }),
    );

    suite.effect(
        'zsh probes suffix aliases that dispatch a filename to a command',
        Effect.fnUntraced(function* () {
            const [oracle, { probed }] = yield* Effect.all([Oracle, Dialects]);
            const home = yield* oracle.zshenv('alias -s txt=rec');
            const environment = { ZDOTDIR: home };
            const [dialect, ran] = yield* Effect.all([probed('zsh', environment), oracle.shell('zsh', 'x.txt', environment)]);
            assert.strictEqual(dialect.suffixes.get('txt'), 'rec');
            assert.strictEqual(ran.exit, 0);
            assert.deepStrictEqual(ran.records.map(Struct.get('args')), [['x.txt']]);
        }),
    );

    suite.effect(
        'bash probes nullglob despite startup output',
        Effect.fnUntraced(function* () {
            const [oracle, { probed }] = yield* Effect.all([Oracle, Dialects]);
            const environment = { BASH_ENV: yield* oracle.written('echo noise; shopt -s nullglob') };
            const [dialect, ran] = yield* Effect.all([probed('bash', environment), oracle.shell('bash', 'rec zz*', environment)]);
            assert.isTrue(dialect.options.nullglob);
            assert.strictEqual(ran.exit, 0);
            assert.deepStrictEqual(ran.records.map(Struct.get('args')), [[]]);
        }),
    );

    suite.effect.each([
        { alias: 'q', text: 'rec "b c" d', startup: `shopt -s expand_aliases; alias q='rec "b c" d'`, source: 'q', args: ['b c', 'd'] },
        { alias: 'p', text: 'plain', startup: 'shopt -s expand_aliases; alias p=plain', source: 'rec p', args: ['p'] },
    ])(
        'bash probes startup alias $alias',
        Effect.fnUntraced(function* ({ alias, text, startup, source, args }) {
            const [oracle, { probed }] = yield* Effect.all([Oracle, Dialects]);
            const environment = { BASH_ENV: yield* oracle.written(startup) };
            const [dialect, ran] = yield* Effect.all([probed('bash', environment), oracle.shell('bash', source, environment)]);
            assert.deepStrictEqual(dialect.aliases.get(alias), { text, global: false });
            assert.strictEqual(ran.exit, 0);
            assert.deepStrictEqual(ran.records.map(Struct.get('args')), [args]);
        }),
    );

    suite.effect(
        'dash probes aliases in an explicitly sourced file',
        Effect.fnUntraced(function* () {
            const [oracle, { probed }] = yield* Effect.all([Oracle, Dialects]);
            const sourced = yield* oracle.written(`alias s='rec "s t"'`);
            const binary = yield* oracle.located('dash');
            const [dialect, ran] = yield* Effect.all([probed('dash', {}, sourced), oracle.run([binary, '-c', '. "$1"\ns', binary, sourced])]);
            assert.deepStrictEqual(dialect.aliases.get('s'), { text: 'rec "s t"', global: false });
            assert.strictEqual(ran.exit, 0);
            assert.deepStrictEqual(ran.records.map(Struct.get('args')), [['s t']]);
        }),
    );

    suite.effect(
        'parses without browser host timers, microtasks, or fetch and loads no node: module from the library entry',
        Effect.fnUntraced(function* () {
            const [shell, spawner, path, { named }] = yield* Effect.all([Shell, ChildProcessSpawner.ChildProcessSpawner, Path.Path, Dialects]);
            const source = 'x=1; rec "$x" {a,b} [[ -n $x ]]';
            const entry = yield* path.fromFileUrl(new URL('sandbox.ts', import.meta.url));
            const printed = yield* spawner.string(ChildProcess.make(process.execPath, [entry, named.bash.binary, source], { env: {}, extendEnv: false, stderr: 'inherit' }));
            const [{ reached, left, syntax }, read] = yield* Effect.all([Schema.decodeEffect(Hosted)(printed), shell.read(source, { dialect: named.bash })]);
            assert.deepStrictEqual(
                reached.filter((url) => url.startsWith('node:')),
                [],
            );
            assert.isTrue(reached.some((url) => url.endsWith('/sh-syntax/lib/browser.js')));
            assert.deepStrictEqual(left, []);
            assert.deepStrictEqual(syntax, read.tree.syntax);
        }),
    );
});

it.effect(
    'fails a started but unfinished dialect probe at its configured deadline',
    Effect.fnUntraced(function* () {
        const waiting = yield* Deferred.make<void>();
        const spawner = ChildProcessSpawner.make(() =>
            Effect.succeed(
                ChildProcessSpawner.makeHandle({
                    pid: ChildProcessSpawner.ProcessId(1),
                    exitCode: Effect.never,
                    exitStatus: Deferred.succeed(waiting, undefined).pipe(Effect.andThen(Effect.never)),
                    isRunning: Effect.succeed(true),
                    kill: () => Effect.void,
                    stdin: Sink.drain,
                    stdout: Stream.empty,
                    stderr: Stream.empty,
                    all: Stream.empty,
                    getInputFd: () => Sink.drain,
                    getOutputFd: () => Stream.empty,
                    unref: Effect.succeed(Effect.void),
                }),
            ),
        );
        const shell = yield* Shell.make({ processor }).pipe(Effect.provide(FileSystem.layerNoop({})), Effect.provideService(ChildProcessSpawner.ChildProcessSpawner, spawner));
        const fiber = yield* shell.dialect({ shell: 'test-shell', environment: {}, timeout: '10 millis' }).pipe(Effect.flip, Effect.forkChild);
        yield* Deferred.await(waiting);
        yield* TestClock.adjust('9 millis');
        assert.isUndefined(fiber.pollUnsafe());
        yield* TestClock.adjust('1 millis');
        assert.isDefined(fiber.pollUnsafe());
        const error = yield* Fiber.join(fiber);
        assert.deepStrictEqual(error.reason, { _tag: 'Host' });
        assert.strictEqual(error.subject, 'test-shell');
        assert.isTrue(Cause.isTimeoutError(error.cause));
    }),
);

it.each([
    { reason: { _tag: 'Syntax', offset: Option.some(7), incomplete: true }, severity: 'Info', ignore: true, attributes: { reason: 'Syntax', offset: 7, incomplete: true } },
    { reason: { _tag: 'Dialect' }, severity: 'Info', ignore: true, attributes: { reason: 'Dialect' } },
    { reason: { _tag: 'Construction', hole: 2, kind: 'Position' }, severity: 'Info', ignore: true, attributes: { reason: 'Construction', hole: 2, kind: 'Position' } },
    { reason: { _tag: 'Edit', offset: 3, kind: 'Overlap' }, severity: 'Info', ignore: true, attributes: { reason: 'Edit', offset: 3, kind: 'Overlap' } },
    { reason: { _tag: 'Host' }, severity: 'Warn', ignore: false, attributes: { reason: 'Host' } },
] as const)('reports $reason._tag with severity $severity and structured attributes', ({ reason, severity, ignore, attributes }) => {
    const error = ShellError.of(reason, 'test-shell');
    assert.strictEqual(error[ErrorReporter.severity], severity);
    assert.strictEqual(error[ErrorReporter.ignore], ignore);
    assert.deepStrictEqual(error[ErrorReporter.attributes], { ...attributes, subject: 'test-shell' });
});
