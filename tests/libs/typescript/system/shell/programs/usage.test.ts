import { assert, describe, it, layer } from '@effect/vitest';
import { assertSome, assertTrue } from '@effect/vitest/utils';
import { Usage } from '@rasm/shell/programs/usage';
import { Shell } from '@rasm/shell/shell';
import { Dialect } from '@rasm/shell/syntax/dialect';
import { Array, Effect, FileSystem, Layer, Option, PlatformError, Record, Result, Schema, Struct } from 'effect';
import { ChildProcessSpawner } from 'effect/process';
import { processor } from 'sh-syntax/sync';

// --- [CONSTANTS] -----------------------------------------------------------------------

const programs: Parameters<typeof Shell.make>[0]['programs'] = [
    {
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
    },
    {
        name: 'guarded',
        flags: [
            ['none', '-w', '--write'],
            ['none', '--dry-run'],
        ],
        operands: [
            { roles: ['read'], unless: ['--write'] },
            { roles: ['write'], when: ['--write'], unless: ['--dry-run'] },
        ],
    },
    {
        name: 'runner',
        flags: [['none', '-a']],
        interspersed: false,
        operands: [
            { roles: ['assignment'], count: 'rest' },
            { roles: ['command'], count: 'rest' },
        ],
    },
];

// --- [OPERATIONS] ----------------------------------------------------------------------

const decode = Schema.decodeUnknownSync(Usage);

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('usage', () => {
    it.each([
        {
            flags: [
                ['none', '-a', '--all'],
                ['one', '-a'],
            ],
            inherited: [],
        },
        { flags: [['none', '-a', '--all']], inherited: [['one', '-a']] },
    ])('refuses a spelling shared between flags $flags and inherited $inherited', ({ flags, inherited }) => {
        const result = Schema.decodeUnknownResult(Usage)({ name: 'paint', flags, inherited });
        assertTrue(Result.isFailure(result));
        assert.include(result.failure.message, 'each spelling belongs to one flag');
    });

    it('encodes back to the row it was decoded from, without default fields', () => {
        const row: typeof Usage.Encoded = {
            name: 'paint',
            aliases: ['draw'],
            flags: [
                ['none', '-a'],
                ['one', '-o', '--output'],
            ],
            inherited: [['none', '-g', '--global']],
            values: { '-o': { roles: ['write'], tree: true } },
            operands: [{ roles: ['read'], count: 'rest', when: ['-a'], unless: ['--global'] }],
            input: { roles: ['read'] },
            output: { roles: ['write'] },
            abbreviates: true,
            interspersed: false,
            commands: [{ name: 'mix', flags: [['optional', '--mode']] }],
        };
        assert.deepStrictEqual(Schema.encodeSync(Usage)(decode(row)), row);
    });

    it('joins flags sharing a spelling under the later arity, and drops a local flag a persistent one spells', () => {
        const usage = Usage.from({
            name: 'paint',
            flags: [Usage.Flag.make({ arity: 'none', spellings: ['-a', '--all'] }), Usage.Flag.make({ arity: 'one', spellings: ['--all', '--every'] }), Usage.Flag.make({ arity: 'none', spellings: ['-v'] })],
            inherited: [Usage.Flag.make({ arity: 'one', spellings: ['-v', '--verbose'] })],
        });
        assert.deepStrictEqual([usage.flags, usage.inherited], [[Usage.Flag.make({ arity: 'one', spellings: ['--all', '--every', '-a'] })], [Usage.Flag.make({ arity: 'one', spellings: ['-v', '--verbose'] })]]);
    });

    it.each([
        { spelling: '--out', expected: ['--out'] },
        { spelling: '--outp', expected: ['--output', '-o'] },
        { spelling: '--ou', expected: undefined },
        { spelling: '--col', expected: ['--color', '--colour'] },
        { spelling: '--col', abbreviates: false, expected: undefined },
        { spelling: '-s', expected: undefined },
        { spelling: '--', expected: undefined },
        {
            spelling: '--',
            flags: [
                ['one', '--verbose'],
                ['none', '-v'],
            ],
            expected: ['--verbose'],
        },
    ])(
        'resolves $spelling to its exact flag or the only long flag it begins',
        ({
            spelling,
            expected,
            abbreviates = true,
            flags = [
                ['none', '--out'],
                ['one', '--output', '-o'],
                ['none', '--color', '--colour'],
                ['none', '-single'],
            ],
        }) => {
            assert.deepStrictEqual<readonly string[] | undefined>(
                decode({ name: 'paint', abbreviates, flags })
                    .flag(spelling)
                    .pipe(Option.map(Struct.get('spellings')), Option.getOrUndefined),
                expected,
            );
        },
    );

    it('merges a later row over flag arities, aliases, subcommands, operands, and policies', () => {
        const merged = decode({ name: 'paint', aliases: ['draw'], flags: [['one', '-o', '--output']], inherited: [['none', '-v', '--verbose']], abbreviates: true, commands: [{ name: 'blend', flags: [['none', '-a']], operands: [{ roles: ['read'] }] }] }).merge(
            decode({
                name: 'paint',
                aliases: ['draw', 'sketch'],
                flags: [
                    ['none', '--output'],
                    ['one', '--verbose'],
                ],
                abbreviates: false,
                commands: [{ name: 'blend', aliases: ['mix'], flags: [['none', '-b']], operands: [{ roles: ['write'] }] }],
            }),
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
        const child = decode({
            name: 'paint',
            flags: [['none', '--local']],
            inherited: [
                ['none', '--global', '-g'],
                ['one', '--format', '-f'],
            ],
            commands: [{ name: 'blend', aliases: ['mix'], flags: [['none', '-f']] }],
        }).command('mix');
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

    it.each(
        Array.cartesianWith(
            ['abbreviates', 'interspersed'] as const,
            [
                { parent: true, own: [], expected: true },
                { parent: false, own: [], expected: false },
                { parent: true, own: [false], expected: false },
                { parent: false, own: [true], expected: true },
            ],
            (policy, row) => ({ policy, ...row }),
        ),
    )('gives a subcommand $policy=$expected from its parent $parent and its own $own', ({ policy, parent, own, expected }) => {
        const usage = decode({ name: 'paint', [policy]: parent, commands: [{ name: 'mix', ...Record.fromEntries(own.map((held) => [policy, held])) }] });
        assert.deepStrictEqual(Option.flatMap(usage.command('mix'), Struct.get(policy)), Option.some(expected));
    });
});

layer(
    Layer.effect(Shell, Shell.make({ processor, programs })).pipe(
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
            const script = yield* Effect.flatMap(Shell, (shell) => shell.read(source, { dialect: Dialect.posix('sh', {}), cwd: '/' }));
            const bound = Option.map(Array.head(yield* script.invocations), Struct.get('arguments'));
            const spell = ({ field }: Option.Option.Value<typeof bound>['subcommands'][number]) => Option.getOrElse(field.text, () => `${field.prefix}*${field.suffix}`);
            assert.deepStrictEqual(
                Option.map(bound, (held) => ({ subcommands: held.subcommands.map(spell), flags: held.flags.map(({ spelling, values }) => [spelling, ...values.map(spell)]), operands: held.operands.map(({ word, roles }) => [spell(word), ...roles]), ambiguous: held.ambiguous })),
                Option.some({ subcommands, flags, operands, ambiguous }),
            );
        }),
    );
});
