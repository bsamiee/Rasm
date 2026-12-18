import { assert, layer } from '@effect/vitest';
import type { Invocation } from '@rasm/shell/analysis/invocation';
import type { Usage } from '@rasm/shell/programs/usage';
import { Shell } from '@rasm/shell/shell';
import { Dialect } from '@rasm/shell/syntax/dialect';
import { Array, Effect, FileSystem, Layer, Option, PlatformError } from 'effect';
import { ChildProcessSpawner } from 'effect/process';
import { processor } from 'sh-syntax/sync';

// --- [CONSTANTS] -----------------------------------------------------------------------

const paint = {
    name: 'paint',
    flags: [
        ['none', '-a'],
        ['none', '-b'],
        ['one', '-o', '--output'],
        ['optional', '--mode'],
        ['rest', '-x'],
    ],
    inherited: [['none', '-g', '--global']],
    abbreviates: true,
    values: { '-o': { roles: ['write'] }, '-x': { roles: ['command'], ends: [';', '+'] } },
    operands: [{ roles: ['read'], count: 'rest' }],
    commands: [{ name: 'mix', flags: [['none', '-m']], operands: [{ roles: ['write'], count: 'rest' }] }],
} satisfies typeof Usage.Encoded;

const conditional = {
    name: 'guarded',
    flags: [
        ['none', '-w', '--write'],
        ['none', '--dry-run'],
    ],
    operands: [
        { roles: ['read'], unless: ['--write'] },
        { roles: ['write'], when: ['--write'], unless: ['--dry-run'] },
    ],
} satisfies typeof Usage.Encoded;

const leading = {
    name: 'leading',
    flags: [
        ['none', '-a'],
        ['none', '-b'],
    ],
    interspersed: false,
    operands: [{ roles: ['read'], count: 'rest' }],
} satisfies typeof Usage.Encoded;

const runner = {
    name: 'runner',
    interspersed: false,
    operands: [
        { roles: ['assignment'], count: 'rest' },
        { roles: ['command'], count: 'rest' },
    ],
} satisfies typeof Usage.Encoded;

// --- [OPERATIONS] ----------------------------------------------------------------------

const programs = Layer.effect(Shell, Shell.make({ processor, programs: [paint, conditional, leading, runner] })).pipe(
    Layer.provide(
        Layer.mergeAll(
            FileSystem.layerNoop({}),
            Layer.succeed(
                ChildProcessSpawner.ChildProcessSpawner,
                ChildProcessSpawner.make(() => PlatformError.systemError({ _tag: 'NotFound', module: 'ChildProcess', method: 'spawn' })),
            ),
        ),
    ),
);

const flagsOf = (held: Invocation['arguments']): readonly (readonly [string, readonly Option.Option<string>[]])[] => held.flags.map(({ spelling, values }) => [spelling, values.map(({ field }) => field.text)] as const);
const operandsOf = (held: Invocation['arguments']): readonly (readonly [string, Invocation['arguments']['operands'][number]['roles']])[] => held.operands.map(({ word, roles }) => [Option.getOrThrow(word.text), roles] as const);

const parseCommand = Effect.fnUntraced(function* (program: string, words: readonly string[]) {
    const shell = yield* Shell;
    const script = yield* shell.read([program, ...words].join(' '), { dialect: Dialect.posix('sh', {}), cwd: '/' });
    const invocations = yield* script.invocations;
    return Option.getOrThrow(Array.findFirst(invocations, (invocation) => invocation.runs(program))).arguments;
});

// --- [COMPOSITION] ---------------------------------------------------------------------

layer(programs)('arguments', (it) => {
    it.effect.each([
        {
            name: 'clustered short flags with attached value',
            words: ['-aboink', 'paper'],
            subcommands: [],
            bound: [
                ['-a', []],
                ['-b', []],
                ['-o', [Option.some('ink')]],
            ],
            files: [['paper', ['read']]],
        },
        { name: 'abbreviated long flag with equals value', words: ['--out=ink', 'paper'], subcommands: [], bound: [['--out', [Option.some('ink')]]], files: [['paper', ['read']]] },
        { name: 'optional flag with equals value', words: ['--mode=fast', 'paper'], subcommands: [], bound: [['--mode', [Option.some('fast')]]], files: [['paper', ['read']]] },
        { name: 'optional flag without equals does not consume next operand', words: ['--mode', 'paper'], subcommands: [], bound: [['--mode', []]], files: [['paper', ['read']]] },
        {
            name: 'double dash terminates flag parsing',
            words: ['paper', '-a', '--', '-b'],
            subcommands: [],
            bound: [['-a', []]],
            files: [
                ['paper', ['read']],
                ['-b', ['read']],
            ],
        },
        {
            name: 'subcommand inherits persistent flags and switches operand roles',
            words: ['mix', '-g', '-m', 'canvas'],
            subcommands: ['mix'],
            bound: [
                ['-g', []],
                ['-m', []],
            ],
            files: [['canvas', ['write']]],
        },
        {
            name: 'subcommand word after an operand stays an operand',
            words: ['paper', 'mix'],
            subcommands: [],
            bound: [],
            files: [
                ['paper', ['read']],
                ['mix', ['read']],
            ],
        },
        { name: 'subcommand word after double dash stays an operand', words: ['--', 'mix'], subcommands: [], bound: [], files: [['mix', ['read']]] },
        { name: 'rest flag stops collecting at its terminator token', words: ['-x', 'cmd', 'arg', String.raw`\;`, 'tail'], subcommands: [], bound: [['-x', [Option.some('cmd'), Option.some('arg')]]], files: [['tail', ['read']]] },
    ] satisfies readonly { readonly name: string; readonly words: readonly string[]; readonly subcommands: readonly string[]; readonly bound: ReturnType<typeof flagsOf>; readonly files: ReturnType<typeof operandsOf> }[])(
        'binds $name',
        Effect.fnUntraced(function* ({ words, subcommands, bound, files }) {
            const held = yield* parseCommand(paint.name, words);
            assert.deepStrictEqual(
                held.subcommands.map(({ text }) => Option.getOrThrow(text)),
                subcommands,
            );
            assert.deepStrictEqual(flagsOf(held), bound);
            assert.deepStrictEqual(operandsOf(held), files);
            assert.isFalse(held.ambiguous);
        }),
    );

    it.effect.each([
        { prefix: '--output=', spelling: '--output' },
        { prefix: '-o', spelling: '-o' },
    ])(
        'retains symbolic prefix and suffix for dynamic value after $prefix',
        Effect.fnUntraced(function* ({ prefix, spelling }) {
            const held = yield* parseCommand(paint.name, [`${prefix}"$$.png"`, 'paper']);
            assert.deepStrictEqual(
                held.flags.map(({ spelling: name, values }) => [name, values.map(({ field }) => [field.prefix, field.suffix, field.text])]),
                [[spelling, [['', '.png', Option.none()]]]],
            );
            assert.deepStrictEqual(operandsOf(held), [['paper', ['read']]]);
            assert.isFalse(held.ambiguous);
        }),
    );

    it.effect.each([
        { words: ['paper'], expected: [['paper', ['read']]] },
        { words: ['-w', 'paper'], expected: [['paper', ['write']]] },
        { words: ['--write', '--dry-run', 'paper'], expected: [['paper', []]] },
    ] satisfies readonly { readonly words: readonly string[]; readonly expected: ReturnType<typeof operandsOf> }[])(
        'selects conditional operand roles for $words by aliases and exclusions',
        Effect.fnUntraced(function* ({ words, expected }) {
            assert.deepStrictEqual(operandsOf(yield* parseCommand(conditional.name, words)), expected);
        }),
    );

    it.effect(
        'stops flag parsing at the first operand when interspersed is false',
        Effect.fnUntraced(function* () {
            const held = yield* parseCommand(leading.name, ['-a', 'paper', '-b']);
            assert.deepStrictEqual(flagsOf(held), [['-a', []]]);
            assert.deepStrictEqual(operandsOf(held), [
                ['paper', ['read']],
                ['-b', ['read']],
            ]);
        }),
    );

    it.effect(
        'splits leading assignment operands from trailing command words',
        Effect.fnUntraced(function* () {
            const held = yield* parseCommand(runner.name, ['A=1', 'B=2', 'cmd', 'C=3']);
            assert.deepStrictEqual(operandsOf(held), [
                ['A=1', ['assignment']],
                ['B=2', ['assignment']],
                ['cmd', ['command']],
                ['C=3', ['command']],
            ]);
        }),
    );

    it.effect.each([
        { name: 'unknown long flag before operand', words: ['--mystery', 'paper'], ambiguous: true, bound: [['--mystery', []]], files: [['paper', ['read']]] },
        {
            name: 'unknown long flag before another flag',
            words: ['--mystery', '-a'],
            ambiguous: false,
            bound: [
                ['--mystery', []],
                ['-a', []],
            ],
            files: [],
        },
        { name: 'unknown long flag with attached equals value', words: ['--mystery=val', 'paper'], ambiguous: false, bound: [['--mystery', [Option.some('val')]]], files: [['paper', ['read']]] },
        {
            name: 'unknown short flag in cluster before operand',
            words: ['-az', 'paper'],
            ambiguous: true,
            bound: [
                ['-a', []],
                ['-z', []],
            ],
            files: [['paper', ['read']]],
        },
        { name: 'bare double-dash equals does not match sole abbreviated long flag', words: ['mix', '--=val', 'paper'], ambiguous: false, bound: [['--', [Option.some('val')]]], files: [['paper', ['write']]] },
    ] satisfies readonly { readonly name: string; readonly words: readonly string[]; readonly ambiguous: boolean; readonly bound: ReturnType<typeof flagsOf>; readonly files: ReturnType<typeof operandsOf> }[])(
        'classifies ambiguity for $name as ambiguous=$ambiguous',
        Effect.fnUntraced(function* ({ words, ambiguous, bound, files }) {
            const held = yield* parseCommand(paint.name, words);
            assert.strictEqual(held.ambiguous, ambiguous);
            assert.deepStrictEqual(flagsOf(held), bound);
            assert.deepStrictEqual(operandsOf(held), files);
        }),
    );
});
