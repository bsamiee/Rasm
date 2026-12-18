import { assert, describe, it } from '@effect/vitest';
import { manifest } from '@rasm/shell/programs/catalog/manifest';
import { Shell } from '@rasm/shell/shell';
import { Dialect } from '@rasm/shell/syntax/dialect';
import { Array, Effect, FileSystem, Match, Option, Order, PlatformError, Redacted, Result, Schema, Sink, Stream, Struct } from 'effect';
import { ChildProcess, ChildProcessSpawner } from 'effect/process';
import { processor } from 'sh-syntax/sync';

// --- [TYPES] ---------------------------------------------------------------------------

type CarapaceResponse = { readonly code?: number; readonly stdout?: string; readonly stderr?: string } | PlatformError.PlatformError;

// --- [MODELS] --------------------------------------------------------------------------

const encodeListing = Schema.encodeSync(Schema.fromJsonString(Schema.Record(Schema.String, Schema.Array(Schema.Struct({ group: Schema.String })))));

// --- [OPERATIONS] ----------------------------------------------------------------------

const makeCarapaceShell = (respond: (args: readonly string[]) => CarapaceResponse) =>
    Shell.make({ processor }).pipe(
        Effect.provide(FileSystem.layerNoop({})),
        Effect.provideService(
            ChildProcessSpawner.ChildProcessSpawner,
            ChildProcessSpawner.make((command) => {
                const outcome = respond(ChildProcess.isStandardCommand(command) ? command.args.map((arg) => (Redacted.isRedacted(arg) ? Redacted.value(arg) : arg)) : []);
                return PlatformError.isPlatformError(outcome)
                    ? outcome
                    : Effect.succeed(
                          ChildProcessSpawner.makeHandle({
                              pid: ChildProcessSpawner.ProcessId(1),
                              exitCode: Effect.succeed(ChildProcessSpawner.ExitCode(outcome.code ?? 0)),
                              exitStatus: Effect.succeed({ _tag: 'Exited', code: ChildProcessSpawner.ExitCode(outcome.code ?? 0) }),
                              isRunning: Effect.succeed(false),
                              kill: () => Effect.void,
                              stdin: Sink.drain,
                              stdout: (outcome.stdout ?? '') === '' ? Stream.empty : Stream.encodeText(Stream.make(outcome.stdout ?? '')),
                              stderr: (outcome.stderr ?? '') === '' ? Stream.empty : Stream.encodeText(Stream.make(outcome.stderr ?? '')),
                              all: (outcome.stdout ?? '') === '' && (outcome.stderr ?? '') === '' ? Stream.empty : Stream.encodeText(Stream.make(`${outcome.stdout ?? ''}${outcome.stderr ?? ''}`)),
                              getInputFd: () => Sink.drain,
                              getOutputFd: () => Stream.empty,
                              unref: Effect.succeed(Effect.void),
                          }),
                      );
            }),
        ),
    );

const carapaceStub =
    ({ version, groups = ['common'], program, exported }: { readonly version: string; readonly groups?: readonly string[]; readonly program: string; readonly exported: CarapaceResponse }) =>
    (args: readonly string[]): CarapaceResponse => {
        const key = args.join(' ');
        return Match.value(key).pipe(
            Match.when('--version', () => ({ stdout: `${version}\n` })),
            Match.when('--list', () => ({ stdout: encodeListing({ [program]: groups.map((group) => ({ group })) }) })),
            Match.when(`${program} export`, () => exported),
            Match.orElse(() => ({ code: 1, stderr: `unexpected ${key}` })),
        );
    };

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('carapace', () => {
    it.effect.each([
        {
            name: 'missing carapace reads carried catalog rows',
            respond: (): CarapaceResponse => PlatformError.systemError({ _tag: 'NotFound', module: 'ChildProcess', method: 'spawn' }),
            source: 'rm -R -W x; git commit -S x',
            expected: Result.succeed([
                [['--recursive', '-R', '-r'], ['-W'], ['--gpg-sign', '-S']],
                ['x', 'x'],
            ]),
        },
        { name: 'carapace matching manifest version and groups uses carried catalog without exporting', respond: carapaceStub({ version: manifest.version, groups: manifest.groups, program: 'rm', exported: { code: 3, stderr: 'export should not run' } }), source: 'rm -W x', expected: Result.succeed([[['-W']], ['x']]) },
        {
            name: 'carapace at another version exports live flags and merges with signatures',
            respond: carapaceStub({ version: 'carapace-bin 0.0.0', program: 'rm', exported: { stdout: '{"Name":"rm","LocalFlags":[{"Shorthand":"Z","Type":"bool"}]}' } }),
            source: 'rm -Z -r x',
            expected: Result.succeed([[['-Z'], ['--recursive', '-R', '-r']], ['x']]),
        },
        {
            name: 'carapace at manifest version with different groups exports live flags',
            respond: carapaceStub({ version: manifest.version, groups: ['custom-group'], program: 'rm', exported: { stdout: '{"Name":"rm","LocalFlags":[{"Shorthand":"Z","Type":"bool"}]}' } }),
            source: 'rm -Z x',
            expected: Result.succeed([[['-Z']], ['x']]),
        },
        {
            name: 'maps pflag switch, valued, and optional NoOptDefVal types to none, one, and optional arities',
            respond: carapaceStub({ version: 'carapace-bin 0.0.0', program: 'rm', exported: { stdout: '{"Name":"rm","LocalFlags":[{"Shorthand":"Y","Type":"boolfunc","NoOptDefVal":"true"},{"Shorthand":"Z","Type":"ipNet"},{"Longhand":"mode","Type":"string","NoOptDefVal":"auto"}]}' } }),
            source: 'rm -YZ v --mode=fast --mode x',
            expected: Result.succeed([[['-Y'], ['-Z'], ['--mode'], ['--mode']], ['x']]),
        },
        { name: 'empty export output falls back to built-in signatures', respond: carapaceStub({ version: 'carapace-bin 0.0.0', program: 'rm', exported: { stdout: '  \n' } }), source: 'rm -r x', expected: Result.succeed([[['--recursive', '-R', '-r']], ['x']]) },
        { name: 'non-zero export exit fails with Host ShellError naming the export command', respond: carapaceStub({ version: 'carapace-bin 0.0.0', program: 'rm', exported: { code: 3, stderr: 'refused' } }), source: 'rm x', expected: Result.fail({ reason: { _tag: 'Host' }, subject: 'carapace rm export' }) },
        { name: 'malformed JSON export fails with Host ShellError naming the export command', respond: carapaceStub({ version: 'carapace-bin 0.0.0', program: 'rm', exported: { stdout: '{not json' } }), source: 'rm x', expected: Result.fail({ reason: { _tag: 'Host' }, subject: 'carapace rm export' }) },
        {
            name: 'flag lacking both longhand and shorthand fails with Host ShellError',
            respond: carapaceStub({ version: 'carapace-bin 0.0.0', program: 'rm', exported: { stdout: '{"Name":"rm","LocalFlags":[{"Type":"bool"}]}' } }),
            source: 'rm x',
            expected: Result.fail({ reason: { _tag: 'Host' }, subject: 'carapace rm export' }),
        },
        {
            name: 'non-NotFound spawn error propagates as Host ShellError instead of falling back',
            respond: (): CarapaceResponse => PlatformError.systemError({ _tag: 'PermissionDenied', module: 'ChildProcess', method: 'spawn' }),
            source: 'rm x',
            expected: Result.fail({ reason: { _tag: 'Host' }, subject: 'carapace --version --list' }),
        },
    ])(
        'resolves program usage: $name',
        Effect.fnUntraced(function* ({ respond, source, expected }) {
            const shell = yield* makeCarapaceShell(respond);
            const found = yield* shell.read(source, { dialect: Dialect.posix('sh', {}) }).pipe(Effect.flatMap(Struct.get('invocations')), Effect.result);
            const summary = Result.map(found, (invocations) => [invocations.flatMap(({ arguments: bound }) => bound.flags).map(({ spellings }) => Array.sort(spellings, Order.String)), invocations.flatMap(({ arguments: bound }) => bound.operands).flatMap(({ word }) => Option.toArray(word.field.text))]);
            assert.deepStrictEqual<unknown>(Result.mapError(summary, Struct.pick(['reason', 'subject'])), expected);
        }),
    );

    it.effect.each([
        { source: 'xargs -J X rec before X after', expected: [['rec', 'before', '<Input>', 'after']] },
        { source: 'xargs -J X rec hi', expected: [['rec', 'hi', '<Input>']] },
    ])(
        'replaces BSD xargs -J placeholder or appends input when absent in $source',
        Effect.fnUntraced(function* ({ source, expected }) {
            const shell = yield* makeCarapaceShell(carapaceStub({ version: 'carapace-bin 0.0.0-bsd', program: 'xargs', exported: { stdout: '{"Name":"xargs","LocalFlags":[{"Shorthand":"J","Type":"string"}]}' } }));
            const [first] = yield* Effect.flatMap(shell.read(source, { dialect: Dialect.posix('sh', {}), cwd: '/' }), Struct.get('invocations'));
            assert.deepStrictEqual(
                { ambiguous: first?.arguments.ambiguous, commands: first?.inner.map(({ words }) => words.map(({ field }) => field.pieces.map((piece) => Match.valueTags(piece, { Text: ({ text }) => text, Wild: ({ text }) => text, Secret: () => '<Secret>', Unknown: ({ origin }) => `<${origin._tag}>` })).join(''))) },
                { ambiguous: false, commands: expected },
            );
        }),
    );

    it.effect(
        'marks -J ambiguous when GNU xargs export omits that flag',
        Effect.fnUntraced(function* () {
            const shell = yield* makeCarapaceShell(carapaceStub({ version: 'carapace-bin 0.0.0-gnu', program: 'xargs', exported: { stdout: '{"Name":"xargs","LocalFlags":[{"Shorthand":"I","Type":"string"}]}' } }));
            const [first] = yield* Effect.flatMap(shell.read('xargs -J X rec before X after', { dialect: Dialect.posix('sh', {}), cwd: '/' }), Struct.get('invocations'));
            assert.deepStrictEqual(
                Option.map(Option.fromUndefinedOr(first), ({ arguments: bound }) => [bound.ambiguous, bound.flags.map(({ spelling, values }) => [spelling, values])]),
                Option.some([true, [['-J', []]]]),
            );
        }),
    );
});
