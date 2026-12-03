import { basename, dirname, join, resolve, sep } from 'node:path';
import { env } from 'node:process';
import { inside } from '@rasm/nx/files';
import { installed } from '@rasm/nx/installation';
import { executor, spawned, Words } from '@rasm/nx/runtime';
import { Array, Config, Effect, FileSystem, Function, Option, Record, Result, Schema, String, Struct } from 'effect';
import { CommandLine } from 'effect/process';

// --- [MODELS] --------------------------------------------------------------------------

class Run extends Schema.Opaque<Run>()(
    Schema.Struct({
        runs: Schema.String.pipe(Schema.NonEmptyArray, Schema.Array).annotate({ description: 'Invocations the plugin infers, each a program and its arguments' }),
        applications: Schema.String.pipe(Schema.Array, Schema.optionalKey).annotate({
            description:
                "Bundle names of the applications the invocations archive, each invocation taking -archivePath <n>.xcarchive in a temporary folder, once every invocation succeeds each bundle under an archive's Products copied beside its path below / and put there by one renamex_np, RENAME_SWAP exchanging it with the bundle installed there, or where the volume refuses that rename with ENOTSUP, EINVAL, or EXDEV by two renames moving the installed bundle aside first, leaving the path empty between them, so a failed invocation leaves the installed bundle untouched, then each one holding Contents/Library/LaunchAgents launched once more with open -n -g -j -W, behind the user's windows, so its SMAppService registration replaces the agents still running the build it swapped out, and one whose Contents/MacOS holds the executable a running process launched from named in the last line as needing a relaunch",
        }),
        results: Schema.String.pipe(Schema.Array, Schema.optionalKey).annotate({
            description:
                "Result bundle paths, each removed before the first invocation runs, as xcodebuild refuses a result bundle path that exists, the invocation at a path's index writing its bundle through -resultBundlePath into a temporary folder that every bundle leaves for its path once the last invocation ends, as xcodebuild resolves the package graph again at each write under the root of a package it tests and invalidates the test bundles it runs",
        }),
        built: Schema.String.pipe(Schema.NonEmptyArray, Schema.Array, Schema.optionalKey).annotate({
            description:
                "Invocations printing xcodebuild -showBuildSettings -json for the runs, whose rows of an application that installs name the bundle at TARGET_BUILD_DIR the swap takes in place of an archive, and its INSTALL_PATH, and are approved as approved rows are, the runs taking no -archivePath, as an archive strips its products and leaves out the object files a Debug binary's debug map names",
        }),
        approved: Schema.String.pipe(Schema.NonEmptyArray, Schema.Array, Schema.optionalKey).annotate({
            description:
                "Invocations printing xcodebuild -showBuildSettings -json for the archived runs, run once every invocation succeeds, whose rows of an application that installs write its PRODUCT_BUNDLE_IDENTIFIER row into replayd's ScreenCaptureApprovals.plist under the HOME the row states, both alert dates at 4000-01-01, before the swap, a running replayd signaled to read it where an approval under the HOME of this process moved, so the application's first screen capture raises no alert",
        }),
        symbols: Schema.optionalKey(Schema.String).annotate({ description: "Folder each swapped application's dSYM is copied into from its archive's dSYMs folder where the archive holds one, replacing the one there, as <bundle>.dSYM, where crash reports and atos read it" }),
        dryRun: Schema.optionalKey(Schema.Boolean).annotate({ description: 'Prints each invocation and runs none' }),
        __unparsed__: Words,
        outputs: Schema.String.pipe(Schema.Array, Schema.optionalKey).annotate({ description: "Files the configuration writes, which the target's outputs name through {options.outputs.<n>}" }),
    }).annotate({ title: 'Run', description: "Runs swift and xcodebuild invocations in order with Nx's per-task environment removed and git status.branch off after the caller's GIT_CONFIG_<n> entries, stopping at the first failure" }),
) {}
const Products = Schema.Array(
    Schema.Struct({ buildSettings: Schema.Struct({ PRODUCT_TYPE: Schema.String, SKIP_INSTALL: Schema.optionalKey(Schema.String), TARGET_BUILD_DIR: Schema.String, FULL_PRODUCT_NAME: Schema.String, INSTALL_PATH: Schema.String, HOME: Schema.String, PRODUCT_BUNDLE_IDENTIFIER: Schema.optionalKey(Schema.String) }) }),
).pipe(Schema.fromJsonString);

// --- [OPERATIONS] ----------------------------------------------------------------------

const configured = Config.map(Config.withDefault(Config.Int('GIT_CONFIG_COUNT'), 0), (count) => ({ GIT_CONFIG_COUNT: `${count + 1}`, [`GIT_CONFIG_KEY_${count}`]: 'status.branch', [`GIT_CONFIG_VALUE_${count}`]: 'false' }));

const commands = Effect.fnUntraced(function* ({ runs, applications = [], results = [], built, approved, symbols, dryRun: dry = false, __unparsed__: words = [] }: typeof Run.Encoded, root: string) {
    const [fs, stated] = yield* Effect.all([FileSystem.FileSystem, configured]);
    const cleared = Record.map(
        Record.filter(env, (_, name) => name.startsWith('NX_') || name === 'LERNA_PACKAGE_NAME'),
        Function.constUndefined,
    );
    const archiving = applications.length > 0 && built === undefined;
    const stage = yield* (!archiving && results.length === 0) || dry ? Effect.succeedNone : Effect.asSome(fs.makeTempDirectoryScoped());
    const archives = Option.filter(stage, () => archiving);
    const bundles = Option.match(stage, { onNone: () => [], onSome: (at) => results.map((kept, index) => ({ written: join(at, `${index}.xcresult`), kept: resolve(root, kept) })) });
    yield* Effect.forEach(dry ? [] : results, (at) => fs.remove(resolve(root, at), { recursive: true, force: true }), { discard: true });
    const success = yield* Effect.reduce(
        runs,
        (): boolean => true,
        (passed, invocation, index) =>
            passed && !dry
                ? spawned([...invocation, ...words, ...Option.match(archives, { onNone: () => [], onSome: (at) => ['-archivePath', join(at, `${index}.xcarchive`)] }), ...Option.match(Array.get(bundles, index), { onNone: () => [], onSome: ({ written }) => ['-resultBundlePath', written] })], {
                      cwd: root,
                      env: { ...cleared, ...stated },
                      stdin: 'inherit',
                      stdout: 'inherit',
                      stderr: 'inherit',
                  }).pipe(
                      Effect.as(true),
                      Effect.catchReason('NxError', 'Exited', () => Effect.succeed(false)),
                  )
                : Effect.as(dry ? Effect.logInfo(`Would run ${CommandLine.display(invocation)}`) : Effect.void, passed),
    );
    const ended = yield* Effect.filter(bundles, ({ written }) => fs.exists(written));
    yield* Effect.forEach(ended, ({ written, kept }) => Effect.andThen(fs.makeDirectory(dirname(kept), { recursive: true }), fs.rename(written, kept)), { discard: true });
    const archived = yield* Effect.forEach(success ? Option.toArray(archives) : [], (at) =>
        Effect.map(
            fs.readDirectory(at, { recursive: true }),
            Array.filterMap((entry) => {
                const [archive, , ...placed] = String.split(entry, sep);
                return applications.includes(basename(entry)) ? Result.succeed({ moved: [join(at, entry), join(sep, ...placed)] as const, dsym: join(at, archive, 'dSYMs', `${basename(entry)}.dSYM`) }) : Result.failVoid;
            }),
        ),
    );
    const installing = yield* Effect.map(
        Effect.forEach(success && !dry ? (built ?? approved ?? []) : [], (invocation) =>
            spawned([...invocation, ...words], { cwd: root, env: { ...cleared, ...stated } }).pipe(Effect.flatMap(Schema.decodeEffect(Products)), Effect.map(Array.filter(({ buildSettings: { PRODUCT_TYPE, SKIP_INSTALL } }) => PRODUCT_TYPE === 'com.apple.product-type.application' && SKIP_INSTALL !== 'YES'))),
        ),
        Array.flatten,
    );
    const silenced = '4000-01-01T00:00:00Z';
    const approvals = installing.flatMap(({ buildSettings: { HOME, PRODUCT_BUNDLE_IDENTIFIER } }) =>
        Array.fromNullishOr(PRODUCT_BUNDLE_IDENTIFIER).map((identifier) => ({ home: HOME, ledger: join(HOME, 'Library', 'Group Containers', 'group.com.apple.replayd', 'ScreenCaptureApprovals.plist'), key: identifier.replaceAll('.', globalThis.String.raw`\.`) })),
    );
    yield* Effect.forEach(
        Array.dedupe(approvals.map(Struct.get('ledger'))),
        (ledger) =>
            Effect.andThen(
                fs.makeDirectory(dirname(ledger), { recursive: true }),
                Effect.when(
                    spawned(['plutil', '-create', 'xml1', ledger], { cwd: root }),
                    Effect.map(fs.exists(ledger), (held) => !held),
                ),
            ),
        { discard: true },
    );
    yield* Effect.forEach(approvals, ({ ledger, key }) => Effect.catchReason(spawned(['plutil', '-extract', key, 'xml1', '-o', '/dev/null', ledger], { cwd: root }), 'NxError', 'Exited', () => spawned(['plutil', '-insert', key, '-dictionary', ledger], { cwd: root })), { discard: true });
    const rewritten = yield* Effect.filter(Array.cartesian(approvals, ['kScreenCaptureApprovalLastAlerted', 'kScreenCapturePrivacyHintDate']), ([{ ledger, key }, field]) =>
        spawned(['plutil', '-extract', `${key}.${field}`, 'raw', '-o', '-', ledger], { cwd: root }).pipe(
            Effect.catchReason('NxError', 'Exited', () => Effect.succeed('')),
            Effect.map((printed) => printed.trim() !== silenced),
            Effect.tap((stale) => Effect.when(spawned(['plutil', '-replace', `${key}.${field}`, '-date', silenced, ledger], { cwd: root }), Effect.succeed(stale))),
        ),
    );
    yield* Effect.when(
        Effect.catchReason(spawned(['killall', '-HUP', 'replayd'], { cwd: root }), 'NxError', 'Exited', () => Effect.void),
        Effect.succeed(rewritten.some(([{ home }]) => home === env['HOME'])),
    );
    const products = built === undefined ? [] : installing.map(({ buildSettings: { TARGET_BUILD_DIR, FULL_PRODUCT_NAME, INSTALL_PATH } }) => [join(TARGET_BUILD_DIR, FULL_PRODUCT_NAME), join(INSTALL_PATH, FULL_PRODUCT_NAME)] as const);
    const staged = [...archived.flat().map(({ moved }) => moved), ...products];
    const kept = Option.match(Option.fromUndefinedOr(symbols), { onNone: () => [], onSome: (folder) => archived.flat().map(({ moved: [from], dsym }) => [dsym, join(resolve(root, folder), `${basename(from)}.dSYM`)] as const) });
    const archivedSymbols = yield* Effect.filter(kept, ([from]) => fs.exists(from));
    yield* Effect.forEach(archivedSymbols, ([from, to]) => Effect.andThen(fs.remove(to, { recursive: true, force: true }), fs.copy(from, to)), { discard: true });
    const running = yield* installed(staged);
    const registering = yield* Effect.filter(staged, ([, to]) => fs.exists(join(to, 'Contents', 'Library', 'LaunchAgents')));
    yield* Effect.forEach(registering, ([, to]) => spawned(['open', '-n', '-g', '-j', '-W', to], { cwd: root }), { discard: true });
    const stale = staged.filter(([, to]) => running.some(inside(join(to, 'Contents', 'MacOS'))));
    yield* stale.length === 0 ? Effect.void : Effect.logInfo(`${stale.map(([, to]) => basename(to, '.app')).join(', ')} runs the build it launched from, relaunch it to run this one`);
    return { success };
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const execute = executor(Run, function* (stated, context) {
    return yield* commands(stated, context.root);
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { commands, configured, execute, Run };
