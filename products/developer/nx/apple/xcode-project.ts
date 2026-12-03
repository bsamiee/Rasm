import { machine } from 'node:os';
import { basename, dirname, extname, join, relative, resolve } from 'node:path';
import { arch, platform } from 'node:process';
import { fileURLToPath } from 'node:url';
import { escapeGlob, type TargetConfiguration } from '@nx/devkit';
import { emitPluginWorkerLog, hashFile } from '@nx/devkit/internal';
import { globFiles, isWorkspacePath } from '@rasm/nx/files';
import type { Workspace } from '@rasm/nx/inference';
import nx from '@rasm/nx/package.json' with { type: 'json' };
import { spawn } from '@rasm/nx/runtime';
import { Array, Cause, Config, Effect, FileSystem, Glob, Option, Predicate, Record, Result, Schema, Struct } from 'effect';
import { workspaceDataDirectoryForWorkspace } from 'nx/src/utils/cache-directory';
import generated from '#/generators.json' with { type: 'json' };
import plugin from '#/package.json' with { type: 'json' };
import type { swiftPackages } from '#/swift-package';
import { INPUTS, workspacePath } from '#/targets';

// --- [TYPES] ---------------------------------------------------------------------------

type Container = Effect.Success<ReturnType<typeof xcodeContainers>>[number];

// --- [CONSTANTS] -----------------------------------------------------------------------

const FILES = '**/{*.xcodeproj/project.xcproj,*.xcodeproj/project.pbxproj,*.xcworkspace/contents.xcworkspacedata}';
const SANITIZERS = { asan: ['-enableAddressSanitizer', 'YES', '-enableUndefinedBehaviorSanitizer', 'YES'], tsan: ['-enableThreadSanitizer', 'YES'] } as const;
const CORE = `${plugin.name}-${platform}-${arch}`;
const BUILDER = 'mise deps install nx-apple';

// --- [MODELS] --------------------------------------------------------------------------

const Stamp = Schema.fromJsonString(Schema.Struct({ sources: Schema.Array(Schema.String), files: Schema.Record(Schema.String, Schema.String) }));
class Report extends Schema.Struct({
    containers: Schema.Array(
        Schema.Struct({
            path: Schema.String,
            schemes: Schema.Array(
                Schema.Struct({
                    name: Schema.String,
                    containers: Schema.Array(Schema.String),
                    plans: Schema.Array(Schema.Struct({ name: Schema.String, default: Schema.Boolean })),
                    tests: Schema.Boolean,
                    launch: Schema.optionalKey(Schema.String),
                    archive: Schema.optionalKey(Schema.Struct({ configuration: Schema.String, feed: Schema.Boolean })),
                }),
            ),
            configurations: Schema.Array(Schema.String),
            inputs: Schema.Array(Schema.String),
            projects: Schema.Array(Schema.String),
            products: Schema.Record(Schema.String, Schema.Array(Schema.String)),
            buildFiles: Schema.Array(Schema.String),
        }),
    ),
    failures: Schema.Record(Schema.String, Schema.String),
}).pipe(Schema.fromJsonString, Schema.Opaque<Report>()) {}

// --- [OPERATIONS] ----------------------------------------------------------------------

const analyzer = Effect.try({ try: () => fileURLToPath(import.meta.resolve(`${CORE}/nx-apple-analyzer`)), catch: () => new Cause.NoSuchElementError(`${plugin.name} resolves no ${CORE} core on this host`) }).pipe(
    Effect.tap((binary) => FileSystem.FileSystem.use((fs) => fs.access(binary))),
    Effect.catchReason('PlatformError', 'NotFound', () => new Cause.NoSuchElementError(`the ${CORE} core is absent, ${BUILDER} builds it`)),
);

const isPackage = (at: string) => extname(at) !== '.xcodeproj';

const xcodeContainers = Effect.fnUntraced(function* ({ workspaceRoot, failures, forEach, caching }: Workspace, files: readonly string[], manifests: readonly string[], developer: Option.Option<string>) {
    const [fs, xcconfig] = yield* Effect.all([FileSystem.FileSystem, Config.option(Config.String('XCODE_XCCONFIG_FILE'))]);
    const legacy = files.filter((file) => basename(file) === 'project.pbxproj' && !files.includes(join(dirname(file), 'project.xcproj')));
    const containers = files.filter((file) => basename(file) === 'project.xcproj' || (basename(file) !== 'project.pbxproj' && isPackage(dirname(dirname(file))))).toSorted();
    const { recall } = yield* caching<{ readonly sources: readonly string[]; readonly installed: readonly string[]; readonly report: Report }>({ name: 'containers', modules: ['#/xcode-project'], extra: () => Effect.succeed(manifests), keep: ({ report }) => Record.isEmptyRecord(report.failures) });
    const analyze = Effect.gen(function* () {
        const xcodebuild = Effect.flatMap(Effect.fromOption(developer), (path) => fs.access(join(path, 'usr', 'bin', 'xcodebuild')));
        yield* Effect.mapError(xcodebuild, () => new Cause.NoSuchElementError('xcodebuild is absent on this host'));
        const binary = yield* analyzer;
        const stamp = relative(workspaceRoot, `${binary}.hash`);
        const readStamp = fs.readFileString(`${binary}.hash`).pipe(
            Effect.flatMap(Schema.decodeEffect(Stamp)),
            Effect.orElseSucceed(() => ({ sources: [], files: { [stamp]: '' } })),
        );
        const { sources, files: hashes } = isWorkspacePath(stamp) ? yield* readStamp : { sources: [], files: {} };
        const changed = Array.union(yield* globFiles(workspaceRoot, sources), Record.keys(hashes)).filter((file) => hashes[file] !== hashFile(join(workspaceRoot, file)));
        yield* Effect.when(new Cause.UnknownError(changed, `the ${CORE} core predates ${changed.join(', ')}, ${BUILDER} rebuilds it`), Effect.succeed(changed.length > 0));
        const analysis = spawn([binary, 'analyze', ...containers], { cwd: workspaceRoot }).pipe(
            Effect.flatMap(Schema.decodeEffect(Report)),
            Effect.catchTag('SchemaError', ({ message }) => new Cause.NoSuchElementError(`the ${CORE} core reports in a form this plugin does not read, ${BUILDER} rebuilds it: ${message}`)),
            Effect.map((report) => ({ report, sources: [FILES, '**/*.{xcscheme,xcconfig,xctestplan,entitlements,plist}'], installed: [binary] })),
        );
        return (yield* recall(FILES, analysis)).report;
    });
    const report = Effect.catchIf(analyze, Cause.isNoSuchElementError, ({ message }) =>
        Effect.sync(() => {
            emitPluginWorkerLog('warn', `No Xcode target is inferred from ${containers.join(', ')}: ${message}`);
            return Report.make({ containers: [], failures: {} });
        }),
    );
    const reports = (yield* forEach(Array.take(containers, 1), () => report)).map(([, each]) => each);
    const marker = (path: string) => containers.find((file) => dirname(file) === path) ?? path;
    failures.push(...reports.flatMap((each) => Record.collect(each.failures, (path, reason): [string, Error] => [marker(path), new Cause.UnknownError(path, reason)])), ...legacy.map((file): [string, Error] => [file, new Cause.UnknownError(file, `${file} has no reader, and no project.xcproj sits beside it`)]));
    const found = reports.flatMap((each) => each.containers);
    const building = (path: string) => {
        const workspaces = found.filter((container) => extname(container.path) === '.xcworkspace' && container.projects.includes(path));
        return Predicate.isTupleOf(workspaces, 1) ? workspaces[0].path : path;
    };
    return found.map((container) => {
        const { path, schemes } = container;
        const listing = extname(path) === '.xcworkspace';
        const packaging = Array.dedupe(schemes.filter((scheme) => listing && scheme.containers.some(isPackage)).map(Struct.get('name')));
        const held = found.filter((other) => building(other.path) === path).flatMap(Struct.get('schemes'));
        return {
            ...container,
            inputs: [...container.inputs, ...Option.toArray(xcconfig).map((at) => relative(workspaceRoot, at))],
            schemes: schemes.filter((scheme) => scheme.containers.length > 0),
            packages: schemes
                .flatMap(Struct.get('containers'))
                .filter(isPackage)
                .map((at) => resolve(workspaceRoot, at)),
            file: marker(path),
            root: listing ? path : dirname(path),
            name: Predicate.isTupleOf(packaging, 1) ? packaging[0] : basename(path, extname(path)),
            built: building(path),
            located: held.find((scheme) => scheme.containers.some(Predicate.not(isPackage)))?.name,
        };
    });
});

const xcodePart = (workspaceRoot: string, container: Container, { packageAt, inputs }: Effect.Success<ReturnType<typeof swiftPackages>>, outputPath: string | undefined) => {
    const { path, schemes, projects, products, file, root, name, built, located } = container;
    const workspace = extname(built) === '.xcworkspace';
    const released = extname(path) === '.xcodeproj';
    const lock = join(built, workspace ? '' : 'project.xcworkspace', 'xcshareddata', 'swiftpm', 'Package.resolved');
    const flags = [workspace ? '-workspace' : '-project', built, '-skipMacroValidation', '-skipPackagePluginValidation'];
    const cloned = join(relative(workspaceRoot, workspaceDataDirectoryForWorkspace(workspaceRoot)), 'xcode-packages', path);
    const destination = ['-destination', `platform=macOS,arch=${machine()},variant=macos`];
    const generic = ['-destination', 'generic/platform=macOS'];
    const invoke = (action: string, scheme: string, ...extra: readonly string[]) => ['xcodebuild', action, ...flags, '-onlyUsePackageVersionsFromResolvedFile', '-scheme', scheme, ...extra];
    const packages = projects.flatMap((at) => packageAt(at).map((local) => ({ ...local, at, read: inputs(local, products[at]) })));
    const seed = packages.map(({ folder }) => join(folder, 'Package.resolved')).at(0);
    const configured = Record.fromIterableWith(container.configurations, (configuration) => [configuration, ['-configuration', configuration]] as const);
    const launches = Array.dedupe(schemes.flatMap(({ launch }) => Array.fromNullishOr(launch)));
    const launched = Predicate.isTupleOf(launches, 1) ? { defaultConfiguration: launches[0].toLowerCase() } : {};
    const builds = schemes.map((scheme) => invoke('build', scheme.name, ...destination));
    const archives = schemes.flatMap(({ name: scheme, archive, launch }) => Array.fromNullishOr(archive).map((held) => ({ scheme, launch, ...held })));
    const archived = Array.cartesianWith(Array.fromNullishOr(outputPath), archives, (at, { scheme, configuration, feed }) => {
        const archive = join(at, scheme, `${scheme}.xcarchive`);
        const outputs = ['*.dmg', '*.zip', `${escapeGlob(scheme)}.xcarchive`].map((entry) => join('{workspaceRoot}', at, escapeGlob(scheme), entry));
        return { feed, archive, outputs, run: invoke('archive', scheme, ...generic, '-archivePath', archive, '-configuration', configuration) };
    });
    const debugged = Array.groupBy(
        archives.flatMap(({ scheme, launch }) => Array.fromNullishOr(launch).map((configuration) => ({ configuration, run: invoke('build', scheme, ...destination, '-configuration', configuration) }))),
        ({ configuration }) => configuration.toLowerCase(),
    );
    const tests = schemes
        .filter(Struct.get('tests'))
        .flatMap(({ name: scheme, plans }) => Array.match(plans, { onEmpty: () => [{ default: true, scheme, plan: Array.empty<string>() }], onNonEmpty: Array.map((plan) => ({ default: plan.default, scheme, plan: [plan.name] })) }))
        .map((row) => ({ ...row, bundle: [row.scheme, ...row.plan], run: invoke('test', row.scheme, ...destination, ...row.plan.flatMap((plan) => ['-testPlan', plan])) }));
    const [defaults, others] = Array.partition(tests, (row) => (row.default ? Result.succeed(row) : Result.fail(row)));
    const plans = Array.groupBy(others, ({ plan }) => plan.join('').toLowerCase());
    const configureTests = (rows: typeof tests, added: readonly string[] = [], ...variant: readonly string[]) => ({
        runs: rows.map(({ run }) => [...run, ...added]),
        ...(outputPath !== undefined && { results: rows.map(({ bundle }) => join(outputPath, `${[...bundle, ...variant].join('-')}.xcresult`)) }),
    });
    const results = (count: number) => (outputPath === undefined ? {} : { outputs: Array.makeBy(count, (index) => `{options.results.${index}}`) });
    const paths = [...container.inputs, lock, ...Array.fromNullishOr(seed), ...(workspace ? [join(built, 'contents.xcworkspacedata')] : [])];
    const buildFiles = container.buildFiles.filter(isWorkspacePath).flatMap((at) => [escapeGlob(at), join(escapeGlob(at), '**/*')]);
    const read = ['{projectRoot}/**/*', ...paths.filter(isWorkspacePath).map(workspacePath), ...packages.flatMap(Struct.get('read')), ...buildFiles.flatMap((output) => [join('{workspaceRoot}', output), { dependentTasksOutputFiles: output }]), { runtime: 'xcodebuild -version' }, ...INPUTS];
    const ran = { executor: 'run', cache: true, parallelism: false, inputs: read, ...(schemes.some((scheme) => scheme.containers.every(isPackage)) && { syncGenerators: Struct.keys(generated.generators).map((generator) => `${plugin.name}:${generator}`) }) };
    const targets: Record<string, TargetConfiguration> = {
        ...(schemes.length > 0 && {
            'build--xcodebuild': {
                ...ran,
                ...(released && { dependsOn: ['^build--*'] }),
                options: { runs: builds },
                configurations: Record.mapEntries(configured, (added, variant) => [variant.toLowerCase(), { runs: builds.map((run) => [...run, ...added]) }]),
                ...launched,
                metadata: {
                    description: 'Builds each shared scheme with xcodebuild build for the architecture of this Mac, as app builds do, so a package scheme reuses the modules app builds compiled, pack--ditto archiving the schemes with installed products',
                    help: { command: 'xcodebuild build -help', example: { args: ['-quiet'] } },
                },
            },
            'check--xcodebuild': { dependsOn: ['build--xcodebuild'], inputs: read, metadata: { description: 'Type-checks each shared scheme with xcodebuild build', help: { command: 'xcodebuild build -help', example: { args: ['-quiet'] } } } },
            'upgrade--xcodebuild': {
                executor: `${nx.name}:upgrade`,
                inputs: read,
                ...(packages.length > 0 && { dependsOn: [{ projects: Array.dedupe(packages.map((local) => local.name)), target: 'upgrade--swift-package', params: 'forward' as const }] }),
                options: {
                    commands: [
                        ['rm', '-rf', join(cloned, 'workspace-state.json'), join(cloned, 'checkouts'), ...(seed === undefined ? [lock] : [])],
                        ...Array.fromNullishOr(seed).map((from) => ['ln', '-sf', relative(dirname(lock), from), lock]),
                        ...schemes.slice(0, 1).map(({ name: scheme }) => ['xcodebuild', '-resolvePackageDependencies', ...flags, '-clonedSourcePackagesDirPath', cloned, '-scheme', scheme]),
                    ].map((apply) => ({ apply })),
                },
                metadata: {
                    description: `Removes the checkouts and state of ${name}'s upgrade package folder, keeping its git mirrors, links ${name}'s Package.resolved to the one of the local package it names, which upgrade--swift-package of that package moves, or removes it where ${name} names none, then resolves its package references with xcodebuild -resolvePackageDependencies, which keeps each pin their requirements allow and so resolves the versions the local package resolved, else the newest releases their requirements allow`,
                    help: { command: 'xcodebuild -resolvePackageDependencies -help', example: { options: { dryRun: true } } },
                },
            },
            'clean--xcodebuild': {
                parallelism: false,
                options: { commands: schemes.map(({ name: scheme }) => invoke('clean', scheme)), cwd: '.' },
                configurations: {
                    cache: {
                        commands: Array.fromNullishOr(located).map((scheme) => ['sh', '-c', 'set -eo pipefail; root=$("$@" | jq -er ".[0].buildSettings.BUILD_ROOT"); rm -rf "$(dirname "$(dirname "$root")")"', 'sh', ...invoke('-showBuildSettings', scheme, ...generic, '-json')]),
                        patterns: [Glob.escape(cloned)],
                    },
                },
                metadata: {
                    description: `Removes the build products of each shared scheme with xcodebuild clean, and under configuration cache removes the per-user DerivedData folder of ${name}, which the projects of a workspace build into and its workspace project alone removes, two folders above the BUILD_ROOT xcodebuild -showBuildSettings -json prints for the first scheme building an Xcode project through the workspace, as it prints no settings for a scheme building Swift packages alone, and the package folder upgrade--xcodebuild resolves into, its git mirrors included`,
                    help: { command: 'xcodebuild clean -help', example: { args: ['-quiet'] } },
                },
            },
        }),
        ...(defaults.length > 0 && {
            'test--xcodebuild': {
                ...ran,
                dependsOn: ['build--xcodebuild'],
                options: configureTests(defaults),
                ...results(defaults.length),
                configurations: { ...Record.mapEntries({ ...configured, ...SANITIZERS }, (added, variant) => [variant.toLowerCase(), configureTests(defaults, added, variant)]), ...Record.map(plans, () => ({ runs: [], results: [] })) },
                ...launched,
                metadata: {
                    description: `Tests the default test plan of each shared scheme with xcodebuild, or the scheme's own testables where it references no plan, each run first removing the result bundle an earlier run or cache restore left at <outputPath>/<scheme>[-<plan>][-<configuration>].xcresult, then writing its own there, ${Record.collect(SANITIZERS, (variant, added) => `under configuration ${variant} adding ${added.join(' ')}`).join(', ')}, and runs nothing under the configuration of another plan's name, which test--xcodebuild-plans runs`,
                    help: { command: 'xcodebuild test -help', example: { args: ['-parallel-testing-enabled', 'YES'] } },
                },
            },
            ...(others.length > 0 && {
                'test--xcodebuild-plans': {
                    executor: 'run',
                    parallelism: false,
                    dependsOn: ['build--xcodebuild'],
                    inputs: read,
                    options: { runs: [] },
                    ...results(Math.max(...Record.values(plans).map((rows) => rows.length))),
                    configurations: Record.map(plans, (rows) => configureTests(rows)),
                    metadata: {
                        description:
                            "Tests each test plan a shared scheme references beside its default one with xcodebuild -testPlan, under the configuration of the plan's name in lowercase and never cached, as performance plans measure this Mac alone, writing <outputPath>/<scheme>-<plan>.xcresult, and runs nothing with no configuration",
                        help: { command: 'xcodebuild test -help', example: { args: ['-test-iterations', '3'] } },
                    },
                },
            }),
        }),
        ...(archives.length > 0 && {
            'install--xcodebuild': {
                executor: 'install-application',
                parallelism: false,
                dependsOn: ['^build--*'],
                inputs: read,
                options: { runs: archives.map(({ scheme, configuration }) => invoke('archive', scheme, ...generic, '-configuration', configuration)), ...(outputPath !== undefined && { symbols: join(outputPath, 'dSYMs') }) },
                configurations: Record.map(debugged, (rows) => ({ runs: rows.map(Struct.get('run')) })),
                metadata: {
                    description:
                        "Builds each shared scheme archiving an application that installs, under -configuration set to the scheme's archive configuration, with xcodebuild archive into a temporary archive, then, only once every scheme built, signed, and archived, writes every installed application's PRODUCT_BUNDLE_IDENTIFIER row into replayd's ScreenCaptureApprovals.plist under the HOME xcodebuild -showBuildSettings states, both alert dates at 4000-01-01, signaling a running replayd to read it where that HOME is the HOME of the install, so the application's first screen capture raises no alert, swaps each application of the archive's Products over the one at its INSTALL_PATH, the LOCAL_APPS_DIR xcodebuild evaluates on this Mac, and launches each one declaring launch agents in a new instance behind the user's windows so its SMAppService registration replaces the agents running the swapped-out build, keeping each swapped application's dSYM from its archive in <outputPath>/dSYMs, and under the configuration named for a scheme's launch configuration builds that configuration with xcodebuild build and swaps the bundle at its TARGET_BUILD_DIR in place of an archive's, as an archive strips its products and leaves out the object files a Debug binary's debug map names",
                    help: { command: 'xcodebuild archive -help', example: { args: ['-jobs', '4'] } },
                },
            },
        }),
        ...(archived.length > 0 && {
            'pack--ditto': {
                executor: 'package',
                cache: true,
                parallelism: false,
                dependsOn: ['...', '^build--*'],
                inputs: ['...', ...read, { env: 'ASC_API_KEY_ID' }],
                options: { exports: archived.map(Struct.pick(['archive', 'run'])) },
                outputs: ['...', ...archived.flatMap(Struct.get('outputs'))],
                metadata: {
                    description: 'Archives each app with installed products with xcodebuild archive, then zips it with ditto, or where ASC_API_KEY_P8, ASC_API_KEY_ID, and ASC_API_ISSUER_ID are set exports it under the Developer ID Application identity into a disk image that is signed, notarized, and stapled',
                    help: { command: 'man ditto', example: { args: ['--norsrc'] } },
                },
            },
        }),
        ...(released &&
            archived.some(Struct.get('feed')) && {
                'nx-release-publish': {
                    dependsOn: ['pack--ditto', '^nx-release-publish'],
                    options: { exports: archived.filter(Struct.get('feed')).map(Struct.pick(['archive'])) },
                    metadata: {
                        description:
                            'Signs the Sparkle feed of each disk image pack--ditto wrote for an application stating SUFeedURL with generate_appcast under SPARKLE_ED_PRIVATE_KEY and uploads it to the R2 bucket SPARKLE_FEED_BUCKET names with cf r2 objects put, skipping where either is unset or no disk image exists',
                        help: { command: 'generate_appcast --help', example: { options: { dryRun: true } } },
                    },
                },
            }),
    };
    return { root, name, file, technology: 'xcode', manifest: released && archived.length > 0 ? relative(root, file) : undefined, targets };
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { analyzer, type Container, FILES, xcodeContainers, xcodePart };
