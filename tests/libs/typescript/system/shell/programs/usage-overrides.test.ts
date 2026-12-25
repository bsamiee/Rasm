import { layer } from '@effect/platform-node/NodeServices';
import { assert, it } from '@effect/vitest';
import type { Field } from '@rasm/shell/evaluation/field';
import { manifest } from '@rasm/shell/programs/catalog/manifest';
import { Shell } from '@rasm/shell/shell';
import { Dialect } from '@rasm/shell/syntax/dialect';
import { Array, Config, Context, Effect, FileSystem, Formatter, Layer, Match, Option, Order, Path, Result, Struct, UndefinedOr } from 'effect';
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

class SeededFolder extends Context.Service<SeededFolder>()('@rasm/test-shell/programs/usage-overrides.test/SeededFolder', {
    make: Effect.gen(function* () {
        const [fs, path, installedShell, searched] = yield* Effect.all([FileSystem.FileSystem, Path.Path, InstalledShell, Config.String('PATH')]);
        const template = yield* fs.makeTempDirectoryScoped();
        const seed = `
set -e
mkdir -p d/e dist/old r/u s
for file in a b d/g d/e/h dist/old/i r/x r/g; do echo "x $file" > "$file"; done
for file in Makefile d/Makefile; do printf 'all made:\\n\\techo made > made # %s\\n' "$file" > "$file"; done
printf 'rule r\\n  command = echo built > built\\nbuild built: r\\n' > d/build.ninja
git -C r init -q && git -C r add x g && git -C r -c user.name=a -c user.email=a@b commit -qm x
echo changed > r/g; echo new > r/u/v
echo archived > s/g; tar -czf s/a.tgz -C s g; echo kept > s/g
echo 'require("node:fs").writeFileSync("a", "y")' > s/edit.cjs
printf -- '--- g\\n+++ g\\n@@ -1 +1 @@\\n-x d/g\\n+y\\n' > s/p.diff`;
        const { exit } = yield* installedShell.run([yield* installedShell.locate('bash'), '-c', seed], { PATH: searched }, template);
        assert.strictEqual(exit, 0);
        return {
            copy: Effect.tap(fs.makeTempDirectoryScoped(), (folder) => fs.copy(template, folder)),
            read: Effect.fnUntraced(function* (folder: string) {
                const names = (yield* fs.readDirectory(folder, { recursive: true })).filter((name) => !name.split(path.sep).includes('.git'));
                const contents = yield* Effect.forEach(names, (name) => fs.readFileString(path.join(folder, name)).pipe(Effect.catchReason('PlatformError', 'BadResource', () => Effect.succeed('directory'))), { concurrency: 'unbounded' });
                return new Map(Array.zip(names, contents).map(([name, content]) => [path.join(folder, name), content]));
            }),
        };
    }),
}) {
    static readonly layer = Layer.effect(this, this.make);
}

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
        { name: 'reads the suffix, code and file of a clustered perl -pi.bak -e', source: 'perl -pi.bak -e s/x/y/ f', expected: Result.succeed([[['-p'], ['-i'], ['-e']], ['f']]), calls: [] },
        { name: 'reads the empty word after a BSD sed -i as its suffix', source: "sed -i '' s/x/y/ f", expected: Result.succeed([[['--in-place', '-i']], ['s/x/y/', 'f']]), calls: [] },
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
    suite.effect.each([
        { source: 'nx run a --outputs o', reads: [], writes: ['/o'] },
        { source: 'scp h:/a user@h:b o', reads: [], writes: ['/o', '/o/**'] },
        { source: 'rsync -a a h:/o', reads: ['/a', '/a/**'], writes: [] },
        { source: 'docker cp c:/a o', reads: [], writes: ['/o', '/o/**'] },
    ])(
        'states what $source reads and writes on this machine, by the row of the package or its caller',
        Effect.fnUntraced(function* ({ source, reads, writes }) {
            const { parse } = yield* Effect.provide(Shell, Shell.layer({ processor, programs: [{ name: 'nx', flags: '--outputs=', values: { '--outputs': { roles: ['write'] } } }] }));
            const [call] = yield* Effect.flatMap(parse(source, { dialect: Dialect.of('sh'), cwd: '/' }), Struct.get('invocations'));
            assert.deepStrictEqual([call?.reads.map(spell), call?.writes.map(spell)], [reads, writes]);
        }),
    );

    suite.layer(SeededFolder.layer)('in a folder', (seeded) => {
        seeded.effect.each<{ readonly source: string; readonly opaque?: boolean; readonly stated?: boolean }>([
            { source: 'rm -r d; rm a b' },
            { source: 'cp a o; cp -t d a; cp -r d dist; mv b d; mv s t' },
            { source: 'cp -a d o; cp --archive -t dist r/u d' },
            { source: '{ echo z; } > o; > p; cat a >& q 2>&1; while :; do break; done < a >> b' },
            { source: 'sed -i s/x/y/ a; sed --in-place s/x/y/ b' },
            { source: 'sed -i.bak -e s/x/y/ a; sed -i.old s/x/y/ d/g' },
            { source: 'node s/edit.cjs', opaque: true },
            { source: 'git -C r rm -q x; git -C r mv g h' },
            { source: 'git -C r -C u rm -q ../x' },
            { source: 'patch -d d -i ../s/p.diff' },
            { source: 'patch -d d < s/p.diff' },
            { source: 'make -C d -f Makefile', opaque: true },
            { source: 'ninja -C d', opaque: true },
            { source: 'tar -cf o.tar d; tar -xf o.tar -C dist; tar -xf s/a.tgz' },
            { source: 'tar -czf o.tgz -C d g; tar czf p.tgz a b; tar xzf s/a.tgz' },
            { source: 'make made', opaque: true },
            { source: 'gzip a', opaque: true },
            { source: 'git -C r reset -q --hard', opaque: true },
            { source: 'git -C r status; git -C r log --oneline; git -C r diff' },
            { source: 'unlink a; install b o; install -d n/m; install -t d b' },
            { source: '[ -f a ] && test ! -d a && rm a' },
            { source: `env -S 'rm a'` },
            { source: `f=b; trap 'rm "$f"' EXIT; f=a` },
            { source: `SHELL=/bin/sh script -qec 'touch n' o > /dev/null` },
            { source: `export APP=dist; env -i PATH="$PATH" sh -c 'rm -r "./\${APP:-d}"'` },
            { source: `export APP=dist; env PATH="$PATH" sh -c 'rm -r "./\${APP:-d}"'` },
            { source: 'env -C d rm g; env -u APP rm a; nohup rm b' },
            { source: 'echo a | xargs rm; xargs rm <<< b' },
            { source: 'cd r && git clean -fdq' },
            { source: 'git -C r clean -fdq; git -C r clean -nd' },
            { source: 'find d -name e -prune -o -type f -delete' },
            { source: 'cd dist && find -delete' },
            { source: 'find d -type f -exec rm {} +' },
            { source: 'cd d && curl -sO "file://$OLDPWD/a"; curl -s "file://$OLDPWD/a" -o o' },
            { source: 'rsync -a --delete d/ dist/' },
            { source: 'rsync -a d dist; scp -q a d/k' },
            { source: 'git -C r checkout -q -- g' },
            { source: 'git -C r checkout -q g', opaque: true },
            { source: 'git -C r restore g; git -C r checkout -q -b n' },
            { source: 'touch "f$RANDOM$SECONDS"' },
            { source: 'sort -o a a; tee o p < a; truncate -s 0 b; ln -s a l; ln b d' },
        ])(
            'states what $source changes there',
            Effect.fnUntraced(function* ({ source, opaque = false, stated = !opaque }) {
                const [shell, installedShell, seed, path, searched] = yield* Effect.all([Shell, InstalledShell, SeededFolder, Path.Path, Config.String('PATH')]);
                const folder = yield* seed.copy;
                const environment = { PATH: searched };
                const dialect = Dialect.of('bash', { binary: yield* installedShell.locate('bash'), environment: { ...installedShell.environment, ...environment } });
                const script = yield* shell.parse(source, { dialect, cwd: folder });
                const invocations = yield* script.invocations;
                const before = yield* seed.read(folder);
                yield* installedShell.run(script.argv(), environment, folder);
                const after = yield* seed.read(folder);
                const writes = invocations.flatMap(Struct.get('writes'));
                const deletes = invocations.flatMap(Struct.get('deletes'));
                const isStated = (changed: string) => [...writes, ...deletes].some((field) => installedShell.covers(field, changed) || Option.exists(field.text, (text) => text !== '' && (changed.startsWith(`${text}/`) || text.startsWith(`${changed}/`))));
                const reads = invocations.flatMap(Struct.get('reads'));
                const originals = Map.groupBy(
                    [...before.keys()].filter((file) => before.get(file) !== 'directory'),
                    (file) => before.get(file),
                );
                const changed = Array.dedupe([...before.keys(), ...after.keys()]).filter((file) => before.get(file) !== after.get(file));
                const known = (fields: readonly Field[]) => fields.flatMap(({ text }) => Option.toArray(text)).filter((file) => path.dirname(file).startsWith(folder));
                assert.isNotEmpty([...changed, ...(opaque ? [] : invocations)]);
                assert.deepStrictEqual(
                    {
                        unstated: changed.filter((file) => !isStated(file)),
                        unread: changed.flatMap((file) => (before.has(file) ? [] : (originals.get(after.get(file)) ?? []))).filter((file) => !reads.some((field) => installedShell.covers(field, file))),
                        kept: known(deletes).filter((file) => after.has(file) && before.get(file) === after.get(file)),
                        missing: known(writes).filter((file) => !after.has(file) && !known(deletes).includes(file)),
                        opaque: invocations.some(Struct.get('opaque')),
                    },
                    { unstated: stated ? [] : changed, unread: [], kept: [], missing: [], opaque },
                );
            }),
        );
    });

    suite.effect.each([
        { source: 'xargs rm', commands: [['rm', '<Input>']] },
        { source: 'xargs -I X mv X X.bak', commands: [['mv', '<Input>', '<Input>.bak']] },
        { source: 'parallel gzip', commands: [['gzip', '<Input>']] },
        { source: 'parallel rm ::: a b', commands: [['rm', '<Input>']] },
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
