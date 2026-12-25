import { homedir } from 'node:os';
import { basename, join, normalize, resolve } from 'node:path';
import { executor } from '@rasm/nx/executor';
import { NxRuntime } from '@rasm/nx/runtime';
import { NxWorkspace } from '@rasm/nx/workspace';
import { runProcess } from '@rasm/process/run';
import { Array, Cause, Console, Context, DateTime, Effect, FileSystem, Layer, Option, PathFilter, Schema, String, Struct, UndefinedOr } from 'effect';
import { CommandLine } from 'effect/process';
import { runDeveloperTool } from '#/run-developer-tool';

// --- [VALUES] --------------------------------------------------------------------------

const APPLICATIONS = PathFilter.select(['**/*.app', PathFilter.exclude('**/*.app/*')]);

// --- [ENTRY_POINTS] --------------------------------------------------------------------

const install = executor(
    Schema.Struct({
        runs: executor.defaulted(
            Schema.Array(
                Schema.Struct({
                    run: Schema.NonEmptyArray(Schema.String).annotate({ description: 'xcodebuild install invocation without its OBJROOT, SYMROOT, DSTROOT, and DWARF_DSYM_FOLDER_PATH' }),
                    folder: Schema.optionalKey(Schema.String).annotate({ description: 'Folder the invocation builds in, keeping its intermediates between runs and writing its products afresh, relative to the workspace root' }),
                }),
            ),
            [],
            'xcodebuild invocations whose applications are installed at their paths below DSTROOT',
        ),
        symbols: Schema.optionalKey(Schema.String).annotate({ description: 'Folder the dSYM of each installed application is copied into, replacing the one there' }),
        products: executor.defaulted(
            Schema.Array(
                Schema.Struct({
                    run: Schema.NonEmptyArray(Schema.String).annotate({ description: 'swift build invocation writing the product' }),
                    sign: Schema.NonEmptyArray(Schema.String).annotate({ description: 'codesign invocation without its --sign <identity> and file' }),
                    product: Schema.String.annotate({ description: 'Executable product to install' }),
                    executable: Schema.String.annotate({ description: 'Built executable path relative to the workspace root' }),
                }),
            ),
            [],
            'SwiftPM executable products built, signed under Apple Development, and atomically installed into ~/.local/bin/<product>',
        ),
        dryRun: executor.dryRun,
    }).annotate({ description: 'Installs signed SwiftPM executables and Xcode applications with their matching debug symbols, refreshes bundled LaunchAgents, and reports applications awaiting relaunch' }),
    function* ({ runs, symbols, products, dryRun, __unparsed__: words }, { root }) {
        yield* dryRun ? Cause.done([...runs.map(({ run }) => `would run: ${CommandLine.display([...run, ...words])}`), ...products.map(({ run, product }) => `would build and install ${product}: ${CommandLine.display([...run, ...words])}`)].join('\n')) : Effect.void;
        const delivery = yield* Effect.promise(() => import('@rasm/nx/delivery/install'));
        const shell = { cwd: root, stdin: 'inherit', stdout: 'inherit', stderr: 'inherit' } as const;
        const commands = yield* Effect.forEach(
            products,
            Effect.fnUntraced(function* ({ run, product, executable, sign }) {
                yield* runDeveloperTool([...run, ...words], shell);
                return { source: resolve(root, executable), destination: join(homedir(), '.local', 'bin', product), sign };
            }),
        );
        const executables = commands.map(({ source, destination }) => [source, destination] as const);
        const signers = new Map(commands.map(({ sign, destination }) => [destination, sign]));
        const signProduct = (staged: string, destination: string) => UndefinedOr.match(signers.get(destination), { onUndefined: () => Effect.void, onDefined: (sign) => runProcess([...sign, '--sign', 'Apple Development', staged], { cwd: root }).pipe(Effect.asVoid) });
        yield* Array.match(runs, {
            onEmpty: () => (Array.isReadonlyArrayNonEmpty(executables) ? delivery.install(executables, signProduct) : Effect.void),
            onNonEmpty: Effect.fnUntraced(function* () {
                const native = yield* Effect.cached(Effect.promise(() => import('@rasm/darwin/launchd')).pipe(Effect.flatMap(({ Launchd }) => Effect.map(Layer.build(Launchd.layer), Context.get(Launchd)))));
                const fs = yield* FileSystem.FileSystem;
                const folders = Array.dedupe(runs.flatMap(({ folder }) => Array.fromNullishOr(folder)).map((at) => resolve(root, at))).toSorted();
                yield* Effect.forEach(folders, (at) => NxRuntime.lock(`${at}.lock`), { discard: true });
                const builds = yield* Effect.forEach(
                    runs,
                    Effect.fnUntraced(function* ({ run, folder: configured }, index) {
                        const folder = yield* UndefinedOr.match(configured, { onUndefined: () => fs.makeTempDirectoryScoped(), onDefined: (at) => Effect.succeed(resolve(root, at)) });
                        const output = join(folder, `Distribution-${index}`);
                        const clear = fs.remove(output, { recursive: true, force: true });
                        yield* Effect.acquireRelease(clear, () => Effect.orDie(clear));
                        const distribution = join(output, 'Products');
                        const debugSymbols = join(output, 'dSYMs');
                        yield* runDeveloperTool([...run, `OBJROOT=${join(folder, 'Intermediates.noindex')}`, `SYMROOT=${join(folder, 'Build')}`, `DSTROOT=${distribution}`, `DWARF_DSYM_FOLDER_PATH=${debugSymbols}`, ...words], shell);
                        return yield* fs.glob(APPLICATIONS, { root: distribution }).pipe(
                            Effect.filterOrFail(Array.isReadonlyArrayNonEmpty, () => new Cause.NoSuchElementError(`No installable application from ${CommandLine.display(run)}`)),
                            Effect.map(Array.map((application) => ({ source: join(distribution, application), destination: join('/', application), debug: join(debugSymbols, `${basename(application)}.dSYM`) }))),
                        );
                    }),
                );
                const bundles = yield* Effect.forEach(
                    builds.flat(),
                    Effect.fnUntraced(function* ({ source, destination, debug }) {
                        const jobs = (yield* fs.exists(join(source, 'Contents', 'Library', 'LaunchAgents'))) ? yield* Effect.flatMap(native, (launchd) => launchd.jobs(source)) : [];
                        const launchAgents = yield* Effect.forEach(
                            jobs.filter(({ plist }) => plist.startsWith(join(source, 'Contents', 'Library', 'LaunchAgents'))),
                            Effect.fnUntraced(function* ({ plist, label, bundleProgram }) {
                                const agent = yield* Option.all({ label, program: Option.filter(bundleProgram, (path) => NxWorkspace.isContained(normalize(path))) }).pipe(Effect.fromOption(() => new Cause.UnknownError(plist, `${basename(plist)} states no label with a program inside ${basename(source)}`)));
                                yield* fs.access(join(source, agent.program));
                                return { label: agent.label, program: join(destination, agent.program) };
                            }),
                        );
                        const artifacts = symbols === undefined ? [] : [[(yield* fs.exists(debug)) ? debug : undefined, resolve(root, symbols, `${basename(destination)}.dSYM`)] as const];
                        return { destination, launchAgents, pairs: [[source, destination] as const, ...artifacts] };
                    }),
                );
                yield* delivery.install([...bundles.flatMap(({ pairs }) => pairs), ...executables], signProduct);
                const replaced = yield* DateTime.now;
                yield* Effect.forEach(
                    bundles.filter(({ launchAgents }) => launchAgents.length > 0),
                    Effect.fnUntraced(function* ({ destination, launchAgents }) {
                        const launchd = yield* native;
                        yield* runProcess(['open', '-n', '-g', '-j', '-W', destination], { cwd: root });
                        yield* Effect.forEach(
                            launchAgents,
                            Effect.fnUntraced(function* ({ label, program }) {
                                const current = yield* launchd.start(label);
                                const { pid, executable, started } = DateTime.isLessThan(current.started, replaced) ? yield* launchd.start(label, { restart: true }) : current;
                                const installed = yield* fs.realPath(program);
                                yield* DateTime.isLessThan(started, replaced) || !Option.contains(executable, installed) ? Effect.fail(new Cause.UnknownError(executable, `${label} did not start the installed ${installed} (pid ${pid})`)) : Console.log(`${label}: pid ${pid} runs ${installed}`);
                            }),
                            { discard: true },
                        );
                    }),
                    { discard: true },
                );
                const stale = yield* Effect.filter(
                    bundles.filter(({ launchAgents }) => launchAgents.length === 0).map(Struct.get('destination')),
                    (destination) =>
                        fs.realPath(destination).pipe(
                            Effect.flatMap((bundle) => runProcess(['lsappinfo', 'find', `bundlepath=${bundle}`], { cwd: root })),
                            Effect.map(({ stdout }) => String.isNonEmpty(stdout.trim())),
                        ),
                    { concurrency: 'unbounded' },
                );
                yield* Array.isReadonlyArrayNonEmpty(stale) ? Console.log(`stale until relaunch: ${stale.map((destination) => basename(destination, '.app')).join(', ')}`) : Effect.void;
            }),
        });
        yield* Effect.forEach(commands, ({ destination }) => Console.log(`installed: ${destination}`), { discard: true });
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { install };
