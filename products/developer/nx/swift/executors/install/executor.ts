import { homedir } from 'node:os';
import { basename, dirname, join, resolve } from 'node:path';
import { env } from 'node:process';
import { executor } from '@rasm/nx/executor';
import { install } from '@rasm/nx/install';
import { paths } from '@rasm/nx/paths';
import { run } from '@rasm/process/run';
import { Array, Console, Effect, FileSystem, Option, Predicate, Schema, Struct } from 'effect';
import { CommandLine } from 'effect/process';
import { runCommand } from '#/command';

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

// --- [OPERATIONS] ----------------------------------------------------------------------

const installXcodeRuns = Effect.fnUntraced(function* (runs: readonly Array.NonEmptyReadonlyArray<string>[], words: readonly string[], cwd: string, symbols: string | undefined) {
    const fs = yield* FileSystem.FileSystem;
    const stage = yield* fs.makeTempDirectoryScoped();
    const listed = yield* Effect.forEach(
        runs,
        Effect.fnUntraced(function* (argv, index) {
            const archive = join(stage, `${index}.xcarchive`);
            yield* runCommand([...argv, '-archivePath', archive, ...words], { cwd, stdin: 'inherit', stdout: 'inherit', stderr: 'inherit' });
            const { stdout } = yield* runCommand([...argv, ...words, '-showBuildSettings', '-json'], { cwd });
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
    const stale = yield* Effect.filter(approvals, ({ ledger, row, field }) => run(['plutil', '-extract', `${row}.${field}`, 'raw', '-n', '-o', '-', ledger], { cwd }).pipe(Effect.map(Struct.get('stdout')), Effect.option, Effect.map(Predicate.not(Option.contains(SILENCED_DATE)))), { concurrency: 'unbounded' });
    yield* Effect.forEach(
        stale,
        Effect.fnUntraced(function* ({ ledger, row, field }) {
            yield* fs.makeDirectory(dirname(ledger), { recursive: true });
            yield* Effect.when(
                run(['plutil', '-create', 'xml1', ledger], { cwd }),
                Effect.map(fs.exists(ledger), (present) => !present),
            );
            yield* Effect.ignore(run(['plutil', '-insert', row, '-dictionary', ledger], { cwd }));
            yield* run(['plutil', '-replace', `${row}.${field}`, '-date', SILENCED_DATE, ledger], { cwd });
        }),
        { discard: true },
    );
    yield* stale.some(({ home }) => home === env['HOME']) ? Effect.ignore(run(['killall', '-HUP', 'replayd'], { cwd })) : Effect.void;
    const kept = Array.cartesianWith(Array.fromNullishOr(symbols), applications, (folder, { archive, FULL_PRODUCT_NAME }) => [join(archive, 'dSYMs', `${FULL_PRODUCT_NAME}.dSYM`), resolve(cwd, folder, `${FULL_PRODUCT_NAME}.dSYM`)] as const);
    yield* Effect.forEach(kept, ([from, to]) => fs.remove(to, { recursive: true, force: true }).pipe(Effect.andThen(fs.makeDirectory(dirname(to), { recursive: true })), Effect.andThen(fs.copy(from, to)), Effect.when(fs.exists(from))), { concurrency: 'unbounded', discard: true });
    const pairs = applications.map(({ folder, FULL_PRODUCT_NAME, INSTALL_PATH }) => [join(folder, FULL_PRODUCT_NAME), join(INSTALL_PATH, FULL_PRODUCT_NAME)] as const);
    yield* install(pairs);
    yield* Effect.forEach(pairs, ([, to]) => Effect.when(run(['open', '-n', '-g', '-j', '-W', to], { cwd }), fs.exists(join(to, 'Contents', 'Library', 'LaunchAgents'))), { discard: true });
    const { stdout: processes } = yield* run(['ps', '-axo', 'comm='], { cwd });
    const running = new Set(processes.split('\n').flatMap((line) => paths.dirChain(line, false)));
    const replaced = pairs.filter(([, to]) => running.has(join(to, 'Contents', 'MacOS'))).map(([, to]) => basename(to, '.app'));
    yield* replaced.length > 0 ? Console.log(`stale until relaunch: ${replaced.join(', ')}`) : Effect.void;
});

const installProducts = (products: readonly { readonly run: Array.NonEmptyReadonlyArray<string>; readonly sign: Array.NonEmptyReadonlyArray<string>; readonly product: string }[], words: readonly string[], cwd: string) =>
    Effect.forEach(
        products,
        Effect.fnUntraced(function* ({ run: build, sign, product }) {
            const at = join(homedir(), '.local', 'bin', product);
            yield* runCommand([...build, ...words], { cwd, stdin: 'inherit', stdout: 'inherit', stderr: 'inherit' });
            const { stdout: bin } = yield* runCommand([...build, ...words, '--show-bin-path'], { cwd });
            yield* install([[join(bin.trim(), product), at]], (staged) => run([...sign, '--sign', 'Apple Development', staged], { cwd }));
            yield* Console.log(`installed: ${at}`);
        }),
        { discard: true },
    );

// --- [COMPOSITION] ---------------------------------------------------------------------

const installSwift = executor(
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
        dryRun: Schema.Boolean.annotate({ description: 'Prints planned install steps without building or replacing binaries, default from NX_DRY_RUN' }).pipe(Schema.optionalKey),
    }).annotate({
        description: "Installs SwiftPM executables into ~/.local/bin and Xcode applications into INSTALL_PATH atomically, approving screen capture in replayd's ScreenCaptureApprovals.plist, copying archived dSYMs, relaunching SMAppService LaunchAgents bundles, and reporting stale running processes",
    }),
    function* ({ runs, symbols, products, dryRun, __unparsed__: words }, { root: cwd }) {
        const preview = () =>
            Effect.forEach(runs, (argv) => Console.log(`would run: ${CommandLine.display([...argv, ...words])}`), { discard: true }).pipe(
                Effect.andThen(Effect.forEach(products, ({ run: build, product }) => Console.log(`would build and install ${product}: ${CommandLine.display([...build, ...words])}`), { discard: true })),
            );
        const execute = () => (runs.length > 0 ? installXcodeRuns(runs, words, cwd, symbols) : Effect.void).pipe(Effect.andThen(installProducts(products, words, cwd)));
        yield* dryRun ? preview() : execute();
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { installSwift };
