import { assert, describe, it } from '@effect/vitest';
import { assertSome } from '@effect/vitest/utils';
import type { Invocation } from '@rasm/shell/analysis/invocation';
import { Usage } from '@rasm/shell/programs/usage';
import { Shell } from '@rasm/shell/shell';
import { Array, Effect, Layer, Option, Schema, Struct } from 'effect';
import { processor } from 'sh-syntax/sync';
import { Dialects } from '#/dialects';

// --- [OPERATIONS] ----------------------------------------------------------------------

const decode = Schema.decodeUnknownSync(Usage);
const flags = (held: Invocation['arguments']) => held.flags.map(({ spelling, values }) => [spelling, values.map(({ field }) => field.text)]);
const operands = (held: Invocation['arguments']) => held.operands.map(({ word, roles }) => [Option.getOrThrow(word.text), roles]);

const command = {
    name: 'fixture-paint',
    flags: [
        ['none', '-a'],
        ['none', '-b'],
        ['one', '-o', '--output'],
        ['optional', '--mode'],
    ],
    abbreviates: true,
    values: { '-o': { roles: ['write'] } },
    operands: [{ roles: ['read'], count: 'rest' }],
} satisfies typeof Usage.Encoded;
const conditional = {
    name: 'fixture-conditional',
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
    name: 'fixture-leading',
    flags: [
        ['none', '-a'],
        ['none', '-b'],
    ],
    interspersed: false,
    operands: [{ roles: ['read'], count: 'rest' }],
} satisfies typeof Usage.Encoded;
const programs = Layer.effect(Shell, Shell.make({ processor, programs: [command, conditional, leading] }));
const parse = Effect.fnUntraced(function* (program: string, words: readonly string[]) {
    const [shell, { named }] = yield* Effect.all([Shell, Dialects]);
    const script = yield* shell.read([program, ...words].join(' '), { dialect: named.bash, cwd: '/' });
    const invocations = yield* script.invocations;
    return Option.getOrThrow(Array.findFirst(invocations, (invocation) => invocation.runs(program))).arguments;
});

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('usage lookups', () => {
    it('rejects duplicate spellings across distinct flag declarations', () => {
        assert.throws(() => {
            decode({ name: 'paint', flags: [['none', '-a', '--all']], inherited: [['one', '-a']] });
        }, /each spelling belongs to one flag/u);
    });

    it('absorbs overlapping spellings and gives a persistent flag precedence over local flags', () => {
        const usage = Usage.from({
            name: 'paint',
            flags: [Usage.Flag.make({ arity: 'none', spellings: ['-a', '--all'] }), Usage.Flag.make({ arity: 'one', spellings: ['--all', '--every'] }), Usage.Flag.make({ arity: 'none', spellings: ['-v'] })],
            inherited: [Usage.Flag.make({ arity: 'one', spellings: ['-v', '--verbose'] })],
        });
        assertSome(usage.flag('-a'), Usage.Flag.make({ arity: 'one', spellings: ['--all', '--every', '-a'] }));
        assertSome(usage.flag('-v'), Usage.Flag.make({ arity: 'one', spellings: ['-v', '--verbose'] }));
        assert.deepStrictEqual(usage.flags.flatMap(Struct.get('spellings')).toSorted(), ['--all', '--every', '-a']);
    });

    it.each([
        { spelling: '--out', abbreviates: true, expected: Option.some(['--out'] as const) },
        { spelling: '--outp', abbreviates: true, expected: Option.some(['--output', '-o'] as const) },
        { spelling: '--ou', abbreviates: true, expected: Option.none() },
        { spelling: '--col', abbreviates: true, expected: Option.some(['--color', '--colour'] as const) },
        { spelling: '--col', abbreviates: false, expected: Option.none() },
        { spelling: '-c', abbreviates: true, expected: Option.none() },
        { spelling: '--missing', abbreviates: true, expected: Option.none() },
    ] satisfies readonly { readonly spelling: string; readonly abbreviates: boolean; readonly expected: Option.Option<Usage['flags'][number]['spellings']> }[])('resolves $spelling with abbreviates=$abbreviates only to an exact or unique flag', ({ spelling, abbreviates, expected }) => {
        const usage = decode({
            name: 'paint',
            abbreviates,
            flags: [
                ['none', '--out'],
                ['one', '--output', '-o'],
                ['none', '--color', '--colour'],
            ],
        });
        assert.deepStrictEqual(Option.map(usage.flag(spelling), Struct.get('spellings')), expected);
    });

    it('overlays flag arity by spelling while preserving unaffected aliases and inherited flags', () => {
        const merged = decode({
            name: 'paint',
            flags: [['one', '-o', '--output']],
            inherited: [['none', '-v', '--verbose']],
            aliases: ['draw'],
        }).merge(
            decode({
                name: 'paint',
                flags: [
                    ['none', '--output'],
                    ['one', '--verbose'],
                ],
                aliases: ['draw', 'sketch'],
            }),
        );
        assert.deepStrictEqual(merged.aliases, ['draw', 'sketch']);
        assert.deepStrictEqual(
            ['-o', '--output', '-v', '--verbose'].map((spelling) => Option.map(merged.flag(spelling), Struct.get('arity'))),
            [Option.some('one'), Option.some('none'), Option.some('none'), Option.some('one')],
        );
        assert.deepStrictEqual(merged.inherited.flatMap(Struct.get('spellings')).toSorted(), ['--verbose', '-v']);
    });

    it('merges matching subcommands and uses new slot and parser-policy values', () => {
        const merged = decode({
            name: 'paint',
            abbreviates: true,
            commands: [{ name: 'blend', flags: [['none', '-a']], operands: [{ roles: ['read'] }] }],
        }).merge(decode({ name: 'paint', abbreviates: false, commands: [{ name: 'blend', aliases: ['mix'], flags: [['none', '-b']], operands: [{ roles: ['write'] }] }] }));
        const blend = Option.getOrThrow(merged.command('mix'));
        assert.deepStrictEqual(blend.flags.flatMap(Struct.get('spellings')).toSorted(), ['-a', '-b']);
        assert.deepStrictEqual(Option.getOrThrow(blend.operands).map(Struct.get('roles')), [['write']]);
        assert.deepStrictEqual(blend.abbreviates, Option.some(false));
    });

    it('inherits persistent flags and parser policies through a child alias, not local flags', () => {
        const parent = decode({
            name: 'paint',
            abbreviates: true,
            interspersed: false,
            flags: [['none', '--local']],
            inherited: [['none', '--global', '-g']],
            commands: [{ name: 'blend', aliases: ['mix'], flags: [['none', '--child']] }],
        });
        const child = Option.getOrThrow(parent.command('mix'));
        assert.strictEqual(child.name, 'blend');
        assert.deepStrictEqual(
            ['--glo', '--child', '--local'].map((spelling) => child.flag(spelling).pipe(Option.map(Struct.get('spellings')), Option.getOrUndefined)),
            [['--global', '-g'], ['--child'], undefined],
        );
        assert.deepStrictEqual([child.abbreviates, child.interspersed], [Option.some(true), Option.some(false)]);
    });
});

it.layer(Dialects.layer, { excludeTestServices: true })('argument bindings', (suite) => {
    suite.layer(programs)('caller usage', (cases) => {
        cases.effect.each([
            {
                words: ['-aboink', 'paper'],
                bound: [
                    ['-a', []],
                    ['-b', []],
                    ['-o', [Option.some('ink')]],
                ],
                files: ['paper'],
            },
            {
                words: ['-ab', '-o', 'ink', 'paper'],
                bound: [
                    ['-a', []],
                    ['-b', []],
                    ['-o', [Option.some('ink')]],
                ],
                files: ['paper'],
            },
            { words: ['--out=ink', 'paper'], bound: [['--out', [Option.some('ink')]]], files: ['paper'] },
            { words: ['--mode=fast', 'paper'], bound: [['--mode', [Option.some('fast')]]], files: ['paper'] },
            { words: ['--mode', 'paper'], bound: [['--mode', []]], files: ['paper'] },
            { words: ['paper', '-a', '--', '-b'], bound: [['-a', []]], files: ['paper', '-b'] },
        ])(
            'binds $words to their named flag values and operands',
            Effect.fnUntraced(function* ({ words, bound, files }) {
                const held = yield* parse(command.name, words);
                assert.deepStrictEqual(flags(held), bound);
                assert.deepStrictEqual(
                    operands(held),
                    files.map((name) => [name, ['read']]),
                );
                assert.isFalse(held.ambiguous);
            }),
        );

        cases.effect.each([
            { prefix: '--output=', spelling: '--output' },
            { prefix: '-o', spelling: '-o' },
        ])(
            'retains the symbolic value and suffix after a known $prefix',
            Effect.fnUntraced(function* ({ prefix, spelling }) {
                const held = yield* parse(command.name, [`${prefix}"$$.png"`, 'paper']);
                assert.deepStrictEqual(
                    held.flags.map(({ spelling: name, values }) => [name, values.map(({ field }) => [field.prefix, field.suffix, field.text])]),
                    [[spelling, [['', '.png', Option.none()]]]],
                );
                assert.deepStrictEqual(operands(held), [['paper', ['read']]]);
                assert.isFalse(held.ambiguous);
            }),
        );

        cases.effect.each([
            { words: ['paper'], expected: [['paper', ['read']]] },
            { words: ['-w', 'paper'], expected: [['paper', ['write']]] },
            { words: ['--write', '--dry-run', 'paper'], expected: [['paper', []]] },
        ] satisfies readonly { readonly words: readonly string[]; readonly expected: ReturnType<typeof operands> }[])(
            'chooses conditional operand slots for $words by aliases and exclusion flags',
            Effect.fnUntraced(function* ({ words, expected }) {
                assert.deepStrictEqual(operands(yield* parse(conditional.name, words)), expected);
            }),
        );

        cases.effect(
            'stops flag parsing at the first operand when interspersed is false',
            Effect.fnUntraced(function* () {
                const held = yield* parse(leading.name, ['-a', 'paper', '-b']);
                assert.deepStrictEqual(flags(held), [['-a', []]]);
                assert.deepStrictEqual(operands(held), [
                    ['paper', ['read']],
                    ['-b', ['read']],
                ]);
            }),
        );

        cases.effect(
            'marks an unknown flag followed by an operand as ambiguous instead of guessing its arity',
            Effect.fnUntraced(function* () {
                const held = yield* parse(command.name, ['--mystery', 'paper']);
                assert.isTrue(held.ambiguous);
                assert.deepStrictEqual(flags(held), [['--mystery', []]]);
                assert.deepStrictEqual(operands(held), [['paper', ['read']]]);
            }),
        );
    });
});
