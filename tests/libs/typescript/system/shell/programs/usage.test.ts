import { assert, describe, it } from '@effect/vitest';
import { assertEquals, assertSome, assertTrue } from '@effect/vitest/utils';
import { Usage } from '@rasm/shell/programs/usage';
import { Option, Result, Schema, Struct } from 'effect';

// --- [OPERATIONS] ----------------------------------------------------------------------

const decode = Schema.decodeUnknownSync(Usage);
const decodeResult = Schema.decodeUnknownResult(Usage);
const encode = Schema.encodeSync(Usage);

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('usage', () => {
    it.each([
        { name: 'across local and inherited flags', input: { name: 'paint', flags: [['none', '-a', '--all']], inherited: [['one', '-a']] } },
        {
            name: 'within local flags',
            input: {
                name: 'paint',
                flags: [
                    ['none', '-a'],
                    ['one', '-a', '--all'],
                ],
            },
        },
    ])('rejects duplicate flag spellings $name', ({ input }) => {
        const result = decodeResult(input);
        assertTrue(Result.isFailure(result));
        assert.include(result.failure.message, 'each spelling belongs to one flag');
    });

    it('round-trips encoded usage while omitting default fields on encode', () => {
        const encoded = {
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
        } satisfies typeof Usage.Encoded;
        const decoded = decode(encoded);
        const reencoded = encode(decoded);
        assert.deepStrictEqual(reencoded, encoded);
        assertEquals(decode(reencoded), decoded);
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
        { spelling: '-s', abbreviates: true, expected: Option.none() },
        { spelling: '--', abbreviates: true, expected: Option.none() },
    ] satisfies readonly { readonly spelling: string; readonly abbreviates: boolean; readonly expected: Option.Option<Usage['flags'][number]['spellings']> }[])('resolves $spelling with abbreviates=$abbreviates only to an exact or unique long prefix', ({ spelling, abbreviates, expected }) => {
        const usage = decode({
            name: 'paint',
            abbreviates,
            flags: [
                ['none', '--out'],
                ['one', '--output', '-o'],
                ['none', '--color', '--colour'],
                ['none', '-single'],
            ],
        });
        assert.deepStrictEqual(Option.map(usage.flag(spelling), Struct.get('spellings')), expected);
    });

    it('does not match bare double-dash even when only one long flag exists', () => {
        const single = decode({ name: 'tool', abbreviates: true, flags: [['none', '--verbose']] });
        assert.deepStrictEqual([single.flag('--'), Option.map(single.flag('--v'), Struct.get('spellings'))], [Option.none(), Option.some(['--verbose'])]);
    });

    it('overlays flag arity by spelling while preserving unaffected aliases and inherited flags', () => {
        const merged = decode({ name: 'paint', flags: [['one', '-o', '--output']], inherited: [['none', '-v', '--verbose']], aliases: ['draw'] }).merge(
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

    it('merges matching subcommands and overrides slot and parser-policy values', () => {
        const merged = decode({ name: 'paint', abbreviates: true, commands: [{ name: 'blend', flags: [['none', '-a']], operands: [{ roles: ['read'] }] }] }).merge(decode({ name: 'paint', abbreviates: false, commands: [{ name: 'blend', aliases: ['mix'], flags: [['none', '-b']], operands: [{ roles: ['write'] }] }] }));
        const blend = Option.getOrThrow(merged.command('mix'));
        assert.deepStrictEqual(blend.flags.flatMap(Struct.get('spellings')).toSorted(), ['-a', '-b']);
        assert.deepStrictEqual(Option.getOrThrow(blend.operands).map(Struct.get('roles')), [['write']]);
        assertSome(blend.abbreviates, false);
    });

    it('inherits persistent flags and parser policies through a child alias while letting child local flags and policies override them', () => {
        const parent = decode({
            name: 'paint',
            abbreviates: true,
            interspersed: false,
            flags: [['none', '--local']],
            inherited: [
                ['none', '--global', '-g'],
                ['one', '--format', '-f'],
            ],
            commands: [
                {
                    name: 'blend',
                    aliases: ['mix'],
                    interspersed: true,
                    flags: [
                        ['none', '--child'],
                        ['none', '-f'],
                    ],
                },
            ],
        });
        const child = Option.getOrThrow(parent.command('mix'));
        assert.strictEqual(child.name, 'blend');
        assert.deepStrictEqual(
            ['--glo', '--child', '--local', '--format'].map((spelling) => child.flag(spelling).pipe(Option.map(Struct.get('spellings')), Option.getOrUndefined)),
            [['--global', '-g'], ['--child'], undefined, undefined],
        );
        assertSome(Option.map(child.flag('-f'), Struct.get('arity')), 'none');
        assertSome(child.abbreviates, true);
        assertSome(child.interspersed, true);
    });
});
