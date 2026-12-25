import { assert, describe, it, layer } from '@effect/vitest';
import { assertSome } from '@effect/vitest/utils';
import { Usage } from '@rasm/shell/programs/usage';
import { Shell } from '@rasm/shell/shell';
import { Dialect } from '@rasm/shell/syntax/dialect';
import { Array, Effect, FileSystem, Formatter, Layer, Option, PlatformError, Result, Schema, Struct } from 'effect';
import { ChildProcessSpawner } from 'effect/process';
import { processor } from 'sh-syntax/sync';

// --- [OPERATIONS] ----------------------------------------------------------------------

const decode = Schema.decodeUnknownSync(Usage);
const encode = Schema.encodeSync(Usage);

// --- [FIXTURES] ------------------------------------------------------------------------

const programs: Parameters<typeof Shell.make>[0]['programs'] = [
    {
        name: 'paint',
        flags: '-a -b -o|--output= --mode[=] -x=...',
        inherited: '-g|--global',
        abbreviates: true,
        values: { '-o': { roles: ['write'] }, '-x': { roles: ['command'], terminators: [';', '+'] } },
        operands: [{ roles: ['read'], count: 'rest' }],
        commands: [{ name: 'mix', flags: '-m', operands: [{ roles: ['write'], count: 'rest' }] }],
    },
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

// --- [TESTS] ---------------------------------------------------------------------------

describe('usage', () => {
    it.each([
        { flags: '-a|--all -a=', inherited: '' },
        { flags: '-a|--all', inherited: '-a=' },
    ])('refuses a spelling shared between flags $flags and inherited $inherited', ({ flags, inherited }) => {
        const result = Schema.decodeResult(Usage)({ name: 'paint', flags, inherited });
        assert.include(Result.match(result, { onFailure: ({ message }) => message, onSuccess: Formatter.format }), 'each spelling belongs to one flag');
    });

    it('encodes back to the row it was decoded from, without default fields', () => {
        const row: typeof Usage.Encoded = {
            name: 'paint',
            aliases: ['draw'],
            flags: '-a -o|--output=',
            inherited: '-g|--global',
            values: { '-o': { roles: ['write'], isRecursive: true } },
            operands: [{ roles: ['read'], count: 'rest', when: ['-a'], unless: ['--global'] }],
            input: { roles: ['read'] },
            output: { roles: ['write'] },
            abbreviates: true,
            interspersed: 0,
            commands: [{ name: 'mix', flags: '--mode[=]' }],
        };
        assert.deepStrictEqual(encode(decode(row)), row);
    });

    it('joins flags sharing a spelling under the later arity, and drops a local flag a persistent one spells', () => {
        const usage = Usage.from({
            name: 'paint',
            flags: [
                { arity: 'none', spellings: ['-a', '--all'] },
                { arity: 'one', spellings: ['--all', '--every'] },
                { arity: 'none', spellings: ['-v'] },
            ],
            inherited: [{ arity: 'one', spellings: ['-v', '--verbose'] }],
        });
        assert.deepStrictEqual(encode(usage), { name: 'paint', flags: '--all|--every|-a=', inherited: '-v|--verbose=' });
    });

    it.each([
        { spelling: '--out', expected: ['--out'] },
        { spelling: '--outp', expected: ['--output', '-o'] },
        { spelling: '--ou', expected: undefined },
        { spelling: '--col', expected: ['--color', '--colour'] },
        { spelling: '--col', abbreviates: false, expected: undefined },
        { spelling: '-s', expected: undefined },
        { spelling: '--', expected: undefined },
        { spelling: '--', flags: '--verbose= -v', expected: ['--verbose'] },
    ])('resolves $spelling to its exact flag or the only long flag it begins', ({ spelling, expected, abbreviates = true, flags = '--out --output|-o= --color|--colour -single' }) => {
        assert.deepStrictEqual<readonly string[] | undefined>(
            decode({ name: 'paint', abbreviates, flags })
                .flag(spelling)
                .pipe(Option.map(Struct.get('spellings')), Option.getOrUndefined),
            expected,
        );
    });

    it('merges a later row over flag arities, aliases, subcommands, operands, and policies', () => {
        const merged = decode({ name: 'paint', aliases: ['draw'], flags: '-o|--output=', inherited: '-v|--verbose', abbreviates: true, commands: [{ name: 'blend', flags: '-a', operands: [{ roles: ['read'] }] }] }).merge(
            decode({ name: 'paint', aliases: ['draw', 'sketch'], flags: '--output --verbose=', abbreviates: false, commands: [{ name: 'blend', aliases: ['mix'], flags: '-b', operands: [{ roles: ['write'] }] }] }),
        );
        const blend = Option.getOrThrow(merged.command('mix'));
        assert.deepStrictEqual(merged.aliases, ['draw', 'sketch']);
        assert.deepStrictEqual(
            ['-o', '--output', '-v', '--verbose'].map((spelling) => Option.map(merged.flag(spelling), Struct.get('arity'))),
            [Option.some('one'), Option.some('none'), Option.some('none'), Option.some('one')],
        );
        assert.deepStrictEqual(merged.inherited.flatMap(Struct.get('spellings')).toSorted(), ['--verbose', '-v']);
        assert.deepStrictEqual(blend.flags.flatMap(Struct.get('spellings')).toSorted(), ['-a', '-b']);
        assert.deepStrictEqual(Option.map(blend.operands, Array.map(Struct.get('roles'))), Option.some([['write' as const]]));
        assertSome(blend.abbreviates, false);
    });

    it('reaches a subcommand by alias with the persistent flags its own flags leave', () => {
        const child = decode({ name: 'paint', flags: '--local', inherited: '--global|-g --format|-f=', commands: [{ name: 'blend', aliases: ['mix'], flags: '-f' }] }).command('mix');
        assert.deepStrictEqual(
            ['-g', '-f', '--format', '--local'].map((spelling) =>
                child.pipe(
                    Option.flatMap((usage) => usage.flag(spelling)),
                    Option.map(Struct.get('arity')),
                    Option.getOrUndefined,
                ),
            ),
            ['none', 'none', undefined, undefined],
        );
    });

    it.each([
        { parent: { abbreviates: true, interspersed: 0 }, own: {}, expected: { abbreviates: true, interspersed: 0 } },
        { parent: { abbreviates: true, interspersed: 0 }, own: { abbreviates: false }, expected: { abbreviates: false, interspersed: 0 } },
        { parent: { abbreviates: false, interspersed: 0 }, own: { interspersed: 1 }, expected: { abbreviates: false, interspersed: 1 } },
    ])('gives a subcommand of $parent that states $own the policies $expected', ({ parent, own, expected }) => {
        const usage = decode({ name: 'paint', ...parent, commands: [{ name: 'mix', ...own }] });
        const policies = Option.map(usage.command('mix'), ({ abbreviates, interspersed }) => ({ abbreviates, interspersed }));
        assert.deepStrictEqual(policies, Option.some({ abbreviates: Option.some(expected.abbreviates), interspersed: Option.some(expected.interspersed) }));
    });
});

layer(
    Shell.layer({ processor, programs }).pipe(
        Layer.provide(
            Layer.merge(
                FileSystem.layerNoop({}),
                Layer.succeed(
                    ChildProcessSpawner.ChildProcessSpawner,
                    ChildProcessSpawner.make(() => PlatformError.systemError({ _tag: 'NotFound', module: 'ChildProcess', method: 'spawn' })),
                ),
            ),
        ),
    ),
)('arguments', (suite) => {
    suite.effect.each([
        { source: 'paint -aboink paper', flags: [['-a'], ['-b'], ['-o', 'ink']], operands: [['paper', 'read']] },
        { source: 'paint --out=ink paper', flags: [['--out', 'ink']], operands: [['paper', 'read']] },
        { source: 'paint --output="pre$$.png" paper', flags: [['--output', 'pre*.png']], operands: [['paper', 'read']] },
        { source: 'paint -o"$$.png" paper', flags: [['-o', '*.png']], operands: [['paper', 'read']] },
        { source: 'paint --mode=fast paper', flags: [['--mode', 'fast']], operands: [['paper', 'read']] },
        { source: 'paint --mode paper', flags: [['--mode']], operands: [['paper', 'read']] },
        {
            source: 'paint paper -a -- -b',
            flags: [['-a']],
            operands: [
                ['paper', 'read'],
                ['-b', 'read'],
            ],
        },
        { source: 'paint mix -g -m canvas', subcommands: ['mix'], flags: [['-g'], ['-m']], operands: [['canvas', 'write']] },
        {
            source: 'paint paper mix',
            flags: [],
            operands: [
                ['paper', 'read'],
                ['mix', 'read'],
            ],
        },
        { source: 'paint -- mix', flags: [], operands: [['mix', 'read']] },
        { source: String.raw`paint -x cmd arg \; tail`, flags: [['-x', 'cmd', 'arg']], operands: [['tail', 'read']] },
        { source: 'paint --mystery paper', ambiguous: true, flags: [['--mystery']], operands: [['paper', 'read']] },
        { source: 'paint --mystery -a', flags: [['--mystery'], ['-a']], operands: [] },
        { source: 'paint --mystery=val paper', flags: [['--mystery', 'val']], operands: [['paper', 'read']] },
        { source: 'paint -az paper', ambiguous: true, flags: [['-a'], ['-z']], operands: [['paper', 'read']] },
        { source: 'guarded paper', flags: [], operands: [['paper', 'read']] },
        { source: 'guarded -w paper', flags: [['-w']], operands: [['paper', 'write']] },
        { source: 'guarded --write --dry-run paper', flags: [['--write'], ['--dry-run']], operands: [['paper']] },
        {
            source: 'runner -a A=1 B=2 cmd C=3 -a',
            flags: [['-a']],
            operands: [
                ['A=1', 'assignment'],
                ['B=2', 'assignment'],
                ['cmd', 'command'],
                ['C=3', 'command'],
                ['-a', 'command'],
            ],
        },
    ])(
        'binds $source to flags $flags and operands $operands',
        Effect.fnUntraced(function* ({ source, flags, operands, subcommands = [], ambiguous = false }) {
            const script = yield* Effect.flatMap(Shell, (shell) => shell.parse(source, { dialect: Dialect.of('sh', { environment: {} }), cwd: '/' }));
            const bound = Option.map(Array.head(yield* script.invocations), Struct.get('arguments'));
            const spell = ({ field }: Option.Option.Value<typeof bound>['subcommands'][number]) => Option.getOrElse(field.text, () => `${field.prefix}*${field.suffix}`);
            assert.deepStrictEqual(
                Option.map(bound, (boundArguments) => ({
                    subcommands: boundArguments.subcommands.map(spell),
                    flags: boundArguments.flags.map(({ spelling, values }) => [spelling, ...values.map(spell)]),
                    operands: boundArguments.operands.map(({ word, roles }) => [spell(word), ...roles]),
                    ambiguous: boundArguments.ambiguous,
                })),
                Option.some({ subcommands, flags, operands, ambiguous }),
            );
        }),
    );
});
