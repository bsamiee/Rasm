import { homedir, userInfo } from 'node:os';
import { basename, dirname, join, normalize, resolve } from 'node:path';
import { executor } from '@rasm/nx/executor';
import { NxWorkspace } from '@rasm/nx/workspace';
import { run } from '@rasm/process/child/run';
import { Array, Cause, Console, Effect, Equal, FileSystem, Option, PathFilter, Schema, Stream, Struct, UndefinedOr } from 'effect';
import { CommandLine } from 'effect/process';
import { runSanitized } from '#/run-sanitized';

// --- [CONSTANTS] -----------------------------------------------------------------------

const APPLICATIONS = PathFilter.select(['**/*.app', PathFilter.exclude('**/*.app/*')]);

// --- [MODELS] --------------------------------------------------------------------------

const Agent = Schema.Struct({ Label: Schema.NonEmptyString, BundleProgram: Schema.NonEmptyString });
const decodeAgent = Schema.decodeUnknownEffect(Agent);
const decodePid = Schema.decodeEffect(Schema.FiniteFromString.check(Schema.isInt()));

// --- [COMPOSITION] ---------------------------------------------------------------------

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
        yield* dryRun ? Cause.done([...runs.map(({ run: argv }) => `would run: ${CommandLine.display([...argv, ...words])}`), ...products.map(({ run: build, product }) => `would build and install ${product}: ${CommandLine.display([...build, ...words])}`)].join('\n')) : Effect.void;
        const delivery = yield* Effect.promise(() => import('@rasm/nx/delivery/install'));
        const shell = { cwd: root, stdin: 'inherit', stdout: 'inherit', stderr: 'inherit' } as const;
        const commands = yield* Effect.forEach(
            products,
            Effect.fnUntraced(function* ({ run: build, product, executable, sign }) {
                yield* runSanitized([...build, ...words], shell);
                return { source: resolve(root, executable), destination: join(homedir(), '.local', 'bin', product), sign };
            }),
        );
        const executables = commands.map(({ source, destination }) => [source, destination] as const);
        const signers = new Map(commands.map(({ sign, destination }) => [destination, sign]));
        const signProduct = (staged: string, destination: string) => UndefinedOr.match(signers.get(destination), { onUndefined: () => Effect.void, onDefined: (sign) => run([...sign, '--sign', 'Apple Development', staged], { cwd: root }).pipe(Effect.asVoid) });
        yield* Array.isReadonlyArrayNonEmpty(runs)
            ? Effect.gen(function* () {
                  const [{ Ffi }, { CoreFoundation }, { Notifications }, { Processes }] = yield* Effect.promise(() => Promise.all([import('@rasm/darwin/ffi'), import('@rasm/darwin/frameworks/core-foundation'), import('@rasm/darwin/notifications'), import('@rasm/darwin/processes')]));
                  const native = yield* Ffi.make;
                  const coreFoundation = yield* CoreFoundation.make.pipe(Effect.provideService(Ffi, native));
                  const processes = yield* Processes.make.pipe(Effect.provideServiceEffect(Notifications, Notifications.make), Effect.provideService(CoreFoundation, coreFoundation), Effect.provideService(Ffi, native));
                  const fs = yield* FileSystem.FileSystem;
                  const builds = yield* Effect.forEach(
                      runs,
                      Effect.fnUntraced(function* ({ run: argv, folder: configured }) {
                          const output = yield* UndefinedOr.match(configured, {
                              onUndefined: () => fs.makeTempDirectoryScoped(),
                              onDefined: (directory) => {
                                  const at = resolve(root, directory);
                                  return fs.makeDirectory(at, { recursive: true }).pipe(Effect.andThen(fs.makeTempDirectoryScoped({ directory: at })));
                              },
                          });
                          const folder = configured ?? output;
                          const distribution = join(output, 'Products');
                          const debugSymbols = join(output, 'dSYMs');
                          yield* runSanitized([...argv, `OBJROOT=${resolve(root, folder, 'Intermediates.noindex')}`, `SYMROOT=${resolve(root, folder, 'Build')}`, `DSTROOT=${distribution}`, `DWARF_DSYM_FOLDER_PATH=${debugSymbols}`, ...words], shell);
                          return yield* fs.glob(APPLICATIONS, { root: distribution }).pipe(
                              Effect.filterOrFail(Array.isReadonlyArrayNonEmpty, () => new Cause.NoSuchElementError(`No installable application from ${CommandLine.display(argv)}`)),
                              Effect.map(Array.map((application) => ({ source: join(distribution, application), destination: join('/', application), debug: join(debugSymbols, `${basename(application)}.dSYM`) }))),
                          );
                      }),
                  );
                  const bundles = yield* Effect.forEach(
                      builds.flat(),
                      Effect.fnUntraced(function* ({ source, destination, debug }) {
                          const directory = join(source, 'Contents', 'Library', 'LaunchAgents');
                          const agents = yield* Effect.forEach(
                              (yield* NxWorkspace.list(directory)).filter((name) => name.endsWith('.plist')),
                              Effect.fnUntraced(function* (name) {
                                  const { Label, BundleProgram } = yield* fs.readFile(join(directory, name)).pipe(
                                      Effect.flatMap(coreFoundation.decodePropertyList),
                                      Effect.flatMap(decodeAgent),
                                      Effect.filterOrFail(
                                          (agent) => NxWorkspace.isContained(normalize(agent.BundleProgram)),
                                          (agent) => new Cause.UnknownError(agent.BundleProgram, `Invalid program path for ${agent.Label}`),
                                      ),
                                  );
                                  yield* fs.access(join(source, BundleProgram));
                                  return { label: Label, program: join(destination, BundleProgram) };
                              }),
                          );
                          const artifacts = symbols === undefined ? [] : [[(yield* fs.exists(debug)) ? debug : undefined, resolve(root, symbols, `${basename(destination)}.dSYM`)] as const];
                          return { destination, agents, pairs: [[source, destination] as const, ...artifacts] };
                      }),
                  );
                  const running = yield* processes.list;
                  const prior = new Map(running.map(({ pid, started }) => [pid, started]));
                  const folders = new Set(Array.getSomes(yield* Effect.forEach(running, (process) => Option.match(process.executable, { onSome: Effect.succeedSome, onNone: () => processes.invocation(process).pipe(Effect.map(Struct.get('executable')), Effect.option) }))).map(dirname));
                  yield* delivery.install([...bundles.flatMap(({ pairs }) => pairs), ...executables], signProduct);
                  yield* Effect.forEach(
                      bundles.filter(({ agents }) => agents.length > 0),
                      Effect.fnUntraced(function* ({ destination, agents }) {
                          yield* run(['open', '-n', '-g', '-j', '-W', destination], { cwd: root });
                          yield* Effect.forEach(
                              agents,
                              Effect.fnUntraced(function* ({ label, program }) {
                                  const activate = Effect.fnUntraced(function* (...flags: readonly string[]) {
                                      const { stdout } = yield* run(['launchctl', 'kickstart', ...flags, '-p', `gui/${userInfo().uid}/${label}`], { cwd: root });
                                      return yield* processes.watch(yield* decodePid(stdout.trim())).pipe(
                                          Stream.filter(({ executable }) => !Option.contains(executable, '/usr/libexec/xpcproxy')),
                                          Stream.runHead,
                                          Effect.flatMap(Effect.fromOption),
                                      );
                                  });
                                  const current = yield* activate();
                                  const { pid, executable, started } = Equal.equals(prior.get(current.pid), current.started) ? yield* activate('-k') : current;
                                  const installed = yield* fs.realPath(program);
                                  yield* Equal.equals(prior.get(pid), started) || !Option.contains(executable, installed) ? Effect.fail(new Cause.UnknownError(executable, `${label} did not start the installed ${installed} (pid ${pid})`)) : Console.log(`${label}: pid ${pid} runs ${installed}`);
                              }),
                              { discard: true },
                          );
                      }),
                      { discard: true },
                  );
                  const stale = bundles.filter(({ agents, destination }) => agents.length === 0 && folders.has(join(destination, 'Contents', 'MacOS'))).map(({ destination }) => basename(destination, '.app'));
                  yield* Array.isReadonlyArrayNonEmpty(stale) ? Console.log(`stale until relaunch: ${stale.join(', ')}`) : Effect.void;
              })
            : delivery.install(executables, signProduct);
        yield* Effect.forEach(commands, ({ destination }) => Console.log(`installed: ${destination}`), { discard: true });
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { install };
