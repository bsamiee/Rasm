import { assert, layer } from '@effect/vitest';
import type { Invocation } from '@rasm/shell/analysis/invocation';
import { Shell } from '@rasm/shell/shell';
import { Array, Effect, Layer, Match, Option, Struct } from 'effect';
import { processor } from 'sh-syntax/sync';
import { InstalledDialects } from '#/installed-dialects';
import { RealShell } from '#/real-shell';

// --- [OPERATIONS] ----------------------------------------------------------------------

const formatPaths = (fields: Invocation['writes']) => fields.map((field) => Option.getOrElse(field.text, () => `${field.prefix}*`));
const customPrograms = Shell.make({ processor, programs: [{ name: 'nx', flags: [['one', '--outputs']], values: { '--outputs': { roles: ['write'] } } }] });

// --- [COMPOSITION] ---------------------------------------------------------------------

layer(Layer.effectContext(InstalledDialects.open), { excludeTestServices: true })('signatures', (it) => {
    it.layer(Layer.effect(Shell, customPrograms))('program roles', (roles) => {
        roles.effect.each([
            { source: 'rm -r a', reads: [], writes: [], deletes: ['/a', '/a/*'] },
            { source: 'cp -t d a', reads: ['/a'], writes: ['/d'], deletes: [] },
            { source: 'sed -i.bak -e s/x/y/ f', reads: ['/f'], writes: ['/f'], deletes: [] },
            { source: 'git rm --cached x', reads: ['/x'], writes: [], deletes: [] },
            { source: 'git -C /r rm x', reads: [], writes: [], deletes: ['/x'] },
            { source: 'nx run a --outputs o', reads: [], writes: ['/o'], deletes: [] },
        ])(
            'classifies reads, writes, and deletes for $source',
            Effect.fnUntraced(function* ({ source, reads, writes, deletes }) {
                const [shell, { named }] = yield* Effect.all([Shell, InstalledDialects]);
                const [first] = yield* Effect.flatMap(shell.read(source, { dialect: named.bash, cwd: '/' }), Struct.get('invocations'));
                assert.deepStrictEqual<unknown>({ reads: formatPaths(first?.reads ?? []), writes: formatPaths(first?.writes ?? []), deletes: formatPaths(first?.arguments.effects.deletes ?? []) }, { reads, writes, deletes });
            }),
        );
    });

    it.effect.each([
        { source: 'xargs rm', commands: [['rm', '<Input>']] },
        { source: 'xargs -I X mv X X.bak', commands: [['mv', '<Input>', '<Input>.bak']] },
        { source: 'parallel gzip', commands: [['gzip', '<Input>']] },
        { source: 'parallel mv {} {.}.gz', commands: [['mv', '<Input>', '<Input>.gz']] },
        { source: "parallel echo {1} {#} '{= uc =}'", commands: [['echo', '<Input>', '<Input>', '<Input>']] },
        { source: 'parallel -I X echo {} {.} X', commands: [['echo', '{}', '<Input>', '<Input>']] },
        { source: 'parallel echo {..}', commands: [['echo', '{..}', '<Input>']] },
        { source: "parallel --plus echo {..} {+/} '{:-x}' '{/a/b}' {##}", commands: [['echo', '<Input>', '<Input>', '<Input>', '<Input>', '<Input>']] },
        { source: 'fd -x echo {{}}', commands: [['echo', '{}', '<Input>']] },
        { source: 'fd -x echo {{x}}.{/} {}} }}{}', commands: [['echo', '{x}.<Input>', '{}', '}<Input>']] },
        { source: 'fd -x rm', commands: [['rm', '<Input>']] },
        {
            source: String.raw`fd -x echo {//}/x \; -X rm {/}`,
            commands: [
                ['echo', '<Input>/x'],
                ['rm', '<Input>'],
            ],
        },
        { source: 'find d -exec rm {} +', commands: [['rm', '<Input>']] },
    ])(
        'expands placeholder tokens or appends input for inner commands in $source',
        Effect.fnUntraced(function* ({ source, commands }) {
            const [shell, { named }] = yield* Effect.all([Shell, InstalledDialects]);
            const [first] = yield* Effect.flatMap(shell.read(source, { dialect: named.bash, cwd: '/' }), Struct.get('invocations'));
            assert.deepStrictEqual(
                (first?.inner ?? []).map(({ words }) => words.map(({ field }) => field.pieces.map((piece) => Match.valueTags(piece, { Text: ({ text }) => text, Wild: ({ text }) => text, Secret: () => '<Secret>', Unknown: ({ origin }) => `<${origin._tag}>` })).join(''))),
                commands,
            );
        }),
    );

    it.effect.each(['', '-s', '-e', '--version', '--help', '-c :', 'x.sh'])(
        'predicts stdin script execution under bash %s matching the real shell',
        Effect.fnUntraced(function* (given) {
            const [{ read }, realShell, { named }] = yield* Effect.all([Shell, RealShell, InstalledDialects]);
            const source = `${yield* realShell.locate('bash')} ${given}`;
            const [invocations, { records }] = yield* Effect.all([Effect.flatMap(read(source, { dialect: named.bash, cwd: '/' }), Struct.get('invocations')), realShell.run(['/bin/sh', '-c', `echo rec | ${source}`])]);
            assert.strictEqual(
                invocations.some(({ arguments: bound }) => Option.isSome(bound.input)),
                Array.isReadonlyArrayNonEmpty(records),
            );
        }),
    );
});
