import { layer } from '@effect/platform-node/NodeServices';
import { assert, it } from '@effect/vitest';
import { assertFailure } from '@effect/vitest/utils';
import type { Field } from '@rasm/shell/evaluation/field';
import { catalog } from '@rasm/shell/programs/catalog';
import { Shell } from '@rasm/shell/shell';
import { Dialect } from '@rasm/shell/syntax/dialect';
import { Array, Config, Context, Effect, FileSystem, Formatter, Layer, Option, Path, Result, Struct, UndefinedOr } from 'effect';
import { ChildProcess, ChildProcessSpawner } from 'effect/process';
import { processor } from 'sh-syntax/sync';
import { InstalledDialects } from '#/installed-dialects';
import { InstalledShell } from '#/installed-shell';

// --- [TYPES] ---------------------------------------------------------------------------

class SeededFolder extends Context.Service<SeededFolder>()('@rasm/test-shell/programs/usage-overrides.test/SeededFolder', {
    make: Effect.gen(function* () {
        const [fs, path, installedShell, searched] = yield* Effect.all([FileSystem.FileSystem, Path.Path, InstalledShell, Config.String('PATH')]);
        const template = yield* fs.makeTempDirectoryScoped();
        const seed = String.raw`
set -e
mkdir -p d/e dist/old r/u s
for file in a b d/g d/e/h dist/old/i r/x r/g; do echo "x $file" > "$file"; done
for file in Makefile d/Makefile; do printf 'all made:\n\techo made > made # %s\n' "$file" > "$file"; done
printf 'rule r\n  command = echo built > built\nbuild built: r\n' > d/build.ninja
git -C r init -q && git -C r add x g && git -C r -c user.name=a -c user.email=a@b commit -qm x
echo changed > r/g; echo new > r/u/v
echo archived > s/g; tar -czf s/a.tgz -C s g; echo kept > s/g
echo 'require("node:fs").writeFileSync("a", "y")' > s/edit.cjs
printf -- '--- g\n+++ g\n@@ -1 +1 @@\n-x d/g\n+y\n' > s/p.diff`;
        const bash = yield* installedShell.locate('bash');
        const environment = { PATH: searched };
        const dialect = Dialect.of('bash', { binary: bash, environment: { ...installedShell.environment, ...environment } });
        const { exit } = yield* installedShell.run([bash, '-c', seed], environment, template);
        assert.strictEqual(exit, 0);
        const read = Effect.fnUntraced(function* (folder: string) {
            const names = (yield* fs.readDirectory(folder, { recursive: true })).filter((name) => !name.split(path.sep).includes('.git'));
            return new Map(
                yield* Effect.forEach(
                    names,
                    (name) =>
                        fs.readFileString(path.join(folder, name)).pipe(
                            Effect.catchReason('PlatformError', 'BadResource', () => Effect.succeed(null)),
                            Effect.map((content) => [name, content] as const),
                        ),
                    { concurrency: 'unbounded' },
                ),
            );
        });
        const before = yield* read(template);
        const originals = Map.groupBy(
            before.keys().filter((file) => before.get(file) !== null),
            (file) => before.get(file),
        );
        return {
            before,
            originals,
            read,
            dialect,
            environment,
            copy: fs.makeTempDirectoryScoped().pipe(
                Effect.flatMap(fs.realPath),
                Effect.tap((folder) => fs.copy(template, folder)),
            ),
        };
    }),
}) {
    static readonly layer = Layer.effect(this, this.make);
}

// --- [FIXTURES] ------------------------------------------------------------------------

const bundled = Struct.pick(catalog, ['version', 'groups']);
const exportedSwitch = `echo '{"Name":"rm","LocalFlags":[{"Shorthand":"Z","Type":"bool"}]}'`;
const xargsExport = (spelling: string) => `echo '{"Name":"xargs","LocalFlags":[{"Shorthand":"${spelling}","Type":"string"}]}'`;
const readBeside = Effect.fnUntraced(function* (source: string, carapace?: { readonly program: string; readonly body: string; readonly version?: string | undefined; readonly groups?: readonly string[] | undefined; readonly mode?: number | undefined; readonly overlay?: string }) {
    const [fs, path, spawner] = yield* Effect.all([FileSystem.FileSystem, Path.Path, ChildProcessSpawner.ChildProcessSpawner]);
    const folder = yield* fs.makeTempDirectoryScoped();
    yield* UndefinedOr.match(carapace, {
        onUndefined: () => Effect.void,
        onDefined: Effect.fnUntraced(function* ({ program, version = 'carapace-bin 0.0.0', groups = ['common'], mode = 0o755, body, overlay }) {
            const definition = path.join(folder, `${program}.yaml`);
            yield* UndefinedOr.match(overlay, { onUndefined: () => Effect.void, onDefined: (text) => fs.writeFileString(definition, text) });
            const list = Formatter.formatJson({ [program]: groups.map((group, index) => (index === 0 && overlay !== undefined ? { group, overlay: definition } : { group })) });
            yield* fs.writeFileString(path.join(folder, 'carapace'), `#!/bin/sh\ncase "$*" in --version) echo '${version}' ;; --list) echo '${list}' ;; '${program} export') ${body} ;; esac\n`, { mode });
        }),
    });
    const isolatedSpawner = ChildProcessSpawner.make((command) => spawner.spawn(ChildProcess.isStandardCommand(command) ? ChildProcess.setEnv(command, { PATH: folder, HOME: folder }) : command));
    const shell = yield* Effect.provideService(Shell.make({ processor }), ChildProcessSpawner.ChildProcessSpawner, isolatedSpawner);
    return yield* shell.parse(source, { dialect: Dialect.of('sh', { environment: {} }), cwd: '/' }).pipe(
        Effect.flatMap(Struct.get('invocations')),
        Effect.map((calls) => {
            const top = calls.filter(({ contexts }) => contexts.length === 0);
            assert.lengthOf(top, 1);
            return Option.getOrThrow(Array.head(top));
        }),
        Effect.result,
    );
}, Effect.scoped);

// --- [TESTS] ---------------------------------------------------------------------------

// --- [COMPLETERS]

it.layer(layer, { excludeTestServices: true })('carapace', (suite) => {
    suite.effect.each([
        { name: 'without carapace', source: 'rm -d paper' },
        { name: 'with the catalog version and groups', source: 'rm -d paper', carapace: { program: 'rm', ...bundled, body: 'exit 3' } },
        { name: 'with carapace missing the program', source: 'rm -d paper', carapace: { program: 'mv', body: 'exit 3' } },
        { name: 'with an empty export', source: 'rm -d paper', carapace: { program: 'rm', body: 'echo' } },
        { name: 'with an export from another version', source: 'rm -Z paper', carapace: { program: 'rm', body: exportedSwitch } },
        { name: 'with an export from different groups', source: 'rm -Z paper', carapace: { program: 'rm', version: catalog.version, body: exportedSwitch } },
    ])(
        'recognizes the switch in $source $name',
        Effect.fnUntraced(function* ({ source, carapace }) {
            const call = Result.getOrThrow(yield* readBeside(source, carapace));
            assert.isFalse(call.arguments.ambiguous);
            assert.deepStrictEqual(call.deletes.map(String), ['/paper']);
        }),
    );

    suite.effect.each([
        { parsing: 'interspersed', values: ['left', 'right'], deletes: ['/paper'] },
        { parsing: 'non-interspersed', values: ['left', 'right'], deletes: ['/paper', '/--late', '/attic'] },
        { parsing: 'disabled', values: [], deletes: ['/-d', '/--pair', '/left', '/right', '/paper', '/--late', '/attic'] },
    ])(
        'retains the bundled `rm` flags while binding an overlay with $parsing parsing',
        Effect.fnUntraced(function* ({ parsing, values, deletes }) {
            const call = Result.getOrThrow(yield* readBeside('rm -d --pair left right paper --late attic', { program: 'rm', ...bundled, body: 'exit 3', overlay: `name: rm\nparsing: ${parsing}\nflags:\n  --pair=: {description: A pair of values, nargs: 2}\n  --late=: A value after the operand\n` }));
            assert.isFalse(call.arguments.ambiguous);
            assert.deepStrictEqual(
                call.flagValues('--pair').map(({ text }) => Option.getOrThrow(text)),
                values,
            );
            assert.deepStrictEqual(call.deletes.map(String), deletes);
        }),
    );

    suite.effect.each([
        { name: 'an export that exits nonzero', body: 'echo refused >&2; exit 3', subject: 'carapace rm export' },
        { name: 'malformed export JSON', body: "echo '{not json'", subject: 'carapace rm export' },
        { name: 'a pflag without a spelling', body: `echo '{"Name":"rm","LocalFlags":[{"Type":"bool"}]}'`, subject: 'carapace rm export' },
        { name: 'a binary the filesystem refuses to execute', body: ':', mode: 0o644, subject: 'carapace --version --list' },
    ])(
        'names the failed operation for $name',
        Effect.fnUntraced(function* ({ body, mode, subject }) {
            const result = yield* readBeside('rm paper', { program: 'rm', body, mode });
            assertFailure(
                Result.mapError(result, (error) => ({ reason: error.reason._tag, subject: error.subject })),
                { reason: 'Unavailable', subject },
            );
        }),
    );

    suite.effect(
        'binds a clustered pflag switch, network, Boolean list and optional mode by their exported arity',
        Effect.fnUntraced(function* () {
            const call = Result.getOrThrow(
                yield* readBeside('rm -YZ 192.0.2.0/24 --toggles true,false --mode=fast --mode paper', {
                    program: 'rm',
                    body: `echo '{"Name":"rm","LocalFlags":[{"Shorthand":"Y","Type":"boolfunc","NoOptDefVal":"true"},{"Shorthand":"Z","Type":"ipNet"},{"Longhand":"toggles","Type":"boolSlice"},{"Longhand":"mode","Type":"string","NoOptDefVal":"auto"}]}'`,
                }),
            );
            const values = (flag: string) => call.flagValues(flag).map(({ text }) => Option.getOrThrow(text));
            assert.isTrue(call.hasFlag('-Y'));
            assert.deepStrictEqual(values('-Z'), ['192.0.2.0/24']);
            assert.deepStrictEqual(values('--toggles'), ['true,false']);
            assert.deepStrictEqual(values('--mode'), ['fast']);
            assert.deepStrictEqual(call.deletes.map(String), ['/paper']);
        }),
    );

    suite.effect.each([
        { source: 'xargs -J X rec before X after', args: ['before', '<Input>', 'after'] },
        { source: 'xargs -J X rec before after', args: ['before', 'after', '<Input>'] },
    ])(
        'substitutes or appends input for $source when xargs declares -J',
        Effect.fnUntraced(function* ({ source, args }) {
            const call = Result.getOrThrow(yield* readBeside(source, { program: 'xargs', body: xargsExport('J') }));
            assert.deepStrictEqual(
                call.flagValues('-J').map(({ text }) => Option.getOrThrow(text)),
                ['X'],
            );
            assert.deepStrictEqual(
                call.inner.map(({ words }) => words.slice(1).map(({ field }) => field.toString())),
                [args],
            );
        }),
    );

    suite.effect(
        'keeps -J unbound when the installed xargs declares -I',
        Effect.fnUntraced(function* () {
            const call = Result.getOrThrow(yield* readBeside('xargs -J X rec before X after', { program: 'xargs', body: xargsExport('I') }));
            assert.isTrue(call.arguments.ambiguous);
            assert.deepStrictEqual(call.flagValues('-J'), []);
        }),
    );

    suite.effect.each([
        { source: 'perl -pi.bak -e s/x/y/ /paper', writes: ['/paper', '/paper.bak'] },
        { source: "sed -i '' s/x/y/ /paper", writes: ['/paper'] },
    ])(
        'reports the actual in-place write and backup paths for $source',
        Effect.fnUntraced(function* ({ source, writes }) {
            const call = Result.getOrThrow(yield* readBeside(source));
            assert.deepStrictEqual(call.writes.map(String), writes);
        }),
    );
});

// --- [PROGRAM_EFFECTS]

it.layer(InstalledDialects.layer, { excludeTestServices: true })('signatures', (suite) => {
    suite.layer(Shell.layer({ processor, programs: [{ name: 'nx', flags: '--outputs=', values: { '--outputs': { roles: ['write'] } } }] }))('local and remote copies', (copies) => {
        copies.effect.each([
            { source: 'nx run a --outputs o', reads: [], writes: ['/o'] },
            { source: 'scp h:/a user@h:b o', reads: [], writes: ['/o', '/o/**'] },
            { source: 'scp ./a:b scp://h/path', reads: ['/a:b', '/a:b/**'], writes: [] },
            { source: 'rsync -a a h:/o', reads: ['/a', '/a/**'], writes: [] },
            { source: 'docker cp c:/a o', reads: [], writes: ['/o', '/o/**'] },
            { source: 'docker cp ./a:b c:/dst', reads: ['/a:b', '/a:b/**'], writes: [] },
            { source: 'docker container cp c:/a o', reads: [], writes: ['/o', '/o/**'] },
            { source: 'docker container cp ./a:b c:/dst', reads: ['/a:b', '/a:b/**'], writes: [] },
        ])(
            'reports local reads and writes for $source',
            Effect.fnUntraced(function* ({ source, reads, writes }) {
                const { parse } = yield* Shell;
                const [call] = yield* Effect.flatMap(parse(source, { dialect: Dialect.of('sh'), cwd: '/' }), Struct.get('invocations'));
                assert.deepStrictEqual([call?.reads.map(String), call?.writes.map(String)], [reads, writes]);
            }),
        );
    });

    suite.effect.each([
        { args: ['-a', 'source.txt'], transfers: false, removes: false },
        { args: ['-a', 'source.txt', 'target.txt'], transfers: true, removes: false },
        { args: ['-a', '--remove-source-files', 'source.txt', 'target.txt'], transfers: true, removes: true },
        { args: ['-an', '--remove-source-files', 'source.txt', 'target.txt'], transfers: false, removes: false },
        { args: ['-a', '--dry-run', '--remove-source-files', 'source.txt', 'target.txt'], transfers: false, removes: false },
        { args: ['-a', '--list-only', 'source.txt', 'target.txt'], transfers: false, removes: false },
    ])(
        'matches the local file effects of rsync $args',
        Effect.fnUntraced(function* ({ args, transfers, removes }) {
            const [{ shell, installedShell }, fs, path] = yield* Effect.all([InstalledDialects, FileSystem.FileSystem, Path.Path]);
            const folder = yield* Effect.flatMap(fs.makeTempDirectoryScoped(), fs.realPath);
            const original = path.join(folder, 'source.txt');
            const destination = path.join(folder, 'target.txt');
            yield* fs.writeFileString(original, 'source data');
            const script = yield* shell.parse(`rsync ${args.join(' ')}`, { dialect: Dialect.of('sh', { environment: {} }), cwd: folder });
            const call = yield* Effect.flatMap(script.invocations, (calls) => Effect.fromOption(Array.head(calls)));
            const { exit } = yield* installedShell.run([yield* installedShell.locate('rsync'), ...args], {}, folder);
            const [originalExists, destinationExists] = yield* Effect.all([fs.exists(original), fs.exists(destination)], { concurrency: 'unbounded' });
            assert.strictEqual(exit, 0);
            assert.deepStrictEqual({ originalExists, destinationExists }, { originalExists: !removes, destinationExists: transfers });
            assert.isTrue(call.reads.some(({ text }) => Option.contains(text, original)));
            assert.strictEqual(
                call.writes.some(({ text }) => Option.contains(text, destination)),
                destinationExists,
            );
            assert.strictEqual(
                call.deletes.some(({ text }) => Option.contains(text, original)),
                !originalExists,
            );
            assert.strictEqual(call.writes.length > 0, destinationExists);
            assert.strictEqual(call.deletes.length > 0, !originalExists);
        }),
    );

    suite.layer(SeededFolder.layer)('in a folder', (seeded) => {
        seeded.effect.each<{ readonly source: string; readonly opaque?: boolean; readonly modifiesFiles?: boolean }>([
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
            { source: 'git -C r status; git -C r log --oneline; git -C r diff', modifiesFiles: false },
            { source: 'unlink a; install b o; install -d n/m; install -t d b' },
            { source: '[ -f a ] && test ! -d a && rm a' },
            { source: `env -S 'rm a'` },
            { source: `f=b; trap 'rm "$f"' EXIT; f=a` },
            { source: process.platform === 'darwin' ? `script -qe o /bin/sh -c 'touch n' > /dev/null` : `SHELL=/bin/sh script -qec 'touch n' o > /dev/null` },
            { source: `export APP=dist; env -i PATH="$PATH" sh -c 'rm -r "./\${APP:-d}"'` },
            { source: `export APP=dist; env PATH="$PATH" sh -c 'rm -r "./\${APP:-d}"'` },
            { source: 'env -C d rm g; env -u APP rm a; nohup rm b' },
            { source: 'echo a | xargs rm; xargs rm <<< b' },
            { source: 'cd r && git clean -fdq' },
            { source: 'git -C r clean -fdq; git -C r clean -nd' },
            { source: 'find d -depth -name e -prune -o -type f -delete' },
            { source: 'cd dist && find -delete' },
            { source: 'find d -type f -exec rm {} +' },
            { source: 'cd d && curl -sO "file://$OLDPWD/a"; curl -s "file://$OLDPWD/a" -o o' },
            { source: 'rsync -a --delete d/ dist/' },
            { source: 'rsync -a --remove-source-files d/ dist/' },
            { source: 'rsync -a d dist; scp -q a d/k' },
            { source: 'git -C r checkout -q -- g' },
            { source: 'git -C r checkout -q g', opaque: true },
            { source: 'git -C r restore g; git -C r checkout -q -b n' },
            { source: 'touch "f$RANDOM$SECONDS"' },
            { source: 'sort -o a a; tee o p < a; truncate -s 0 b; ln -s a l; ln b d' },
        ])(
            'predicts the filesystem changes from $source',
            Effect.fnUntraced(function* ({ source, opaque = false, modifiesFiles = true }) {
                const [{ shell, installedShell }, seed, path] = yield* Effect.all([InstalledDialects, SeededFolder, Path.Path]);
                const { before, originals, dialect, environment } = seed;
                const folder = yield* seed.copy;
                const absolute = (name: string) => path.join(folder, name);
                const script = yield* shell.parse(source, { dialect, cwd: folder });
                const invocations = yield* script.invocations;
                const { exit } = yield* installedShell.run(script.argv(), environment, folder);
                const after = yield* seed.read(folder);
                const writes = invocations.flatMap(Struct.get('writes'));
                const deletes = invocations.flatMap(Struct.get('deletes'));
                const effects = [...writes, ...deletes];
                const isStated = (file: string) => effects.some((field) => installedShell.covers(field, file) || Option.exists(field.text, (text) => text !== '' && (file.startsWith(`${text}/`) || text.startsWith(`${file}/`))));
                const reads = invocations.flatMap(Struct.get('reads'));
                const changed = new Set(before.keys())
                    .union(new Set(after.keys()))
                    .values()
                    .filter((file) => before.get(file) !== after.get(file))
                    .toArray();
                const pathsIn = (fields: readonly Field[]) =>
                    Array.getSomes(fields.map(Struct.get('text')))
                        .filter((file) => file.startsWith(`${folder}/`))
                        .map((file) => path.relative(folder, file));
                const removed = pathsIn(deletes);
                assert.strictEqual(exit, 0);
                assert.strictEqual(changed.length > 0, modifiesFiles);
                assert.deepStrictEqual(
                    {
                        unstated: changed.filter((file) => !isStated(absolute(file))),
                        unread: changed.flatMap((file) => (before.has(file) ? [] : (originals.get(after.get(file)) ?? []))).filter((file) => !reads.some((field) => installedShell.covers(field, absolute(file)))),
                        kept: removed.filter((file) => after.has(file) && before.get(file) === after.get(file)),
                        missing: pathsIn(writes).filter((file) => !after.has(file) && !removed.includes(file)),
                        opaque: invocations.some(Struct.get('opaque')),
                    },
                    { unstated: opaque ? changed : [], unread: [], kept: [], missing: [], opaque },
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
            const { shell, standard } = yield* InstalledDialects;
            const invocations = yield* Effect.flatMap(shell.parse(source, { dialect: standard.bash, cwd: '/' }), Struct.get('invocations'));
            assert.deepStrictEqual(
                invocations.flatMap(({ inner }) => inner.map(({ words }) => words.map(({ field }) => field.toString()))),
                commands,
            );
        }),
    );

    suite.effect.each(['', '-s', '-e', '--version', '--help', '-c :', 'x.sh'])(
        'bash %s reads its script from stdin exactly when the real shell does',
        Effect.fnUntraced(function* (options) {
            const { shell, installedShell, standard } = yield* InstalledDialects;
            const source = `${standard.bash.binary} ${options}`;
            const [invocations, { records }] = yield* Effect.all([Effect.flatMap(shell.parse(source, { dialect: standard.bash, cwd: '/' }), Struct.get('invocations')), installedShell.run(['/bin/sh', '-c', `echo rec | ${source}`])]);
            assert.strictEqual(
                invocations.some(({ arguments: bound }) => Option.isSome(bound.input)),
                Array.isReadonlyArrayNonEmpty(records),
            );
        }),
    );
});
