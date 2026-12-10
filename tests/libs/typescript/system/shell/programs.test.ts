import { assert, it } from '@effect/vitest';
import type { Invocation } from '@rasm/shell/analysis/invocation';
import { Shell } from '@rasm/shell/shell';
import { Array, Effect, FileSystem, Layer, Match, Option, Order, Path, Result, Schema, Struct } from 'effect';
import { ChildProcess, ChildProcessSpawner } from 'effect/process';
import { processor } from 'sh-syntax/sync';
import { Dialects } from '#/dialects';
import { Oracle } from '#/oracle';

// --- [OPERATIONS] ----------------------------------------------------------------------

const shown = (fields: Invocation['writes']) => fields.map((field) => Option.getOrElse(field.text, () => `${field.prefix}*`));
const spelled = ({ field }: Invocation['words'][number]) => field.pieces.map((piece) => Match.valueTags(piece, { Text: ({ text }) => text, Wild: ({ text }) => text, Secret: () => '<Secret>', Unknown: ({ origin }) => `<${origin._tag}>` })).join('');
const listing = Schema.encodeSync(Schema.fromJsonString(Schema.Record(Schema.String, Schema.Array(Schema.Struct({ group: Schema.String })))));
const release = Schema.fromJsonString(Schema.Struct({ version: Schema.String, groups: Schema.Array(Schema.String) }));
const exported = (program: string, body: string, { version, groups = ['fixture'] }: { readonly version: string; readonly groups?: readonly string[] }) => `case "$*" in --version) echo '${version}' ;; --list) echo '${listing({ [program]: groups.map((group) => ({ group })) })}' ;; '${program} export') ${body} ;; esac`;
const carried = Effect.gen(function* () {
    const [fs, path] = yield* Effect.all([FileSystem.FileSystem, Path.Path]);
    const file = yield* path.fromFileUrl(new URL('programs/catalog/chunk1.json', import.meta.resolve('@rasm/shell/package.json')));
    return yield* fs.readFileString(file).pipe(Effect.flatMap(Schema.decodeEffect(release)));
});
const customPrograms = Shell.make({ processor, programs: [{ name: 'nx', flags: [['one', '--outputs']], values: { '--outputs': { roles: ['write'] } } }] });
const withCarapace = Effect.fnUntraced(function* (stand: Option.Option<string>) {
    const [fs, path, spawner] = yield* Effect.all([FileSystem.FileSystem, Path.Path, ChildProcessSpawner.ChildProcessSpawner]);
    const folder = yield* fs.makeTempDirectoryScoped();
    yield* stand.pipe(
        Option.map((body) => Effect.andThen(fs.writeFileString(path.join(folder, 'carapace'), `#!/bin/sh\nprintf '%s\\n' "$*" >> "\${0%/*}/calls"\n${body}\n`), fs.chmod(path.join(folder, 'carapace'), 0o755))),
        Effect.transposeOption,
    );
    const placed = ChildProcessSpawner.make((command) => spawner.spawn(ChildProcess.isStandardCommand(command) ? ChildProcess.setEnv(command, { PATH: folder, HOME: folder }) : command));
    const shell = yield* Effect.provideService(Shell.make({ processor }), ChildProcessSpawner.ChildProcessSpawner, placed);
    const calls = Effect.orElseSucceed(fs.readFileString(path.join(folder, 'calls')), () => '').pipe(Effect.map((lines) => lines.split('\n').filter((line) => line !== '')));
    return { shell, calls };
});

// --- [COMPOSITION] ---------------------------------------------------------------------

it.layer(Dialects.layer, { excludeTestServices: true })('programs', (suite) => {
    suite.effect.each([
        {
            case: 'no carapace on PATH reads the carried rows',
            stand: Effect.succeedNone,
            source: 'rm -R -W x; git commit -S x',
            answer: Result.succeed([
                [['--recursive', '-R', '-r'], ['-W'], ['--gpg-sign', '-S']],
                ['x', 'x'],
            ]),
            calls: [],
        },
        { case: 'carapace at carried release reads carried rows', stand: Effect.map(carried, (pinned) => Option.some(exported('rm', 'exit 3', pinned))), source: 'rm -W x', answer: Result.succeed([[['-W']], ['x']]), calls: ['--version', '--list'] },
        {
            case: 'carapace at another release reads export',
            stand: Effect.succeedSome(exported('rm', `echo '{"Name":"rm","LocalFlags":[{"Shorthand":"Z","Type":"bool"}]}'`, { version: 'carapace-bin 0.0.0' })),
            source: 'rm -Z -r x',
            answer: Result.succeed([[['-Z'], ['--recursive', '-R', '-r']], ['x']]),
            calls: ['--version', '--list', 'rm export'],
        },
        {
            case: 'export flag of type outside pflag’s value-less ones takes value',
            stand: Effect.succeedSome(exported('rm', `echo '{"Name":"rm","LocalFlags":[{"Shorthand":"Y","Type":"boolfunc","NoOptDefVal":"true"},{"Shorthand":"Z","Type":"ipNet"}]}'`, { version: 'carapace-bin 0.0.0' })),
            source: 'rm -Y -Z v x',
            answer: Result.succeed([[['-Y'], ['-Z']], ['x']]),
            calls: ['--version', '--list', 'rm export'],
        },
        { case: 'failing export fails walk naming it', stand: Effect.succeedSome(exported('rm', 'echo refused >&2; exit 3', { version: 'carapace-bin 0.0.0' })), source: 'rm x', answer: Result.fail('Host carapace rm export'), calls: ['--version', '--list', 'rm export'] },
    ])(
        'binds a program by its live carapace export when the installed carapace differs from the carried rows, else by the carried rows, under the signature rows: $case',
        Effect.fnUntraced(function* ({ stand, source, answer, calls }) {
            const [{ shell, calls: invoked }, { named }] = yield* Effect.all([Effect.flatMap(stand, withCarapace), Dialects]);
            const found = yield* shell.read(source, { dialect: named.bash }).pipe(Effect.flatMap(Struct.get('invocations')), Effect.result);
            const ran = yield* invoked;
            const invocations = Result.getOrElse(found, (): readonly Invocation[] => []);
            const observed = [invocations.flatMap(({ arguments: bound }) => bound.flags).map(({ spellings }) => Array.sort(spellings, Order.String)), invocations.flatMap(({ arguments: bound }) => bound.operands).flatMap(({ word }) => Option.toArray(word.field.text))];
            const bound = Result.map(found, () => observed);
            assert.deepStrictEqual<unknown>([Result.mapError(bound, ({ reason, subject }) => `${reason._tag} ${subject}`), ran], [answer, calls]);
        }, Effect.scoped),
    );

    suite.layer(Layer.effect(Shell, customPrograms))('program roles', (roles) => {
        roles.effect.each([
            { source: 'rm -r a', reads: [], writes: [], deletes: ['/a', '/a/*'], inner: [] },
            { source: 'cp -R a b', reads: ['/a', '/a/*'], writes: ['/b'], deletes: [], inner: [] },
            { source: 'cp -t d a', reads: ['/a'], writes: ['/d'], deletes: [], inner: [] },
            { source: 'mv a b', reads: ['/a', '/a/*'], writes: ['/b'], deletes: ['/a', '/a/*'], inner: [] },
            { source: 'sed -i.bak -e s/x/y/ f', reads: ['/f'], writes: ['/f'], deletes: [], inner: [] },
            { source: 'sed s/x/y/ f > g', reads: ['/f'], writes: ['/g'], deletes: [], inner: [] },
            { source: 'tee f < g', reads: ['/g'], writes: ['/f'], deletes: [], inner: [] },
            { source: 'find d -name x -delete', reads: ['/d', '/d/*'], writes: [], deletes: ['/d', '/d/*'], inner: [] },
            { source: 'find d -exec rm {} +', reads: ['/d', '/d/*'], writes: [], deletes: [], inner: ['rm'] },
            { source: 'git rm --cached x', reads: ['/x'], writes: [], deletes: [], inner: [] },
            { source: 'git -C /r rm x', reads: [], writes: [], deletes: ['/x'], inner: [] },
            { source: 'env X=1 timeout 5 nohup rm a', reads: [], writes: [], deletes: [], inner: ['timeout', 'nohup', 'rm'] },
            { source: 'xargs -I{} rm {}', reads: [], writes: [], deletes: [], inner: ['rm'] },
            { source: 'nx run a --outputs o', reads: [], writes: ['/o'], deletes: [], inner: [] },
        ])(
            'states what $source reads, writes, deletes, and runs as its manual describes it, and what a caller row adds',
            Effect.fnUntraced(function* ({ source, reads, writes, deletes, inner }) {
                const [shell, { named }] = yield* Effect.all([Shell, Dialects]);
                const [first, ...rest] = yield* Effect.flatMap(shell.read(source, { dialect: named.bash, cwd: '/' }), (script) => script.invocations);
                const ran = [...(first?.inner ?? []), ...rest].flatMap(Struct.get('leaves')).flatMap(({ program }) => (program._tag === 'Unknown' ? [] : [program.name]));
                assert.deepStrictEqual<unknown>({ reads: shown(first?.reads ?? []), writes: shown(first?.writes ?? []), deletes: shown(first?.deletes ?? []), inner: ran }, { reads, writes, deletes, inner });
            }),
        );
    });

    suite.effect.each([
        { source: 'xargs rm', commands: [['rm', '<Input>']] },
        { source: 'xargs -I X mv X X.bak', commands: [['mv', '<Input>', '<Input>.bak']] },
        { source: 'xargs -I X echo hi', commands: [['echo', 'hi']] },
        { source: 'parallel gzip', commands: [['gzip', '<Input>']] },
        { source: 'parallel mv {} {.}.gz', commands: [['mv', '<Input>', '<Input>.gz']] },
        { source: "parallel echo {1} {#} '{= uc =}'", commands: [['echo', '<Input>', '<Input>', '<Input>']] },
        { source: 'parallel -I X echo hi', commands: [['echo', 'hi', '<Input>']] },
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
        { source: String.raw`find d -exec echo x \;`, commands: [['echo', 'x']] },
    ])(
        'gives each command $source runs the item it reads in place of each replacement string, or after the written words where the program appends one',
        Effect.fnUntraced(function* ({ source, commands }) {
            const [shell, { named }] = yield* Effect.all([Shell, Dialects]);
            const [first] = yield* Effect.flatMap(shell.read(source, { dialect: named.bash, cwd: '/' }), (script) => script.invocations);
            const written = (first?.inner ?? []).map(({ words }) => words.map(spelled));
            assert.deepStrictEqual(written, commands);
        }),
    );

    suite.effect.each([
        { source: 'xargs -J X rec before X after', expected: [['rec', 'before', '<Input>', 'after']] },
        { source: 'xargs -J X rec hi', expected: [['rec', 'hi', '<Input>']] },
    ])(
        'replaces the BSD xargs -J token or appends the input when the token is absent in $source',
        Effect.fnUntraced(function* ({ source, expected }) {
            const [{ shell }, { named }] = yield* Effect.all([withCarapace(Option.some(exported('xargs', `echo '{"Name":"xargs","LocalFlags":[{"Shorthand":"J","Type":"string"}]}'`, { version: 'carapace-bin fixture-bsd' }))), Dialects]);
            const [first] = yield* Effect.flatMap(shell.read(source, { dialect: named.bash, cwd: '/' }), Struct.get('invocations'));
            assert.deepStrictEqual({ ambiguous: first?.arguments.ambiguous, commands: first?.inner.map(({ words }) => words.map(spelled)) }, { ambiguous: false, commands: expected });
        }, Effect.scoped),
    );

    suite.effect(
        'marks -J ambiguous when GNU xargs does not declare that option',
        Effect.fnUntraced(function* () {
            const [{ shell }, { named }] = yield* Effect.all([withCarapace(Option.some(exported('xargs', `echo '{"Name":"xargs","LocalFlags":[{"Shorthand":"I","Type":"string"}]}'`, { version: 'carapace-bin fixture-gnu' }))), Dialects]);
            const [first] = yield* Effect.flatMap(shell.read('xargs -J X rec before X after', { dialect: named.bash, cwd: '/' }), Struct.get('invocations'));
            assert.deepStrictEqual(
                Option.map(Option.fromUndefinedOr(first), ({ arguments: bound }) => [bound.ambiguous, bound.flags.map(({ spelling, values }) => [spelling, values])]),
                Option.some([true, [['-J', []]]]),
            );
        }, Effect.scoped),
    );

    suite.effect.each(Array.cartesianWith(['sh', 'bash', 'zsh', 'dash'], ['', '-s', '-e', '--version', '--help', '-c :', 'x.sh'], (shell, given) => ({ shell, given })))(
        'reads standard input under $shell $given exactly where the shell runs a script piped to it',
        Effect.fnUntraced(function* ({ shell, given }) {
            const [{ read }, oracle, { named }] = yield* Effect.all([Shell, Oracle, Dialects]);
            const source = `${yield* oracle.located(shell)} ${given}`;
            const [invocations, { records }] = yield* Effect.all([Effect.flatMap(read(source, { dialect: named.bash, cwd: '/' }), (script) => script.invocations), oracle.run(['/bin/sh', '-c', `echo rec | ${source}`])]);
            assert.deepStrictEqual(
                invocations.some(({ arguments: bound }) => Option.isSome(bound.input)),
                Array.isReadonlyArrayNonEmpty(records),
            );
        }),
    );
});
