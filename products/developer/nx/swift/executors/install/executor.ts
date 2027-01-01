import { homedir } from 'node:os';
import { basename, dirname, join, normalize, resolve } from 'node:path';
import { executor } from '@rasm/nx/executor';
import { NxRuntime } from '@rasm/nx/runtime';
import { NxWorkspace } from '@rasm/nx/workspace';
import { runProcess } from '@rasm/process/run';
import { Array, Cause, Console, Context, DateTime, Effect, FileSystem, Layer, Option, PathFilter, Schema, String, Struct, UndefinedOr } from 'effect';
import { CommandLine } from 'effect/process';
import { runDeveloperTool } from '#/run-developer-tool';

// --- [VALUES] --------------------------------------------------------------------------

const APPLICATIONS = PathFilter.select(['**/*.app', PathFilter.exclude('**/*.app/*')]);

// --- [COMPOSITION] ---------------------------------------------------------------------

const installExecutor = executor(
    Schema.Struct({
        commands: executor.withDefault(
            Schema.Array(
                Schema.Struct({
                    command: Schema.NonEmptyArray(Schema.String).annotate({ description: 'xcodebuild install invocation without its OBJROOT, SYMROOT, DSTROOT, and DWARF_DSYM_FOLDER_PATH' }),
                    folder: Schema.optionalKey(Schema.String).annotate({ description: 'Folder the invocation builds in, keeping its intermediates between runs and writing its products afresh, relative to the workspace root' }),
                }),
            ),
            [],
            'xcodebuild invocations whose applications are installed at their paths below DSTROOT',
        ),
        symbols: Schema.optionalKey(Schema.String).annotate({ description: 'Folder the dSYM of each installed application is copied into, replacing the one there' }),
        products: executor.withDefault(
            Schema.Array(
                Schema.Struct({
                    command: Schema.NonEmptyArray(Schema.String).annotate({ description: 'swift build invocation writing the product' }),
                    sign: Schema.NonEmptyArray(Schema.String).annotate({ description: 'codesign invocation without its --sign <identity> and file' }),
                    name: Schema.String.annotate({ description: 'Executable product to install' }),
                    executable: Schema.String.annotate({ description: 'Built executable path relative to the workspace root' }),
                }),
            ),
            [],
            'SwiftPM executable products built, signed under Apple Development, and atomically installed into ~/.local/bin/<product>',
        ),
        dryRun: executor.dryRun,
    }).annotate({ description: 'Installs signed SwiftPM executables and Xcode applications with their matching debug symbols, refreshes bundled agents and enabled daemons, and reports applications awaiting relaunch' }),
    function* ({ commands, symbols, products, dryRun, __unparsed__: words }, context) {
        const { root } = context;
        yield* dryRun ? Cause.done([...commands.map(({ command }) => `would run: ${CommandLine.display([...command, ...words])}`), ...products.map(({ command, name }) => `would build and install ${name}: ${CommandLine.display([...command, ...words])}`)].join('\n')) : Effect.void;
        const delivery = yield* Effect.promise(() => import('@rasm/nx/delivery/install'));
        const shell = { cwd: root, context, stdin: 'inherit', stdout: 'inherit', stderr: 'inherit' } as const;
        const builtProducts = yield* Effect.forEach(
            products,
            Effect.fnUntraced(function* ({ command, name, executable, sign }) {
                yield* runDeveloperTool([...command, ...words], shell);
                return { source: resolve(root, executable), destination: join(homedir(), '.local', 'bin', name), sign };
            }),
        );
        const executables = builtProducts.map(({ source, destination }) => [source, destination] as const);
        const signers = new Map(builtProducts.map(({ sign, destination }) => [destination, sign]));
        const signProduct = (staged: string, destination: string) => UndefinedOr.match(signers.get(destination), { onUndefined: () => Effect.void, onDefined: (sign) => runProcess([...sign, '--sign', 'Apple Development', staged], { cwd: root }).pipe(Effect.asVoid) });
        yield* Array.match(commands, {
            onEmpty: () => (Array.isReadonlyArrayNonEmpty(executables) ? delivery.install(executables, signProduct) : Effect.void),
            onNonEmpty: Effect.fnUntraced(function* () {
                const runtime = yield* Effect.cached(
                    Effect.gen(function* () {
                        const [{ Launchd }, { CoreFoundation }] = yield* Effect.promise(() => Promise.all([import('@rasm/darwin/launchd'), import('@rasm/darwin/core-foundation')]));
                        const services = yield* Layer.build(Layer.merge(Launchd.layer, CoreFoundation.layer));
                        return { launchd: Context.get(services, Launchd), cf: Context.get(services, CoreFoundation) };
                    }),
                );
                const fs = yield* FileSystem.FileSystem;
                const folders = Array.dedupe(commands.flatMap(({ folder }) => Array.fromNullishOr(folder)).map((path) => resolve(root, path))).toSorted();
                yield* Effect.forEach(folders, (folder) => NxRuntime.lock(`${folder}.lock`), { discard: true });
                const builds = yield* Effect.forEach(
                    commands,
                    Effect.fnUntraced(function* ({ command, folder: buildFolder }, index) {
                        const folder = yield* UndefinedOr.match(buildFolder, { onUndefined: () => fs.makeTempDirectoryScoped(), onDefined: (path) => Effect.succeed(resolve(root, path)) });
                        const output = join(folder, `Distribution-${index}`);
                        const clear = fs.remove(output, { recursive: true, force: true });
                        yield* Effect.acquireRelease(clear, () => Effect.orDie(clear));
                        const distribution = join(output, 'Products');
                        const debugSymbols = join(output, 'dSYMs');
                        yield* runDeveloperTool([...command, `OBJROOT=${join(folder, 'Intermediates.noindex')}`, `SYMROOT=${join(folder, 'Build')}`, `DSTROOT=${distribution}`, `DWARF_DSYM_FOLDER_PATH=${debugSymbols}`, ...words], shell);
                        return yield* fs.glob(APPLICATIONS, { root: distribution }).pipe(
                            Effect.filterOrFail(Array.isReadonlyArrayNonEmpty, () => new Cause.NoSuchElementError(`No installable application from ${CommandLine.display(command)}`)),
                            Effect.map(Array.map((application) => ({ source: join(distribution, application), destination: join('/', application), debug: join(debugSymbols, `${basename(application)}.dSYM`) }))),
                        );
                    }),
                );
                const bundles = yield* Effect.forEach(
                    builds.flat(),
                    Effect.fnUntraced(function* ({ source, destination, debug }) {
                        const jobs = (yield* fs.exists(join(source, 'Contents', 'Library'))) ? yield* Effect.flatMap(runtime, ({ launchd }) => launchd.jobs(source)) : [];
                        const { LaunchAgents = [], LaunchDaemons } = Object.groupBy(jobs, ({ plist }) => basename(dirname(plist)));
                        const launchAgents = yield* Effect.forEach(
                            LaunchAgents,
                            Effect.fnUntraced(function* ({ plist, label, bundleProgram }) {
                                const agent = yield* Option.all({ label, program: Option.filter(bundleProgram, (path) => NxWorkspace.isContained(normalize(path))) }).pipe(Effect.fromOption(() => new Cause.UnknownError(plist, `${basename(plist)} states no label with a program inside ${basename(source)}`)));
                                yield* fs.access(join(source, agent.program));
                                return { label: agent.label, program: join(destination, agent.program) };
                            }),
                        );
                        const artifacts = symbols === undefined ? [] : [[(yield* fs.exists(debug)) ? debug : undefined, resolve(root, symbols, `${basename(destination)}.dSYM`)] as const];
                        return { destination, launchAgents, refreshDaemons: LaunchDaemons !== undefined, pairs: [[source, destination] as const, ...artifacts] };
                    }),
                );
                yield* delivery.install([...bundles.flatMap(({ pairs }) => pairs), ...executables], signProduct);
                const installTime = yield* DateTime.now;
                yield* Effect.forEach(
                    bundles.filter(({ launchAgents, refreshDaemons }) => launchAgents.length > 0 || refreshDaemons),
                    Effect.fnUntraced(function* ({ destination, launchAgents, refreshDaemons }) {
                        const { launchd, cf } = yield* runtime;
                        yield* refreshDaemons
                            ? cf.readBundle(destination).pipe(
                                  Effect.flatMap((bundle) => Effect.fromOption(Option.flatMap(bundle, Struct.get('executable')), () => new Cause.NoSuchElementError(`Missing executable in ${destination}`))),
                                  Effect.flatMap((executable) => runProcess([executable, '--refresh-services'], { cwd: root })),
                              )
                            : runProcess(['open', '-n', '-g', '-j', '-W', destination], { cwd: root });
                        yield* Effect.forEach(
                            launchAgents,
                            Effect.fnUntraced(function* ({ label, program }) {
                                const current = yield* launchd.start(label);
                                const { pid, executable, started } = DateTime.isLessThan(current.started, installTime) ? yield* launchd.start(label, { restart: true }) : current;
                                const installedPath = yield* fs.realPath(program);
                                yield* DateTime.isLessThan(started, installTime) || !Option.contains(executable, installedPath) ? Effect.fail(new Cause.UnknownError(executable, `${label} did not start the installed ${installedPath} (pid ${pid})`)) : Console.log(`${label}: pid ${pid} runs ${installedPath}`);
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
        yield* Effect.forEach(builtProducts, ({ destination }) => Console.log(`installed: ${destination}`), { discard: true });
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { installExecutor };
