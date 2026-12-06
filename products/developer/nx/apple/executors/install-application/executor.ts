import { basename, dirname, join, resolve } from 'node:path';
import { env } from 'node:process';
import { install } from '@rasm/nx/install';
import { executor, spawn } from '@rasm/nx/runtime';
import { Array, Boolean, Console, Effect, FileSystem, Option, Predicate, Schema } from 'effect';
import { ancestorDirectories } from 'nx/src/utils/registry-config/utils';
import { execute as run } from '#/executors/run/executor';

// --- [MODELS] --------------------------------------------------------------------------

const Settings = Schema.Struct({
    action: Schema.String,
    buildSettings: Schema.Struct({ PRODUCT_TYPE: Schema.String, SKIP_INSTALL: Schema.optionalKey(Schema.String), TARGET_BUILD_DIR: Schema.String, FULL_PRODUCT_NAME: Schema.String, INSTALL_PATH: Schema.String, HOME: Schema.String, PRODUCT_BUNDLE_IDENTIFIER: Schema.optionalKey(Schema.String) }),
}).pipe(Schema.Array, Schema.fromJsonString);

// --- [COMPOSITION] ---------------------------------------------------------------------

const execute = executor(
    Schema.Struct({
        runs: Schema.String.pipe(Schema.NonEmptyArray, Schema.Array).annotate({ description: 'xcodebuild archive and build invocations without their -archivePath' }),
        symbols: Schema.optionalKey(Schema.String).annotate({ description: 'Folder each archived dSYM of an installed application is copied into, replacing the one there' }),
    }).annotate({
        description:
            "Runs every invocation, then for each built application that installs sets its alert dates in replayd's ScreenCaptureApprovals.plist to 4000-01-01, so screen capture raises no alert, swaps the bundle over the one at INSTALL_PATH, launches one holding Contents/Library/LaunchAgents in the background, so SMAppService registers its agents again, and names each one still running the replaced build",
    }),
    function* ({ runs, symbols, __unparsed__: words }, context) {
        const { root: cwd } = context;
        const fs = yield* FileSystem.FileSystem;
        const stage = yield* fs.makeTempDirectoryScoped();
        const listed = yield* Effect.forEach(
            runs,
            Effect.fnUntraced(function* (argv, index) {
                const archive = join(stage, `${index}.xcarchive`);
                yield* Effect.promise(() => run({ runs: [[...argv, '-archivePath', archive]], __unparsed__: words }, context));
                const rows = yield* Effect.flatMap(spawn([...argv, ...words, '-showBuildSettings', '-json'], { cwd }), Schema.decodeEffect(Settings));
                return rows.map(({ action, buildSettings }) => ({ ...buildSettings, archive, folder: action === 'archive' ? join(archive, 'Products', buildSettings.INSTALL_PATH) : buildSettings.TARGET_BUILD_DIR }));
            }),
        );
        const applications = listed.flat().filter(({ PRODUCT_TYPE, SKIP_INSTALL }) => PRODUCT_TYPE === 'com.apple.product-type.application' && SKIP_INSTALL !== 'YES');
        const silenced = '4000-01-01T00:00:00Z';
        const approvals = applications.flatMap(({ HOME, PRODUCT_BUNDLE_IDENTIFIER }) =>
            Array.cartesianWith(Array.fromNullishOr(PRODUCT_BUNDLE_IDENTIFIER), ['kScreenCaptureApprovalLastAlerted', 'kScreenCapturePrivacyHintDate'], (identifier, field) => ({
                home: HOME,
                ledger: join(HOME, 'Library', 'Group Containers', 'group.com.apple.replayd', 'ScreenCaptureApprovals.plist'),
                row: identifier.replaceAll('.', String.raw`\.`),
                field,
            })),
        );
        const stale = yield* Effect.filter(approvals, ({ ledger, row, field }) => spawn(['plutil', '-extract', `${row}.${field}`, 'raw', '-n', '-o', '-', ledger], { cwd }).pipe(Effect.option, Effect.map(Predicate.not(Option.contains(silenced)))));
        yield* Effect.forEach(
            stale,
            Effect.fnUntraced(function* ({ ledger, row, field }) {
                yield* fs.makeDirectory(dirname(ledger), { recursive: true });
                yield* Effect.when(spawn(['plutil', '-create', 'xml1', ledger], { cwd }), Effect.map(fs.exists(ledger), Boolean.not));
                yield* Effect.ignore(spawn(['plutil', '-insert', row, '-dictionary', ledger], { cwd }));
                yield* spawn(['plutil', '-replace', `${row}.${field}`, '-date', silenced, ledger], { cwd });
            }),
            { discard: true },
        );
        yield* stale.some(({ home }) => home === env['HOME']) ? Effect.ignore(spawn(['killall', '-HUP', 'replayd'], { cwd })) : Effect.void;
        const kept = Array.cartesianWith(Array.fromNullishOr(symbols), applications, (folder, { archive, FULL_PRODUCT_NAME }) => [join(archive, 'dSYMs', `${FULL_PRODUCT_NAME}.dSYM`), resolve(cwd, folder, `${FULL_PRODUCT_NAME}.dSYM`)] as const);
        yield* Effect.forEach(kept, ([from, to]) => fs.remove(to, { recursive: true, force: true }).pipe(Effect.andThen(fs.copy(from, to)), Effect.when(fs.exists(from))), { discard: true });
        const pairs = applications.map(({ folder, FULL_PRODUCT_NAME, INSTALL_PATH }) => [join(folder, FULL_PRODUCT_NAME), join(INSTALL_PATH, FULL_PRODUCT_NAME)] as const);
        yield* install(pairs);
        yield* Effect.forEach(pairs, ([, to]) => Effect.when(spawn(['open', '-n', '-g', '-j', '-W', to], { cwd }), fs.exists(join(to, 'Contents', 'Library', 'LaunchAgents'))), { discard: true });
        const running = new Set((yield* spawn(['ps', '-axo', 'comm='], { cwd })).split('\n').flatMap(ancestorDirectories));
        const replaced = pairs.filter(([, to]) => running.has(join(to, 'Contents', 'MacOS'))).map(([, to]) => basename(to, '.app'));
        yield* replaced.length === 0 ? Effect.void : Console.log(`stale until relaunch: ${replaced.join(', ')}`);
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { execute };
