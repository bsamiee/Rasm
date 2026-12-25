import { layer } from '@effect/platform-node/NodeServices';
import { assert, it } from '@effect/vitest';
import type { Field } from '@rasm/shell/evaluation/field';
import { manifest } from '@rasm/shell/programs/catalog/manifest';
import { Shell } from '@rasm/shell/shell';
import { Dialect } from '@rasm/shell/syntax/dialect';
import { Array, Effect, FileSystem, Formatter, Match, Option, Order, Path, Result, Struct, UndefinedOr } from 'effect';
import { ChildProcess, ChildProcessSpawner } from 'effect/process';
import { processor } from 'sh-syntax/sync';
import { InstalledDialects } from '#/installed-dialects';
import { InstalledShell } from '#/installed-shell';

// --- [OPERATIONS] ----------------------------------------------------------------------

const spell = (field: Field) => field.pieces.map((piece) => Match.valueTags(piece, { Text: ({ text }) => text, Glob: ({ text }) => text, Secret: () => '<Secret>', Unknown: ({ origins }) => `<${[...origins].map(Struct.get('_tag')).join('|')}>` })).join('');

// --- [FIXTURES] ------------------------------------------------------------------------

const readBeside = Effect.fnUntraced(function* (source: string, carapace?: { readonly program: string; readonly body: string; readonly version?: string | undefined; readonly groups?: readonly string[] | undefined; readonly mode?: number | undefined }) {
    const [fs, path, spawner] = yield* Effect.all([FileSystem.FileSystem, Path.Path, ChildProcessSpawner.ChildProcessSpawner]);
    const folder = yield* fs.makeTempDirectoryScoped();
    yield* UndefinedOr.match(carapace, {
        onUndefined: () => Effect.void,
        onDefined: ({ program, version = 'carapace-bin 0.0.0', groups = ['common'], mode = 0o755, body }) =>
            fs
                .writeFileString(path.join(folder, 'carapace'), `#!/bin/sh\nprintf '%s\\n' "$*" >> '${folder}/calls'\ncase "$*" in --version) echo '${version}' ;; --list) echo '${Formatter.formatJson({ [program]: groups.map((group) => ({ group })) })}' ;; '${program} export') ${body} ;; esac\n`)
                .pipe(Effect.andThen(fs.chmod(path.join(folder, 'carapace'), mode))),
    });
    const placed = ChildProcessSpawner.make((command) => spawner.spawn(ChildProcess.isStandardCommand(command) ? ChildProcess.setEnv(command, { PATH: folder, HOME: folder }) : command));
    const shell = yield* Effect.provideService(Shell.make({ processor }), ChildProcessSpawner.ChildProcessSpawner, placed);
    const found = yield* shell.parse(source, { dialect: Dialect.of('sh', { environment: {} }), cwd: '/' }).pipe(Effect.flatMap(Struct.get('invocations')), Effect.map(Array.filter(({ contexts }) => contexts.length === 0)), Effect.result);
    const calls = yield* fs.readFileString(path.join(folder, 'calls')).pipe(Effect.orElseSucceed(() => ''));
    return { found, calls: calls.split('\n').slice(0, -1).toSorted() };
}, Effect.scoped);

// --- [TESTS] ---------------------------------------------------------------------------

it.layer(layer, { excludeTestServices: true })('carapace', (suite) => {
    suite.effect.each([
        {
            name: 'reads the carried catalog with no carapace installed',
            source: 'rm -R -W x; git commit -S x',
            expected: Result.succeed([
                [['--recursive', '-R', '-r'], ['-W'], ['--gpg-sign', '-S']],
                ['x', 'x'],
            ]),
            calls: [],
        },
        { name: 'reads the carried catalog beside the carapace it was exported from', carapace: { program: 'rm', ...manifest, body: 'exit 3' }, source: 'rm -W x', expected: Result.succeed([[['-W']], ['x']]), calls: ['--list', '--version'] },
        {
            name: 'exports from a carapace of another version under the built-in signature',
            carapace: { program: 'rm', body: `echo '{"Name":"rm","LocalFlags":[{"Shorthand":"Z","Type":"bool"}]}'` },
            source: 'rm -Z -r x',
            expected: Result.succeed([[['-Z'], ['--recursive', '-R', '-r']], ['x']]),
            calls: ['--list', '--version', 'rm export'],
        },
        {
            name: 'exports from a carapace of the same version with other completer groups',
            carapace: { program: 'rm', version: manifest.version, body: `echo '{"Name":"rm","LocalFlags":[{"Shorthand":"Z","Type":"bool"}]}'` },
            source: 'rm -Z x',
            expected: Result.succeed([[['-Z']], ['x']]),
            calls: ['--list', '--version', 'rm export'],
        },
        {
            name: 'gives a value to each pflag type but switches, optional under NoOptDefVal',
            carapace: { program: 'rm', body: `echo '{"Name":"rm","LocalFlags":[{"Shorthand":"Y","Type":"boolfunc","NoOptDefVal":"true"},{"Shorthand":"Z","Type":"ipNet"},{"Longhand":"mode","Type":"string","NoOptDefVal":"auto"}]}'` },
            source: 'rm -YZ v --mode=fast --mode x',
            expected: Result.succeed([[['-Y'], ['-Z'], ['--mode'], ['--mode']], ['x']]),
            calls: ['--list', '--version', 'rm export'],
        },
        { name: 'reads the carried catalog for a program the installed carapace does not list', carapace: { program: 'mv', body: 'exit 3' }, source: 'env -C /srv rm x', expected: Result.succeed([[['--chdir', '-C']], ['rm', 'x'], ['rm', 'x']]), calls: ['--list', '--version'] },
        { name: 'keeps the built-in signature under an empty export', carapace: { program: 'rm', body: 'echo' }, source: 'rm -r x', expected: Result.succeed([[['--recursive', '-R', '-r']], ['x']]), calls: ['--list', '--version', 'rm export'] },
        { name: 'fails naming an export that exits nonzero', carapace: { program: 'rm', body: 'echo refused >&2; exit 3' }, source: 'rm x', expected: Result.fail('Unavailable carapace rm export'), calls: ['--list', '--version', 'rm export'] },
        { name: 'fails naming an export of malformed JSON', carapace: { program: 'rm', body: "echo '{not json'" }, source: 'rm x', expected: Result.fail('Unavailable carapace rm export'), calls: ['--list', '--version', 'rm export'] },
        { name: 'fails naming an export of a flag without spellings', carapace: { program: 'rm', body: `echo '{"Name":"rm","LocalFlags":[{"Type":"bool"}]}'` }, source: 'rm x', expected: Result.fail('Unavailable carapace rm export'), calls: ['--list', '--version', 'rm export'] },
        { name: 'fails on a carapace it may not execute', carapace: { program: 'rm', mode: 0o644, body: ':' }, source: 'rm x', expected: Result.fail('Unavailable carapace --version --list'), calls: [] },
        {
            name: 'replaces the BSD xargs -J token',
            carapace: { program: 'xargs', body: `echo '{"Name":"xargs","LocalFlags":[{"Shorthand":"J","Type":"string"}]}'` },
            source: 'xargs -J X rec before X after',
            expected: Result.succeed([[['-J']], ['rec', 'before', 'X', 'after'], ['rec', 'before', '<Input>', 'after']]),
            calls: ['--list', '--version', 'xargs export'],
        },
        {
            name: 'appends input to a BSD xargs command without its -J token',
            carapace: { program: 'xargs', body: `echo '{"Name":"xargs","LocalFlags":[{"Shorthand":"J","Type":"string"}]}'` },
            source: 'xargs -J X rec hi',
            expected: Result.succeed([[['-J']], ['rec', 'hi'], ['rec', 'hi', '<Input>']]),
            calls: ['--list', '--version', 'xargs export'],
        },
    ])(
        '$name',
        Effect.fnUntraced(function* ({ source, carapace, expected, calls }) {
            const { found, calls: made } = yield* readBeside(source, carapace);
            assert.deepStrictEqual<unknown>(
                [
                    Result.mapBoth(found, {
                        onFailure: ({ reason, subject }) => `${reason._tag} ${subject}`,
                        onSuccess: (invocations) => [
                            invocations.flatMap((invocation) => invocation.arguments.flags.map(({ spellings }) => Array.sort(spellings, Order.String))),
                            invocations.flatMap((invocation) => invocation.arguments.operands.map(({ word }) => spell(word.field))),
                            ...invocations.flatMap(({ inner }) => inner.map(({ words }) => words.map(({ field }) => spell(field)))),
                        ],
                    }),
                    made,
                ],
                [expected, calls],
            );
        }),
    );

    suite.effect(
        'doubts an xargs -J the installed program does not declare',
        Effect.fnUntraced(function* () {
            const { found } = yield* readBeside('xargs -J X rec before X after', { program: 'xargs', body: `echo '{"Name":"xargs","LocalFlags":[{"Shorthand":"I","Type":"string"}]}'` });
            assert.deepStrictEqual(
                Result.map(
                    found,
                    Array.map(({ arguments: bound }) => [bound.ambiguous, bound.flags.map(({ spelling, values }) => [spelling, values.length])]),
                ),
                Result.succeed([[true, [['-J', 0]]]]),
            );
        }),
    );
});

it.layer(InstalledDialects.layer, { excludeTestServices: true })('signatures', (suite) => {
    suite.layer(Shell.layer({ processor, programs: [{ name: 'nx', flags: '--outputs=', values: { '--outputs': { roles: ['write'] } } }] }))('with a caller row', (extended) => {
        extended.effect.each([
            { source: 'rm -r a', reads: [], writes: [], deletes: ['/a', '/a/**'] },
            { source: 'cp -t d a', reads: ['/a'], writes: ['/d'], deletes: [] },
            { source: 'sed -i.bak -e s/x/y/ f', reads: ['/f'], writes: ['/f'], deletes: [] },
            { source: 'git rm --cached x', reads: ['/x'], writes: [], deletes: [] },
            { source: 'git -C /r rm x', reads: [], writes: [], deletes: ['/x'] },
            { source: 'nx run a --outputs o', reads: [], writes: ['/o'], deletes: [] },
            { source: '{ :; } > o', reads: [], writes: ['/o'], deletes: [] },
            { source: '> o', reads: [], writes: ['/o'], deletes: [] },
            { source: 'cat a >& o 2>&1', reads: ['/a'], writes: ['/o'], deletes: [] },
            { source: 'while :; do break; done < i', reads: ['/i'], writes: [], deletes: [] },
        ])(
            '$source reads $reads, writes $writes, deletes $deletes',
            Effect.fnUntraced(function* ({ source, reads, writes, deletes }) {
                const [shell, { named }] = yield* Effect.all([Shell, InstalledDialects]);
                const invocations = yield* Effect.flatMap(shell.parse(source, { dialect: named.bash, cwd: '/' }), Struct.get('invocations'));
                assert.deepStrictEqual({ reads: invocations.flatMap((invocation) => invocation.reads.map(spell)), writes: invocations.flatMap((invocation) => invocation.writes.map(spell)), deletes: invocations.flatMap((invocation) => invocation.deletes.map(spell)) }, { reads, writes, deletes });
            }),
        );
    });

    suite.effect.each([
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
        '$source runs $commands',
        Effect.fnUntraced(function* ({ source, commands }) {
            const [shell, { named }] = yield* Effect.all([Shell, InstalledDialects]);
            const invocations = yield* Effect.flatMap(shell.parse(source, { dialect: named.bash, cwd: '/' }), Struct.get('invocations'));
            assert.deepStrictEqual(
                invocations.flatMap(({ inner }) => inner.map(({ words }) => words.map(({ field }) => spell(field)))),
                commands,
            );
        }),
    );

    suite.effect.each(['', '-s', '-e', '--version', '--help', '-c :', 'x.sh'])(
        'bash %s reads its script from stdin exactly when the real shell does',
        Effect.fnUntraced(function* (given) {
            const [shell, installedShell, { named }] = yield* Effect.all([Shell, InstalledShell, InstalledDialects]);
            const source = `${yield* installedShell.locate('bash')} ${given}`;
            const [invocations, { records }] = yield* Effect.all([Effect.flatMap(shell.parse(source, { dialect: named.bash, cwd: '/' }), Struct.get('invocations')), installedShell.run(['/bin/sh', '-c', `echo rec | ${source}`])]);
            assert.strictEqual(
                invocations.some(({ arguments: bound }) => Option.isSome(bound.input)),
                Array.isReadonlyArrayNonEmpty(records),
            );
        }),
    );
});
