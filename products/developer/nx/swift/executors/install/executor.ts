import { homedir, userInfo } from 'node:os';
import { basename, dirname, join, normalize, resolve } from 'node:path';
import { executor } from '@rasm/nx/executor';
import { NxWorkspace } from '@rasm/nx/workspace';
import { run } from '@rasm/process/child/run';
import { Array, Cause, Console, Context, Effect, Equal, FileSystem, Layer, Option, Schema, String, UndefinedOr } from 'effect';
import { CommandLine } from 'effect/process';
import { runSanitized } from '#/run-sanitized';

// --- [MODELS] --------------------------------------------------------------------------

const Archive = Schema.Struct({ ApplicationProperties: Schema.optionalKey(Schema.Struct({ ApplicationPath: Schema.NonEmptyString })) });
const Settings = Schema.Struct({
    action: Schema.String,
    buildSettings: Schema.Struct({
        PRODUCT_TYPE: Schema.optionalKey(Schema.String),
        SKIP_INSTALL: Schema.optionalKey(Schema.String),
        TARGET_BUILD_DIR: Schema.String,
        FULL_PRODUCT_NAME: Schema.String,
        INSTALL_PATH: Schema.String,
        DEBUG_INFORMATION_FORMAT: Schema.optionalKey(Schema.String),
        DWARF_DSYM_FOLDER_PATH: Schema.optionalKey(Schema.String),
        DWARF_DSYM_FILE_NAME: Schema.optionalKey(Schema.String),
    }),
}).pipe(Schema.Array, Schema.fromJsonString);
const Agent = Schema.Struct({ Label: Schema.NonEmptyString, BundleProgram: Schema.NonEmptyString });

// --- [COMPOSITION] ---------------------------------------------------------------------

const install = executor(
    Schema.Struct({
        runs: Schema.String.pipe(Schema.NonEmptyArray, Schema.Array)
            .annotate({ description: 'xcodebuild archive and build invocations without their -archivePath', default: [] })
            .pipe(Schema.withDecodingDefaultKey(Effect.succeed([]))),
        symbols: Schema.optionalKey(Schema.String).annotate({ description: 'Folder each archived dSYM of an installed application is copied into, replacing the one there' }),
        products: Schema.Array(
            Schema.Struct({
                run: Schema.NonEmptyArray(Schema.String).annotate({ description: 'swift build invocation writing the product' }),
                sign: Schema.NonEmptyArray(Schema.String).annotate({ description: 'codesign invocation without its --sign <identity> and file' }),
                product: Schema.String.annotate({ description: 'Executable product to install' }),
            }),
        )
            .annotate({ description: 'SwiftPM executable products built, signed under Apple Development, and atomically installed into ~/.local/bin/<product>', default: [] })
            .pipe(Schema.withDecodingDefaultKey(Effect.succeed([]))),
        dryRun: executor.dryRun,
    }).annotate({ description: 'Installs signed SwiftPM executables and Xcode applications with their matching debug symbols, refreshes bundled LaunchAgents, and reports applications awaiting relaunch' }),
    function* ({ runs, symbols, products, dryRun, __unparsed__: words }, { root }) {
        yield* dryRun ? Cause.done([...runs.map((argv) => `would run: ${CommandLine.display([...argv, ...words])}`), ...products.map(({ run: build, product }) => `would build and install ${product}: ${CommandLine.display([...build, ...words])}`)].join('\n')) : Effect.void;
        const delivery = yield* Effect.promise(() => import('@rasm/nx/delivery/install'));
        const shell = { cwd: root, stdin: 'inherit', stdout: 'inherit', stderr: 'inherit' } as const;
        const commands = yield* Effect.forEach(
            products,
            Effect.fnUntraced(function* ({ run: build, product, sign }) {
                yield* runSanitized([...build, ...words], shell);
                const { stdout } = yield* runSanitized([...build, ...words, '--show-bin-path'], { cwd: root });
                return { source: join(stdout.trim(), product), destination: join(homedir(), '.local', 'bin', product), sign };
            }),
        );
        const executables = commands.map(({ source, destination }) => [source, destination] as const);
        const signers = new Map(commands.map(({ sign, destination }) => [destination, sign]));
        const signProduct = (staged: string, destination: string) => UndefinedOr.match(signers.get(destination), { onUndefined: () => Effect.void, onDefined: (sign) => run([...sign, '--sign', 'Apple Development', staged], { cwd: root }).pipe(Effect.asVoid) });
        yield* Array.isReadonlyArrayNonEmpty(runs)
            ? Effect.gen(function* () {
                  const [{ CoreFoundation }, { Processes }] = yield* Effect.promise(() => Promise.all([import('@rasm/darwin/frameworks/core-foundation'), import('@rasm/darwin/processes')]));
                  const darwin = yield* Layer.build(Layer.mergeAll(CoreFoundation.layer, Processes.layer));
                  const fs = yield* FileSystem.FileSystem;
                  const plist = (file: string) => fs.readFile(file).pipe(Effect.flatMap(Context.get(darwin, CoreFoundation).decodePropertyList));
                  const processes = Context.get(darwin, Processes);
                  const stage = yield* fs.makeTempDirectoryScoped();
                  const builds = yield* Effect.forEach(
                      runs,
                      Effect.fnUntraced(function* (argv, index) {
                          const archive = join(stage, `${index}.xcarchive`);
                          yield* runSanitized([...argv, '-archivePath', archive, ...words], shell);
                          const manifest = yield* plist(join(archive, 'Info.plist')).pipe(
                              Effect.flatMap(Schema.decodeUnknownEffect(Archive)),
                              Effect.catchReason('PlatformError', 'NotFound', () => Effect.undefined),
                          );
                          return yield* UndefinedOr.match(manifest?.ApplicationProperties?.ApplicationPath, {
                              onDefined: (path) =>
                                  Effect.succeed(path).pipe(
                                      Effect.filterOrFail(
                                          (application) => NxWorkspace.isContained(normalize(application)) && application.endsWith('.app'),
                                          (application) => new Cause.UnknownError(application, `Invalid archive application path in ${archive}`),
                                      ),
                                      Effect.map((application) => [{ source: join(archive, 'Products', application), destination: join('/', application), debug: join(archive, 'dSYMs', `${basename(application)}.dSYM`) }]),
                                  ),
                              onUndefined: () =>
                                  runSanitized([...argv, ...words, '-showBuildSettings', '-json'], { cwd: root }).pipe(
                                      Effect.flatMap(({ stdout }) => Schema.decodeEffect(Settings)(stdout)),
                                      Effect.map((rows) => rows.filter(({ buildSettings }) => buildSettings.PRODUCT_TYPE === 'com.apple.product-type.application' && buildSettings.SKIP_INSTALL !== 'YES')),
                                      Effect.filterOrFail(Array.isReadonlyArrayNonEmpty, () => new Cause.NoSuchElementError(`No installable application from ${CommandLine.display(argv)}`)),
                                      Effect.map((apps) =>
                                          apps.map(({ action, buildSettings }) => ({
                                              source: join(action === 'archive' ? join(archive, 'Products', buildSettings.INSTALL_PATH) : buildSettings.TARGET_BUILD_DIR, buildSettings.FULL_PRODUCT_NAME),
                                              destination: join(buildSettings.INSTALL_PATH, buildSettings.FULL_PRODUCT_NAME),
                                              debug:
                                                  action === 'archive'
                                                      ? join(archive, 'dSYMs', `${buildSettings.FULL_PRODUCT_NAME}.dSYM`)
                                                      : Option.all({
                                                            format: Option.liftPredicate(buildSettings.DEBUG_INFORMATION_FORMAT, (format) => format === 'dwarf-with-dsym'),
                                                            folder: Option.liftPredicate(buildSettings.DWARF_DSYM_FOLDER_PATH ?? '', String.isNonEmpty),
                                                            file: Option.liftPredicate(buildSettings.DWARF_DSYM_FILE_NAME ?? '', String.isNonEmpty),
                                                        }).pipe(
                                                            Option.map(({ folder, file }) => join(folder, file)),
                                                            Option.getOrUndefined,
                                                        ),
                                          })),
                                      ),
                                  ),
                          });
                      }),
                  );
                  const bundles = yield* Effect.forEach(
                      builds.flat(),
                      Effect.fnUntraced(function* ({ source, destination, debug }) {
                          const directory = join(source, 'Contents', 'Library', 'LaunchAgents');
                          const agents = yield* Effect.forEach(
                              (yield* NxWorkspace.list(directory)).filter((name) => name.endsWith('.plist')),
                              Effect.fnUntraced(function* (name) {
                                  const { Label, BundleProgram } = yield* plist(join(directory, name)).pipe(
                                      Effect.flatMap(Schema.decodeUnknownEffect(Agent)),
                                      Effect.filterOrFail(
                                          (agent) => NxWorkspace.isContained(normalize(agent.BundleProgram)),
                                          (agent) => new Cause.UnknownError(agent.BundleProgram, `Invalid program path for ${agent.Label}`),
                                      ),
                                  );
                                  yield* fs.access(join(source, BundleProgram));
                                  return { label: Label, program: join(destination, BundleProgram) };
                              }),
                          );
                          const artifacts = symbols === undefined ? [] : [[debug !== undefined && (yield* fs.exists(debug)) ? debug : undefined, resolve(root, symbols, `${basename(destination)}.dSYM`)] as const];
                          return { destination, agents, pairs: [[source, destination] as const, ...artifacts] };
                      }),
                  );
                  const running = yield* processes.list;
                  const prior = new Map(running.map(({ pid, started }) => [pid, started]));
                  const folders = new Set(running.flatMap(({ executable }) => Option.toArray(executable).map(dirname)));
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
                                      return yield* processes.instance(yield* Schema.decodeEffect(Schema.FiniteFromString.check(Schema.isInt()))(stdout.trim()));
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
