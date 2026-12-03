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
        runs: Schema.String.pipe(Schema.NonEmptyArray, Schema.Array).annotate({
            description:
                "xcodebuild archive and build invocations the plugin infers, each taking -archivePath in a temporary folder, then run again with -showBuildSettings -json, whose rows of an application that installs name the bundle in the archive's Products, or at TARGET_BUILD_DIR after a build, as an archive strips its products and leaves out the object files a Debug binary's debug map names, and its INSTALL_PATH",
        }),
        symbols: Schema.optionalKey(Schema.String).annotate({ description: "Folder each installed application's dSYM is copied into from its archive's dSYMs folder where the archive holds one, replacing the one there, as <bundle>.dSYM, where crash reports and atos read it" }),
    }).annotate({
        title: 'Install application',
        description:
            "Builds each application, then, once every invocation succeeds, writes its PRODUCT_BUNDLE_IDENTIFIER row into replayd's ScreenCaptureApprovals.plist under the HOME its build settings state, both alert dates at 4000-01-01, a running replayd signaled to read it where an approval under the HOME of this process moved, so the application's first screen capture raises no alert, exchanges each bundle with the one installed at its INSTALL_PATH by one rename, or two where the volume exchanges none, launches each one holding Contents/Library/LaunchAgents once more with open -n -g -j -W, behind the user's windows, so its SMAppService registration replaces the agents still running the build it swapped out, and names each one whose Contents/MacOS holds the executable of a running process in the last line as needing a relaunch",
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
        yield* Effect.forEach(kept, ([from, to]) => Effect.when(Effect.andThen(fs.remove(to, { recursive: true, force: true }), fs.copy(from, to)), fs.exists(from)), { discard: true });
        const pairs = applications.map(({ folder, FULL_PRODUCT_NAME, INSTALL_PATH }) => [join(folder, FULL_PRODUCT_NAME), join(INSTALL_PATH, FULL_PRODUCT_NAME)] as const);
        yield* install(pairs);
        yield* Effect.forEach(pairs, ([, to]) => Effect.when(spawn(['open', '-n', '-g', '-j', '-W', to], { cwd }), fs.exists(join(to, 'Contents', 'Library', 'LaunchAgents'))), { discard: true });
        const running = new Set((yield* spawn(['ps', '-axo', 'comm='], { cwd })).split('\n').flatMap(ancestorDirectories));
        const replaced = pairs.filter(([, to]) => running.has(join(to, 'Contents', 'MacOS'))).map(([, to]) => basename(to, '.app'));
        yield* replaced.length === 0 ? Effect.void : Console.log(`${replaced.join(', ')} runs the build it launched from, relaunch it to run this one`);
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { execute };
