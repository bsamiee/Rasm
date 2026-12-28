import { assert, it, layer } from '@effect/vitest';
import { Usage } from '@rasm/shell/programs/usage';
import { Shell } from '@rasm/shell/shell';
import { Dialect } from '@rasm/shell/syntax/dialect';
import { Array, Effect, FileSystem, Layer, Option, PlatformError, Schema, Struct } from 'effect';
import { ChildProcessSpawner } from 'effect/process';
import { processor } from 'sh-syntax/sync';

// --- [FIXTURES] ------------------------------------------------------------------------

const digits = Object.assign(/\d+/gv, { lastIndex: 1 });
const programs: readonly (typeof Usage.Encoded)[] = [
    {
        name: 'paint',
        flags: '-a -b --out -o|--output|--outpath= --mode=? -i[=] -? --pair=2 --files=-1 -x=...',
        inherited: '-g|--global=',
        abbreviates: true,
        values: { '-o': { roles: ['write'] }, '-g': { roles: ['read'] }, '-x': { roles: ['command'], terminators: [';', '+'] } },
        operands: [{ roles: ['read'], count: 'rest' }],
        commands: [
            { name: 'blend', aliases: ['mix'], operands: [{ roles: ['write'], count: 'rest' }] },
            { name: 'preview', flags: '-g', operands: [{ roles: ['write'], count: 'rest' }] },
        ],
    },
    { name: 'press', flags: '-o|--output= -f|--file=', values: { '-o': { roles: ['write'] }, '-f': { roles: ['write'] } }, operands: [{ roles: ['read'] }] },
    { name: 'press', flags: '-o -f|--file=', values: { '--file': { roles: ['read'] } } },
    { name: 'stamp', flags: '-I= -n -x=...', values: { '-I': { roles: ['placeholder'] }, '-n': { roles: ['placeholder'], placeholders: digits }, '-x': { roles: ['command'], placeholders: /(?<literal>token)!|token/iv, isInputAppended: true, terminators: [';', '+'] } } },
    { name: 'publish', operands: [{ roles: ['read'] }, { roles: ['read'], count: 'before' }, { roles: ['write'], count: 'rest' }] },
    {
        name: 'guarded',
        flags: '-w|--write --dry-run',
        operands: [
            { roles: ['read'], unless: ['--write'] },
            { roles: ['write'], when: ['--write'], unless: ['--dry-run'] },
        ],
    },
    {
        name: 'runner',
        flags: '-a',
        interspersed: 0,
        operands: [
            { roles: ['assignment'], count: 'rest' },
            { roles: ['command'], count: 'rest' },
        ],
    },
];

const bindingLayer = Layer.provide(Shell.layer({ processor, programs }), [
    FileSystem.layerNoop({ realPath: Effect.succeed }),
    Layer.succeed(
        ChildProcessSpawner.ChildProcessSpawner,
        ChildProcessSpawner.make(() => PlatformError.systemError({ _tag: 'NotFound', module: 'ChildProcess', method: 'spawn' })),
    ),
]);
const request = { dialect: Dialect.of('sh', { environment: {} }), cwd: '/' };
const analyze = Effect.fnUntraced(function* (source: string) {
    const { parse } = yield* Shell;
    const script = yield* parse(source, request);
    return yield* Effect.flatMap(script.invocations, (calls) => Effect.fromOption(Array.head(calls)));
});

// --- [TESTS] ---------------------------------------------------------------------------

// --- [SPELLINGS]

it.each([
    { flags: '-a|--all -a=', inherited: '' },
    { flags: '-a|--all', inherited: '-a=' },
])('refuses a shared spelling across $flags and $inherited', ({ flags, inherited }) => {
    const usage = Schema.decodeOption(Usage)({ name: 'paint', flags, inherited, commands: [{ name: 'blend', flags: '-a=' }] });
    assert.isTrue(Option.isNone(usage));
});

// --- [BINDINGS]

layer(bindingLayer)('arguments', (suite) => {
    suite.effect.each([
        { args: '-aboink paper', flag: '-o', values: ['ink'], operands: ['paper'] },
        { args: '--out paper', flag: '--out', values: [], operands: ['paper'] },
        { args: '--output="pre$$.png" paper', flag: '--output', values: [{ prefix: 'pre', suffix: '.png', variables: ['$'] }], operands: ['paper'] },
        { args: '-o"$$.png" paper', flag: '--output', values: [{ prefix: '', suffix: '.png', variables: ['$'] }], operands: ['paper'] },
        { args: '--outp ink paper', flag: '--output', values: ['ink'], operands: ['paper'] },
        { args: "'-?' paper", flag: '-?', values: [], operands: ['paper'] },
        { args: '--mode=fast paper', flag: '--mode', values: ['fast'], operands: ['paper'] },
        { args: '--mode paper', flag: '--mode', values: [], operands: ['paper'] },
        { args: "--mode '' paper", flag: '--mode', values: [], operands: ['', 'paper'] },
        { args: '-i.bak paper', flag: '-i', values: ['.bak'], operands: ['paper'] },
        { args: "-i '' paper", flag: '-i', values: [''], operands: ['paper'] },
        { args: '--pair ink canvas paper', flag: '--pair', values: ['ink', 'canvas'], operands: ['paper'] },
        { args: '--pair=ink,canvas paper', flag: '--pair', values: ['ink,canvas'], operands: ['paper'] },
        { args: '--files ink canvas -a paper', flag: '--files', values: ['ink', 'canvas'], operands: ['paper'] },
        { args: String.raw`-x worker argument \; tail`, flag: '-x', values: ['worker', 'argument'], operands: ['tail'] },
    ])(
        'binds $flag in paint $args and leaves $operands as operands',
        Effect.fnUntraced(function* ({ args, flag, values, operands }) {
            const call = yield* analyze(`paint ${args}`);
            assert.isFalse(call.arguments.ambiguous);
            assert.isTrue(call.hasFlag(flag));
            const bound = call.flagValues(flag).map(({ field, text }) => Option.getOrElse(text, () => ({ prefix: field.prefix, suffix: field.suffix, variables: [...field.origins].flatMap((origin) => (origin._tag === 'Variable' ? [origin.name] : [])) })));
            assert.deepStrictEqual(bound, values);
            assert.deepStrictEqual(
                call.arguments.operands.map(({ word }) => Option.getOrThrow(word.text)),
                operands,
            );
        }),
    );

    suite.effect.each([
        { source: 'paint --ou paper', ambiguous: true },
        { source: 'paint --mystery paper', ambiguous: true },
        { source: 'paint --mystery -a', ambiguous: false },
        { source: 'paint --mystery=val paper', ambiguous: false },
        { source: 'paint -az paper', ambiguous: true },
    ])(
        'detects unresolved flag arity in $source',
        Effect.fnUntraced(function* ({ source, ambiguous }) {
            assert.strictEqual((yield* analyze(source)).arguments.ambiguous, ambiguous);
        }),
    );

    suite.effect.each([
        { source: "jq --arg title draft '.title' paper", reads: ['/paper'], writes: [] },
        { source: 'paint --global ink mix canvas', reads: ['/ink'], writes: ['/canvas'] },
        { source: 'paint mix --global ink canvas', reads: ['/ink'], writes: ['/canvas'] },
        { source: 'paint preview -g canvas', reads: [], writes: ['/canvas'] },
        { source: 'paint preview --global ink canvas', reads: ['/ink'], writes: ['/canvas'] },
        { source: 'paint paper -a -- -b', reads: ['/paper', '/-b'], writes: [] },
        { source: 'paint paper mix', reads: ['/paper', '/mix'], writes: [] },
        { source: 'paint -- mix', reads: ['/mix'], writes: [] },
        { source: 'press -o paper', reads: ['/paper'], writes: [] },
        { source: 'press --output ink paper', reads: ['/paper'], writes: ['/ink'] },
        { source: 'press -f ink', reads: ['/ink'], writes: [] },
        { source: 'publish manifest source -- destination', reads: ['/manifest', '/source'], writes: ['/destination'] },
        { source: 'publish manifest -- destination', reads: ['/manifest'], writes: ['/destination'] },
        { source: 'publish manifest -- first second', reads: ['/manifest'], writes: ['/first', '/second'] },
        { source: 'guarded paper', reads: ['/paper'], writes: [] },
        { source: 'guarded -w paper', reads: [], writes: ['/paper'] },
        { source: 'guarded --write --dry-run paper', reads: [], writes: [] },
    ])(
        '$source reads $reads and writes $writes',
        Effect.fnUntraced(function* ({ source, reads, writes }) {
            const call = yield* analyze(source);
            assert.deepStrictEqual({ reads: call.reads.map(String), writes: call.writes.map(String) }, { reads, writes });
        }),
    );

    suite.effect(
        'keeps placeholder flags and escaped literals across successive commands',
        Effect.fnUntraced(function* () {
            const call = yield* analyze(String.raw`stamp -I X -I token -I '!!' -n -x rec TOKEN x X 23 + -x rec token! x ０ \; -x rec 4token! token!!! XX`);
            assert.deepStrictEqual(
                call.arguments.commands.map((words) => words.map(({ field }) => field.toString())),
                [
                    ['rec', '<Input>', 'x', '<Input>', '<Input>'],
                    ['rec', 'token', 'x', '０', '<Input>'],
                    ['rec', '<Input>token', 'token<Input>', '<Input><Input>'],
                ],
            );
            assert.strictEqual(digits.lastIndex, 1);
        }),
    );

    suite.effect(
        'leaves assignments and flag-like words after the command name for the wrapped program',
        Effect.fnUntraced(function* () {
            const call = yield* analyze('runner -a A=1 B=2 worker C=3 -a');
            assert.deepStrictEqual(
                call.arguments.environment.map(([name]) => name),
                ['A', 'B'],
            );
            assert.deepStrictEqual(
                call.arguments.commands.map((words) => words.map(({ text }) => Option.getOrThrow(text))),
                [['worker', 'C=3', '-a']],
            );
            assert.deepStrictEqual(call.arguments.flags.map(Struct.get('spelling')), ['-a']);
        }),
    );
});
