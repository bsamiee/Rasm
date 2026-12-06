import { existsSync } from 'node:fs';
import { findPackageJSON } from 'node:module';
import { machine } from 'node:os';
import { basename, dirname, extname, join, relative, resolve } from 'node:path';
import { arch, platform } from 'node:process';
import { fileURLToPath, pathToFileURL } from 'node:url';
import { escapeGlob, type TargetConfiguration } from '@nx/devkit';
import { hashFile } from '@nx/devkit/internal';
import type { Workspace } from '@rasm/nx/inference';
import nx from '@rasm/nx/package.json' with { type: 'json' };
import { spawn } from '@rasm/nx/runtime';
import { Array, Cause, Config, Effect, FileSystem, Glob, Option, Predicate, Record, Result, Schema, Struct } from 'effect';
import { workspaceDataDirectoryForWorkspace } from 'nx/src/utils/cache-directory';
import { isContainedRelativePath } from 'nx/src/utils/path';
import { multiGlobWithWorkspaceContext } from 'nx/src/utils/workspace-context';
import generated from '#/generators.json' with { type: 'json' };
import plugin from '#/package.json' with { type: 'json' };
import type { swiftPackages } from '#/swift-package';

// --- [TYPES] ---------------------------------------------------------------------------

type Container = Effect.Success<ReturnType<typeof xcodeContainers>>[number];

// --- [CONSTANTS] -----------------------------------------------------------------------

const FILES = '**/{*.xcodeproj/project.xcproj,*.xcodeproj/project.pbxproj,*.xcworkspace/contents.xcworkspacedata}';
const SANITIZERS = { asan: ['-enableAddressSanitizer', 'YES', '-enableUndefinedBehaviorSanitizer', 'YES'], tsan: ['-enableThreadSanitizer', 'YES'] } as const;
const CORE = `${plugin.name}-${platform}-${arch}`;
const BUILDER = 'mise deps install nx-apple';

// --- [MODELS] --------------------------------------------------------------------------

const Stamp = Schema.fromJsonString(Schema.Struct({ sources: Schema.Array(Schema.String), files: Schema.Record(Schema.String, Schema.String) }));
const Report = Schema.Struct({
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
}).pipe(Schema.fromJsonString);

// --- [OPERATIONS] ----------------------------------------------------------------------

const analyzer = Effect.try({ try: () => fileURLToPath(import.meta.resolve(`${CORE}/nx-apple-analyzer`)), catch: () => new Cause.NoSuchElementError(`no package ${CORE}`) }).pipe(
    Effect.tap((binary) => FileSystem.FileSystem.use((fs) => fs.access(binary))),
    Effect.catchReason('PlatformError', 'NotFound', () => new Cause.NoSuchElementError(`${CORE} absent, ${BUILDER} builds it`)),
);

const isPackage = (at: string) => extname(at) !== '.xcodeproj';

const xcodeContainers = Effect.fnUntraced(function* ({ workspaceRoot, forEach, memoize, isProject, relativize }: Workspace, files: readonly string[], manifests: readonly string[], developer: Option.Option<string>) {
    const [fs, xcconfig] = yield* Effect.all([FileSystem.FileSystem, Config.option(Config.String('XCODE_XCCONFIG_FILE'))]);
    const legacy = files.filter((file) => basename(file) === 'project.pbxproj' && !files.includes(join(dirname(file), 'project.xcproj')));
    const containers = files.filter((file) => basename(file) === 'project.xcproj' || (basename(file) !== 'project.pbxproj' && isPackage(dirname(dirname(file))))).toSorted();
    const marker = (path: string) => containers.find((file) => dirname(file) === path) ?? path;
    const analysis = (binary: string) =>
        spawn([binary, 'analyze', ...containers], { cwd: workspaceRoot }).pipe(
            Effect.flatMap(Schema.decodeEffect(Report)),
            Effect.catchTag('SchemaError', ({ message }) => new Cause.NoSuchElementError(`${CORE} report unreadable, ${BUILDER} rebuilds it: ${message}`)),
            Effect.map((report) => ({ found: report.containers, sources: [FILES, '**/*.{xcscheme,xcconfig,xctestplan,entitlements,plist}'], installed: [binary], failures: Record.collect(report.failures, (path, reason): [string, Error] => [marker(path), new Cause.UnknownError(path, reason)]) })),
        );
    const analyze = Effect.gen(function* () {
        const xcodebuild = Effect.fromOption(developer).pipe(Effect.flatMap((path) => fs.access(join(path, 'usr', 'bin', 'xcodebuild'))));
        yield* Effect.mapError(xcodebuild, () => new Cause.NoSuchElementError('xcodebuild absent'));
        const binary = yield* analyzer;
        const manifest = yield* Effect.fromNullishOr(findPackageJSON(pathToFileURL(binary)));
        const readStamp = fs.readFileString(`${binary}.hash`).pipe(
            Effect.flatMap(Schema.decodeEffect(Stamp)),
            Effect.orElseSucceed(() => ({ sources: [], files: { [relativize(`${binary}.hash`)]: '' } })),
        );
        const { sources, files: hashes } = isProject(relativize(dirname(manifest))) ? yield* readStamp : { sources: [], files: {} };
        const found = yield* Effect.promise(() => multiGlobWithWorkspaceContext(workspaceRoot, [...sources]));
        const changed = Array.union(found.flat(), Record.keys(hashes)).filter((file) => hashes[file] !== hashFile(join(workspaceRoot, file)));
        yield* Effect.when(new Cause.UnknownError(changed, `${CORE} predates ${changed.join(', ')}, ${BUILDER} rebuilds it`), Effect.succeed(changed.length > 0));
        return (yield* memoize(FILES, analysis(binary), () => Effect.succeed(manifests))).found;
    });
    const analyzed = Effect.catchIf(analyze, Cause.isNoSuchElementError, ({ message }) => Effect.as(Effect.logWarning(`no Xcode target from ${containers.join(', ')}: ${message}`), []));
    yield* forEach(legacy, (file) => Effect.fail(new Cause.UnknownError(file, `${file}: no project.xcproj beside it`)));
    const found = (yield* forEach(Array.take(containers, 1), () => analyzed)).flatMap(([, each]) => each);
    const building = (path: string) => {
        const workspaces = found.filter((container) => extname(container.path) === '.xcworkspace' && container.projects.includes(path));
        return Predicate.isTupleOf(workspaces, 1) ? workspaces[0].path : path;
    };
    return found.map((container) => {
        const { path, schemes } = container;
        const listing = extname(path) === '.xcworkspace';
        const included = listing ? found.filter((other) => container.projects.includes(other.path)) : [];
        const packaging = Array.dedupe(schemes.filter((scheme) => listing && scheme.containers.some(isPackage)).map(Struct.get('name')));
        const held = found.filter((other) => building(other.path) === path).flatMap(Struct.get('schemes'));
        return {
            ...container,
            inputs: [...container.inputs, ...Option.toArray(xcconfig).map((at) => relative(workspaceRoot, at))],
            projects: Array.union(container.projects, included.flatMap(Struct.get('projects'))),
            buildFiles: Array.union(container.buildFiles, included.flatMap(Struct.get('buildFiles'))),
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

const xcodePart = ({ workspaceRoot, options: { outputPath } }: Workspace, container: Container, { packageAt, members }: Effect.Success<ReturnType<typeof swiftPackages>>) => {
    const { path, schemes, projects, products, file, root, name, built, located } = container;
    const workspace = extname(built) === '.xcworkspace';
    const released = extname(path) === '.xcodeproj';
    const lock = join(built, workspace ? '' : 'project.xcworkspace', 'xcshareddata', 'swiftpm', 'Package.resolved');
    const flags = [workspace ? '-workspace' : '-project', built, '-skipMacroValidation', '-skipPackagePluginValidation'];
    const cloned = join(relative(workspaceRoot, workspaceDataDirectoryForWorkspace(workspaceRoot)), 'xcode-packages', path);
    const destination = ['-destination', `platform=macOS,arch=${machine()},variant=macos`];
    const generic = ['-destination', 'generic/platform=macOS'];
    const invoke = (action: string, scheme: string, ...extra: readonly string[]) => ['xcodebuild', action, ...flags, '-onlyUsePackageVersionsFromResolvedFile', '-scheme', scheme, ...extra];
    const packages = projects.flatMap((at) => packageAt(at).map((local) => ({ ...Struct.pick(local, ['folder', 'name']), members: members(local, products[at]) })));
    const packageMembers = packages.flatMap(Struct.get('members'));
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
    const buildFiles = container.buildFiles.filter(isContainedRelativePath);
    const read = [
        '{projectRoot}/**/*',
        ...paths.filter(isContainedRelativePath).map((at) => join('{workspaceRoot}', escapeGlob(at))),
        ...packageMembers.flatMap(Struct.get('inputs')),
        ...buildFiles.flatMap((at) => [escapeGlob(at), join(escapeGlob(at), '**/*')]).flatMap((output) => [join('{workspaceRoot}', output), { dependentTasksOutputFiles: output }]),
        { runtime: 'xcodebuild -version' },
    ];
    const swiftSources = Array.dedupe([root, ...buildFiles, ...packageMembers.map((member) => ('at' in member ? member.at : member.file))]);
    const hk = '.config/hk.pkl';
    const ran = { executor: 'run', cache: true, parallelism: false, inputs: read, ...(schemes.some((scheme) => scheme.containers.every(isPackage)) && { syncGenerators: Struct.keys(generated.generators).map((generator) => `${plugin.name}:${generator}`) }) };
    const targets: Record<string, TargetConfiguration> = {
        ...(schemes.length > 0 && {
            'build--xcodebuild': {
                ...ran,
                ...(released && { dependsOn: ['^build--*'] }),
                options: { runs: builds },
                configurations: Record.mapEntries(configured, (added, variant) => [variant.toLowerCase(), { runs: builds.map((run) => [...run, ...added]) }]),
                ...launched,
                metadata: { description: 'Builds each shared scheme for the architecture of this Mac alone', help: { command: 'xcodebuild build -help', example: { args: ['-quiet'] } } },
            },
            'check--xcodebuild': {
                dependsOn: ['build--xcodebuild'],
                ...(existsSync(join(workspaceRoot, hk))
                    ? {
                          executor: 'run',
                          inputs: [...read, ...[hk, '.config/swiftlint.yml', '.config/swift-format.json'].map((at) => join('{workspaceRoot}', at))],
                          options: { runs: [['hk', 'check', '--no-stage', '--step', 'swiftlint', '--step', 'swift-format', '--', ...swiftSources]] },
                          metadata: { description: 'Builds each shared scheme and checks its Swift sources', help: { command: 'hk check --help', example: {} } },
                      }
                    : { executor: 'nx:noop', inputs: read, metadata: { help: { command: 'xcodebuild build -help', example: { args: ['-quiet'] } } } }),
            },
            'upgrade--xcodebuild': {
                executor: `${nx.name}:upgrade`,
                parallelism: false,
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
                    description: seed === undefined ? `Moves Package.resolved of ${name} to the newest releases its requirements allow` : `Links Package.resolved of ${name} to ${seed}, then resolves its packages`,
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
                    description: `Removes the build products of each shared scheme, and under configuration cache ${located === undefined ? '' : `the DerivedData folder of ${name} and `}the package folder upgrade--xcodebuild resolves into`,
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
                metadata: { description: 'Tests the default test plan of each shared scheme, or its testables where it references no plan', help: { command: 'xcodebuild test -help', example: { args: ['-parallel-testing-enabled', 'YES'] } } },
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
                    metadata: { description: 'Tests each other test plan under the configuration of its lowercase name, and nothing with no configuration', help: { command: 'xcodebuild test -help', example: { args: ['-test-iterations', '3'] } } },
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
                metadata: { help: { command: 'xcodebuild archive -help', example: { args: ['-jobs', '4'] } } },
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
                metadata: { help: { command: 'man ditto', example: { args: ['--norsrc'] } } },
            },
        }),
        ...(released &&
            archived.some(Struct.get('feed')) && {
                'nx-release-publish': {
                    dependsOn: ['pack--ditto'],
                    options: { exports: archived.filter(Struct.get('feed')).map(Struct.pick(['archive'])) },
                    metadata: { help: { command: 'generate_appcast --help', example: { options: { dryRun: true } } } },
                },
            }),
    };
    return { root, name, file, technology: 'xcode', manifest: released && archived.length > 0 ? relative(root, file) : undefined, targets };
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { analyzer, type Container, FILES, xcodeContainers, xcodePart };
