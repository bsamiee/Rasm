import { machine } from 'node:os';
import { basename, dirname, extname, join, relative } from 'node:path';
import type { TargetConfiguration } from '@nx/devkit';
import { inside } from '@rasm/nx/files';
import { EXECUTORS as SHARED, type Verbs } from '@rasm/nx/inference';
import { Array, Glob, Option, Predicate, Record, Schema, Struct } from 'effect';
import { pruneExclusions, RESOLVED } from '#/swift-package';
import { ATTACH, EXECUTORS, GENERATORS, INPUTS, type Options, type Part, PLUGIN, templated } from '#/targets';

// --- [CONSTANTS] -----------------------------------------------------------------------

const SANITIZERS = { asan: ['-enableAddressSanitizer', 'YES', '-enableUndefinedBehaviorSanitizer', 'YES'], tsan: ['-enableThreadSanitizer', 'YES'] } as const;

// --- [MODELS] --------------------------------------------------------------------------

const Container = Schema.Struct({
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
});
class Analyzed extends Schema.Struct({ containers: Schema.Array(Container), failures: Schema.Record(Schema.String, Schema.String) }).pipe(Schema.fromJsonString, Schema.Opaque<Analyzed>()) {}

// --- [OPERATIONS] ----------------------------------------------------------------------

const xcodeParts = (options: Options, file: string, container: Analyzed['containers'][number], name: string, inputs: readonly string[], built: string, located: Option.Option<string>, packaged: (at: string) => Option.Option<string>, data: string): Part => {
    const workspace = extname(built) === '.xcworkspace';
    const lock = join(built, workspace ? 'xcshareddata/swiftpm/Package.resolved' : 'project.xcworkspace/xcshareddata/swiftpm/Package.resolved');
    const flags = [workspace ? '-workspace' : '-project', built, '-skipMacroValidation', '-skipPackagePluginValidation'];
    const cloned = join(data, 'xcode-packages', container.path);
    const destination = ['-destination', `platform=macOS,arch=${machine()},variant=macos`];
    const generic = ['-destination', 'generic/platform=macOS'];
    const invoke = (action: string, scheme: string, extra: readonly string[]) => ['xcodebuild', action, ...flags, '-onlyUsePackageVersionsFromResolvedFile', '-scheme', scheme, ...extra] as const;
    const schemes = container.schemes.filter(({ containers }) => containers.length > 0);
    const listing = extname(container.path) === '.xcworkspace';
    const root = listing ? container.path : dirname(container.path);
    const locals = Array.dedupe(Array.getSomes(container.projects.map(packaged)));
    const seed = Array.findFirst(container.projects, (at) => Option.as(packaged(at), join(at, RESOLVED)));
    const archives = schemes.flatMap(({ name: scheme, archive, launch }) => Array.fromNullishOr(archive).map((held) => ({ scheme, launch, ...held })));
    const archived = Array.cartesianWith(Array.fromNullishOr(options.outputPath), archives, (at, { scheme, configuration, feed }) => {
        const folder = join(at, scheme);
        const archive = join(folder, `${scheme}.xcarchive`);
        return { feed, archive, base: inside(root)(folder) ? join('{projectRoot}', relative(root, folder)) : join('{workspaceRoot}', folder), run: invoke('archive', scheme, [...generic, '-archivePath', archive, '-configuration', configuration]) };
    });
    const referenced = container.buildFiles.flatMap((at) => templated(at).flatMap((input) => [input, join(input, '**/*'), ...[at, join(at, '**/*')].map((output) => ({ dependentTasksOutputFiles: output }))]));
    const read = pruneExclusions(Array.dedupe(['{projectRoot}/**/*', ...inputs, ...referenced, ...[lock, ...Option.toArray(seed)].flatMap(templated), ...(workspace ? templated(join(built, 'contents.xcworkspacedata')) : []), { runtime: 'xcodebuild -version' }, ...INPUTS]));
    const released = extname(dirname(file)) === '.xcodeproj' && Array.isReadonlyArrayNonEmpty(archived);
    const fed = released ? archived.filter(Struct.get('feed')) : [];
    const testing = schemes.filter(({ tests }) => tests);
    const primary = testing.flatMap(({ name: scheme, plans }) => (plans.length === 0 ? [{ scheme, plan: Array.empty<string>() }] : plans.filter(Struct.get('default')).map(({ name: plan }) => ({ scheme, plan: [plan] }))));
    const planned = Array.groupBy(
        testing.flatMap(({ name: scheme, plans }) => plans.filter(Predicate.not(Struct.get('default'))).map(({ name: plan }) => ({ scheme, plan: [plan] }))),
        ({ plan }) => plan.join('').toLowerCase(),
    );
    const ran = (rows: typeof primary) => rows.map(({ scheme, plan }) => invoke('test', scheme, [...destination, ...plan.flatMap((named) => ['-testPlan', named])]));
    const bundled = (rows: typeof primary) => Option.map(Option.fromUndefinedOr(options.outputPath), (at) => (configuration: readonly string[]) => rows.map(({ scheme, plan }) => join(at, `${[scheme, ...plan, ...configuration].join('-')}.xcresult`)));
    const runs = ran(primary);
    const builds = schemes.map((scheme) => invoke('build', scheme.name, destination));
    const installs = archives.map(({ scheme, configuration }) => invoke('archive', scheme, [...generic, '-configuration', configuration]));
    const debugged = Array.groupBy(
        archives.flatMap(({ scheme, launch }) => Array.fromNullishOr(launch).map((configuration) => ({ configuration, run: invoke('build', scheme, [...destination, '-configuration', configuration]) }))),
        ({ configuration }) => configuration.toLowerCase(),
    );
    const launches = Array.dedupe(schemes.flatMap(({ launch }) => Array.fromNullishOr(launch)));
    const configured = container.configurations.map((configuration) => [configuration, ['-configuration', configuration]] as const);
    const modes = (performed: typeof builds, results: ReturnType<typeof bundled>, variants: readonly (readonly [string, readonly string[]])[], idle: readonly string[] = []): Partial<TargetConfiguration> => ({
        configurations: {
            ...Record.fromIterableWith(variants, ([variant, added]) => [variant.toLowerCase(), { runs: performed.map((run) => [...run, ...added]), ...Option.getOrUndefined(Option.map(results, (named) => ({ results: named([variant]) }))) }]),
            ...Record.fromIterableWith(idle, (configuration) => [configuration, { runs: [], results: [] }]),
        },
        ...(Predicate.isTupleOf(launches, 1) && { defaultConfiguration: launches[0].toLowerCase() }),
    });
    const purged = Option.filter(located, () => built === container.path);
    const synced = schemes.some(({ containers }) => containers.every((at) => Option.isSome(packaged(at)))) && { syncGenerators: [GENERATORS['package-schemes']] };
    const work: Verbs = {
        ...(schemes.length > 0 && {
            build: {
                xcodebuild: {
                    executor: EXECUTORS.run,
                    cache: true,
                    parallelism: false,
                    ...synced,
                    ...(!listing && { dependsOn: ['^build--*'] }),
                    inputs: read,
                    options: { runs: builds },
                    ...modes(builds, Option.none(), configured),
                    metadata: {
                        description: 'Builds each shared scheme with xcodebuild build for the architecture of this Mac, as app builds do, so a package scheme reuses the modules app builds compiled, pack--ditto archiving the schemes with installed products',
                        help: { command: 'xcodebuild build -help', example: { args: ['-quiet'] } },
                    },
                },
            },
            check: { xcodebuild: { dependsOn: ['build--xcodebuild'], inputs: read, metadata: { description: 'Type-checks each shared scheme with xcodebuild build', help: { command: 'xcodebuild build -help', example: { args: ['-quiet'] } } } } },
            upgrade: {
                xcodebuild: {
                    executor: SHARED.upgrade,
                    inputs: read,
                    ...(locals.length > 0 && { dependsOn: [{ projects: locals, target: 'upgrade--swift-package', params: 'forward' }] }),
                    options: {
                        commands: [
                            ['rm', '-rf', join(cloned, 'workspace-state.json'), join(cloned, 'checkouts'), ...(Option.isNone(seed) ? [lock] : [])],
                            ...Option.toArray(Option.map(seed, (from) => ['ln', '-sf', relative(dirname(lock), from), lock])),
                            ...schemes.slice(0, 1).map(({ name: scheme }) => ['xcodebuild', '-resolvePackageDependencies', ...flags, '-clonedSourcePackagesDirPath', cloned, '-scheme', scheme]),
                        ].map((apply) => ({ apply })),
                    },
                    metadata: {
                        description: `Removes the checkouts and state of ${name}'s upgrade package folder, keeping its git mirrors, links ${name}'s Package.resolved to the one of the local package it names, which upgrade--swift-package of that package moves, or removes it where ${name} names none, then resolves its package references with xcodebuild -resolvePackageDependencies, which keeps each pin their requirements allow and so resolves the versions the local package resolved, else the newest releases their requirements allow`,
                        help: { command: 'xcodebuild -resolvePackageDependencies -help', example: { options: { dryRun: true } } },
                    },
                },
            },
        }),
        ...(Array.isReadonlyArrayNonEmpty(archived) && {
            pack: {
                ditto: {
                    executor: EXECUTORS.package,
                    cache: true,
                    parallelism: false,
                    dependsOn: ['^build--*'],
                    inputs: [...read, { env: 'ASC_API_KEY_ID' }],
                    options: { exports: archived.map(Struct.pick(['archive', 'run'])) },
                    outputs: archived.flatMap(({ base, archive }) => ['*.dmg', '*.zip', basename(archive)].map((entry) => join(base, entry))),
                    metadata: {
                        description: 'Archives each app with installed products with xcodebuild archive, then zips it with ditto, or where ASC_API_KEY_P8, ASC_API_KEY_ID, and ASC_API_ISSUER_ID are set exports it under the Developer ID Application identity into a disk image that is signed, notarized, and stapled',
                        help: { command: 'man ditto', example: { args: ['--norsrc'] } },
                    },
                },
            },
        }),
        ...(runs.length > 0 && {
            test: {
                xcodebuild: {
                    executor: EXECUTORS.run,
                    cache: true,
                    parallelism: false,
                    ...synced,
                    dependsOn: ['build--xcodebuild'],
                    inputs: read,
                    options: { runs, ...Option.getOrUndefined(Option.map(bundled(primary), (named) => ({ results: named([]) }))) },
                    ...Option.getOrUndefined(Option.as(bundled(primary), { outputs: primary.map((_, index) => `{options.results.${index}}`) })),
                    ...modes(runs, bundled(primary), [...configured, ...Record.toEntries(SANITIZERS)], Record.keys(planned)),
                    metadata: {
                        description: `Tests the default test plan of each shared scheme with xcodebuild, or the scheme's own testables where it references no plan, each run first removing the result bundle an earlier run or cache restore left at <outputPath>/<scheme>[-<plan>][-<configuration>].xcresult, then writing its own there, ${Record.collect(SANITIZERS, (variant, added) => `under configuration ${variant} adding ${added.join(' ')}`).join(', ')}, and runs nothing under the configuration of another plan's name, which test--xcodebuild-plans runs`,
                        help: { command: 'xcodebuild test -help', example: { args: ['-parallel-testing-enabled', 'YES'] } },
                    },
                },
                ...(!Record.isEmptyRecord(planned) && {
                    'xcodebuild-plans': {
                        executor: EXECUTORS.run,
                        cache: false,
                        parallelism: false,
                        dependsOn: ['build--xcodebuild'],
                        inputs: read,
                        options: { runs: [] },
                        ...Option.getOrUndefined(Option.as(Option.fromUndefinedOr(options.outputPath), { outputs: Array.makeBy(Math.max(...Record.values(planned).map((rows) => rows.length)), (index) => `{options.results.${index}}`) })),
                        configurations: Record.map(planned, (rows) => ({ runs: ran(rows), ...Option.getOrUndefined(Option.map(bundled(rows), (named) => ({ results: named([]) }))) })),
                        metadata: {
                            description:
                                "Tests each test plan a shared scheme references beside its default one with xcodebuild -testPlan, under the configuration of the plan's name in lowercase and never cached, as performance plans measure this Mac alone, writing <outputPath>/<scheme>-<plan>.xcresult, and runs nothing with no configuration",
                            help: { command: 'xcodebuild test -help', example: { args: ['-test-iterations', '3'] } },
                        },
                    },
                }),
            },
        }),
        ...(installs.length > 0 && {
            install: {
                xcodebuild: {
                    executor: EXECUTORS['install-application'],
                    parallelism: false,
                    dependsOn: ['^build--*'],
                    inputs: read,
                    options: { runs: installs, ...(options.outputPath !== undefined && { symbols: join(options.outputPath, 'dSYMs') }) },
                    configurations: Record.map(debugged, (rows) => ({ runs: rows.map(Struct.get('run')) })),
                    metadata: {
                        description:
                            "Builds each shared scheme archiving an application that installs, under -configuration set to the scheme's archive configuration, with xcodebuild archive into a temporary archive, then, only once every scheme built, signed, and archived, writes every installed application's PRODUCT_BUNDLE_IDENTIFIER row into replayd's ScreenCaptureApprovals.plist under the HOME xcodebuild -showBuildSettings states, both alert dates at 4000-01-01, signaling a running replayd to read it where that HOME is the HOME of the install, so the application's first screen capture raises no alert, swaps each application of the archive's Products over the one at its INSTALL_PATH, the LOCAL_APPS_DIR xcodebuild evaluates on this Mac, and launches each one declaring launch agents in a new instance behind the user's windows so its SMAppService registration replaces the agents running the swapped-out build, keeping each swapped application's dSYM from its archive in <outputPath>/dSYMs, and under the configuration named for a scheme's launch configuration builds that configuration with xcodebuild build and swaps the bundle at its TARGET_BUILD_DIR in place of an archive's, as an archive strips its products and leaves out the object files a Debug binary's debug map names",
                        help: { command: 'xcodebuild archive -help', example: { args: ['-jobs', '4'] } },
                    },
                },
            },
        }),
        ...(released && { attach: { gh: ATTACH } }),
    };
    const tools: Verbs = {
        ...work,
        ...(schemes.length > 0 && {
            clean: {
                xcodebuild: {
                    parallelism: false,
                    options: { commands: schemes.map(({ name: scheme }) => invoke('clean', scheme, [])), cwd: '.' },
                    configurations: {
                        cache: {
                            commands: Option.toArray(Option.map(purged, (scheme) => ['sh', '-c', 'set -eo pipefail; root=$("$@" | jq -er ".[0].buildSettings.BUILD_ROOT"); rm -rf "$(dirname "$(dirname "$root")")"', 'sh', ...invoke('-showBuildSettings', scheme, [...generic, '-json'])])),
                            patterns: [Glob.escape(cloned)],
                        },
                    },
                    metadata: {
                        description: `Removes the build products of each shared scheme with xcodebuild clean, and under configuration cache removes the per-user DerivedData folder of ${name}, which the projects of a workspace build into and its workspace project alone removes, two folders above the BUILD_ROOT xcodebuild -showBuildSettings -json prints for the first scheme building an Xcode project through the workspace, as it prints no settings for a scheme building Swift packages alone, and the package folder upgrade--xcodebuild resolves into, its git mirrors included`,
                        help: { command: 'xcodebuild clean -help', example: { args: ['-quiet'] } },
                    },
                },
            },
        }),
    };
    return {
        root,
        name,
        file,
        technology: 'xcode',
        tools,
        ...(Array.isReadonlyArrayNonEmpty(fed) && {
            published: {
                executor: EXECUTORS['release-publish'],
                dependsOn: ['pack--ditto', '^nx-release-publish'],
                inputs: [{ dependentTasksOutputFiles: '**/*' }, { externalDependencies: [] }],
                options: { exports: fed.map(Struct.pick(['archive'])) },
                metadata: {
                    technologies: ['xcode'],
                    description: 'Signs the Sparkle feed of each disk image pack--ditto wrote for an application stating SUFeedURL with generate_appcast under SPARKLE_ED_PRIVATE_KEY and uploads it to the R2 bucket SPARKLE_FEED_BUCKET names with cf r2 objects put, skipping where either is unset or no disk image exists',
                    help: { command: 'generate_appcast --help', example: { options: { dryRun: true } } },
                },
            },
        }),
        ...(released && { release: { version: { versionActions: `${PLUGIN}/release/version-actions`, versionActionsOptions: { manifest: relative(root, file) } } } }),
    };
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Analyzed, xcodeParts };
