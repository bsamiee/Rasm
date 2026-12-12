import { homedir, userInfo } from 'node:os';
import { basename, dirname, join, resolve } from 'node:path';
import { env } from 'node:process';
import { executor } from '@rasm/nx/executor';
import { paths } from '@rasm/nx/workspace/paths';
import { run } from '@rasm/process/child/run';
import { Array, Cause, Console, Context, Effect, FileSystem, Layer, Option, Predicate, Schema, Struct } from 'effect';
import { CommandLine } from 'effect/process';
import { runSanitized } from '#/run-sanitized';

// --- [CONSTANTS] -----------------------------------------------------------------------

const SILENCED_DATE = '4000-01-01T00:00:00Z';

// --- [MODELS] --------------------------------------------------------------------------

const Settings = Schema.Struct({
    action: Schema.String,
    buildSettings: Schema.Struct({
        PRODUCT_TYPE: Schema.String,
        SKIP_INSTALL: Schema.optionalKey(Schema.String),
        TARGET_BUILD_DIR: Schema.String,
        FULL_PRODUCT_NAME: Schema.String,
        INSTALL_PATH: Schema.String,
        HOME: Schema.String,
        PRODUCT_BUNDLE_IDENTIFIER: Schema.optionalKey(Schema.String),
    }),
}).pipe(Schema.Array, Schema.fromJsonString);
const Agent = Schema.Struct({ Label: Schema.String, BundleProgram: Schema.String });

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
    }).annotate({
        description:
            "Installs SwiftPM executables into ~/.local/bin and Xcode applications into INSTALL_PATH atomically, approving screen capture in replayd's ScreenCaptureApprovals.plist, copying archived dSYMs, relaunching SMAppService LaunchAgents bundles, proving each LaunchAgents job runs its installed program, and reporting stale running processes",
    }),
    function* ({ runs, symbols, products, dryRun, __unparsed__: words }, { root }) {
        yield* dryRun
            ? Effect.forEach([...runs.map((argv) => `would run: ${CommandLine.display([...argv, ...words])}`), ...products.map(({ run: build, product }) => `would build and install ${product}: ${CommandLine.display([...build, ...words])}`)], (line) => Console.log(line), { discard: true })
            : (Array.isReadonlyArrayNonEmpty(runs)
                  ? Effect.gen(function* () {
                        const [{ CoreFoundation }, { Processes }, delivery] = yield* Effect.promise(() => Promise.all([import('@rasm/darwin/frameworks/core-foundation'), import('@rasm/darwin/processes'), import('@rasm/nx/delivery/install')]));
                        const darwin = yield* Layer.build(Layer.mergeAll(CoreFoundation.layer, Processes.layer));
                        const fs = yield* FileSystem.FileSystem;
                        const coreFoundation = Context.get(darwin, CoreFoundation);
                        const processes = Context.get(darwin, Processes);
                        const stage = yield* fs.makeTempDirectoryScoped();
                        const listed = yield* Effect.forEach(
                            runs,
                            Effect.fnUntraced(function* (argv, index) {
                                const archive = join(stage, `${index}.xcarchive`);
                                yield* runSanitized([...argv, '-archivePath', archive, ...words], { cwd: root, stdin: 'inherit', stdout: 'inherit', stderr: 'inherit' });
                                const { stdout } = yield* runSanitized([...argv, ...words, '-showBuildSettings', '-json'], { cwd: root });
                                const rows = yield* Schema.decodeEffect(Settings)(stdout);
                                return rows.map(({ action, buildSettings }) => ({ ...buildSettings, archive, folder: action === 'archive' ? join(archive, 'Products', buildSettings.INSTALL_PATH) : buildSettings.TARGET_BUILD_DIR }));
                            }),
                        );
                        const applications = listed.flat().filter(({ PRODUCT_TYPE, SKIP_INSTALL }) => PRODUCT_TYPE === 'com.apple.product-type.application' && SKIP_INSTALL !== 'YES');
                        const approvals = applications.flatMap(({ HOME, PRODUCT_BUNDLE_IDENTIFIER }) =>
                            Array.cartesianWith(Array.fromNullishOr(PRODUCT_BUNDLE_IDENTIFIER), ['kScreenCaptureApprovalLastAlerted', 'kScreenCapturePrivacyHintDate'], (identifier, field) => ({
                                home: HOME,
                                ledger: join(HOME, 'Library', 'Group Containers', 'group.com.apple.replayd', 'ScreenCaptureApprovals.plist'),
                                row: identifier.replaceAll('.', String.raw`\.`),
                                field,
                            })),
                        );
                        const stale = yield* Effect.filter(approvals, ({ ledger, row, field }) => run(['plutil', '-extract', `${row}.${field}`, 'raw', '-n', '-o', '-', ledger], { cwd: root }).pipe(Effect.map(Struct.get('stdout')), Effect.option, Effect.map(Predicate.not(Option.contains(SILENCED_DATE)))), {
                            concurrency: 'unbounded',
                        });
                        yield* Effect.forEach(
                            stale,
                            Effect.fnUntraced(function* ({ ledger, row, field }) {
                                yield* fs.makeDirectory(dirname(ledger), { recursive: true });
                                yield* Effect.when(
                                    run(['plutil', '-create', 'xml1', ledger], { cwd: root }),
                                    Effect.map(fs.exists(ledger), (present) => !present),
                                );
                                yield* run(['plutil', '-insert', row, '-dictionary', ledger], { cwd: root }).pipe(Effect.ignore);
                                yield* run(['plutil', '-replace', `${row}.${field}`, '-date', SILENCED_DATE, ledger], { cwd: root });
                            }),
                            { discard: true },
                        );
                        if (stale.some(({ home }) => home === env['HOME'])) {
                            yield* run(['killall', '-HUP', 'replayd'], { cwd: root }).pipe(Effect.ignore);
                        }
                        const kept = Array.cartesianWith(Array.fromNullishOr(symbols), applications, (folder, { archive, FULL_PRODUCT_NAME }) => [join(archive, 'dSYMs', `${FULL_PRODUCT_NAME}.dSYM`), resolve(root, folder, `${FULL_PRODUCT_NAME}.dSYM`)] as const);
                        yield* Effect.forEach(kept, ([from, to]) => fs.remove(to, { recursive: true, force: true }).pipe(Effect.andThen(fs.makeDirectory(dirname(to), { recursive: true })), Effect.andThen(fs.copy(from, to)), Effect.when(fs.exists(from))), { concurrency: 'unbounded', discard: true });
                        const pairs = applications.map(({ folder, FULL_PRODUCT_NAME, INSTALL_PATH }) => [join(folder, FULL_PRODUCT_NAME), join(INSTALL_PATH, FULL_PRODUCT_NAME)] as const);
                        const running = new Set((yield* processes.list).flatMap(({ executable }) => Option.toArray(executable).flatMap(paths.ancestors)));
                        yield* delivery.install(pairs);
                        const bundles = yield* Effect.forEach(pairs, ([, to]) =>
                            fs.readDirectory(join(to, 'Contents', 'Library', 'LaunchAgents')).pipe(
                                Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeed(Array.empty<string>())),
                                Effect.flatMap(Effect.forEach((name) => fs.readFile(join(to, 'Contents', 'Library', 'LaunchAgents', name)).pipe(Effect.flatMap(coreFoundation.decodePropertyList), Effect.flatMap(Schema.decodeUnknownEffect(Agent))))),
                                Effect.map((agents) => ({ to, agents })),
                            ),
                        );
                        yield* Effect.forEach(
                            bundles.filter(({ agents }) => Array.isReadonlyArrayNonEmpty(agents)),
                            ({ to }) => run(['open', '-n', '-g', '-j', '-W', to], { cwd: root }),
                            { discard: true },
                        );
                        yield* Effect.forEach(
                            bundles.flatMap(({ to, agents }) => agents.map((agent) => ({ ...agent, to }))),
                            Effect.fnUntraced(function* ({ Label, BundleProgram, to }) {
                                const { stdout } = yield* run(['launchctl', 'kickstart', '-p', `gui/${userInfo().uid}/${Label}`], { cwd: root });
                                const pid = yield* Schema.decodeEffect(Schema.FiniteFromString.check(Schema.isInt()))(stdout.trim());
                                const [{ executable }, installed] = yield* Effect.all([processes.instance(pid), fs.realPath(join(to, BundleProgram))]);
                                if (!Option.contains(executable, installed)) {
                                    return yield* new Cause.UnknownError(executable, `${Label} runs ${Option.getOrElse(executable, () => 'no executable')} as pid ${pid}, not ${installed}`);
                                }
                                yield* Console.log(`${Label}: pid ${pid} runs ${installed}`);
                            }),
                            { discard: true },
                        );
                        const replaced = pairs.filter(([, to]) => running.has(join(to, 'Contents', 'MacOS'))).map(([, to]) => basename(to, '.app'));
                        if (Array.isReadonlyArrayNonEmpty(replaced)) {
                            yield* Console.log(`stale until relaunch: ${replaced.join(', ')}`);
                        }
                    })
                  : Effect.void
              ).pipe(
                  Effect.andThen(
                      Effect.forEach(
                          products,
                          Effect.fnUntraced(function* ({ run: build, sign, product }) {
                              const delivery = yield* Effect.promise(() => import('@rasm/nx/delivery/install'));
                              const at = join(homedir(), '.local', 'bin', product);
                              yield* runSanitized([...build, ...words], { cwd: root, stdin: 'inherit', stdout: 'inherit', stderr: 'inherit' });
                              const { stdout } = yield* runSanitized([...build, ...words, '--show-bin-path'], { cwd: root });
                              yield* delivery.install([[join(stdout.trim(), product), at]], (staged) => run([...sign, '--sign', 'Apple Development', staged], { cwd: root }));
                              yield* Console.log(`installed: ${at}`);
                          }),
                          { discard: true },
                      ),
                  ),
              );
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { install };
