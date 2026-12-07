import { findPackageJSON } from 'node:module';
import { machine } from 'node:os';
import { basename, dirname, extname, isAbsolute, join, posix, relative, resolve } from 'node:path';
import { platform } from 'node:process';
import { pathToFileURL } from 'node:url';
import { DependencyType, escapeGlob, getOutputsForTargetAndConfiguration, normalizePath, type NxPlugin, type ProjectConfiguration, type RawProjectGraphDependency, type TargetConfiguration } from '@nx/devkit';
import { getDaemonClientEnvGeneration, hashFile, hashObject, mergeTargetConfigurations, PluginCache, quoteShellArg } from '@nx/devkit/internal';
import { paths } from '@rasm/nx/paths';
import { createPlugin } from '@rasm/nx/plugin';
import { Array, Cause, Config, Effect, Equal, FileSystem, Glob, Graph, Match, Option, Predicate, Record, Ref, Result, Schema, SemVer, Struct } from 'effect';
import type { ChildProcessSpawner } from 'effect/process';
import { workspaceDataDirectoryForWorkspace } from 'nx/src/utils/cache-directory';
import { hashMultiGlobWithWorkspaceContext } from 'nx/src/utils/workspace-context';
import { analyzer } from '#/analyzer';

// --- [TYPES] ---------------------------------------------------------------------------

type DescribedPackage = ReturnType<typeof describePackage>;
type RelatedPackages = ReturnType<typeof relatePackages>;
type AssembledProject = ReturnType<typeof assembleProject>['project'];
type PackageGraphNode = DescribedPackage | DescribedPackage['targets'][number];
type RunProcess = (argv: Array.NonEmptyReadonlyArray<string>, options?: { readonly cwd?: string }) => Effect.Effect<{ readonly stdout: string }, Error, ChildProcessSpawner.ChildProcessSpawner>;

interface RawSwiftPackage {
    readonly described: string;
    readonly dumped: string;
    readonly debug: string;
    readonly release: string;
}

interface CleanPart {
    readonly commands?: readonly Array.NonEmptyReadonlyArray<string>[];
    readonly cwd?: string;
    readonly cacheCommands?: readonly Array.NonEmptyReadonlyArray<string>[];
    readonly cachePatterns?: readonly string[];
    readonly parallelism?: boolean;
    readonly metadata?: TargetConfiguration['metadata'];
}

interface TargetPart {
    readonly verb: string;
    readonly target: TargetConfiguration;
    readonly release?: boolean;
    readonly technology: 'swift' | 'xcode';
}

interface ProjectPart {
    readonly file: string;
    readonly root: string;
    readonly name: string;
    readonly technology: 'swift' | 'xcode';
    readonly manifest: string | undefined;
    readonly feed: string | undefined;
    readonly buildFiles: readonly string[];
    readonly targets: readonly TargetPart[];
    readonly clean: CleanPart | undefined;
}

interface AnalyzedContainer {
    readonly path: string;
    readonly schemes: readonly AnalyzerScheme[];
    readonly configurations: readonly string[];
    readonly inputs: readonly string[];
    readonly projects: readonly string[];
    readonly products: Record.ReadonlyRecord<string, readonly string[]>;
    readonly buildFiles: readonly string[];
    readonly packages: readonly string[];
    readonly file: string;
    readonly root: string;
    readonly name: string;
    readonly built: string;
    readonly located: string | undefined;
}

type XcodeOutcome = { readonly _tag: 'Skipped' } | { readonly _tag: 'Missing'; readonly warning: string } | { readonly _tag: 'Analyzed'; readonly binary: string; readonly report: AnalyzerReport; readonly stampPatterns: readonly string[] };

// --- [CONSTANTS] -----------------------------------------------------------------------

const XCODE_GLOB = '**/{*.xcodeproj/project.xcproj,*.xcodeproj/project.pbxproj,*.xcworkspace/contents.xcworkspacedata}';
const GLOB = '**/{Package.swift,*.xcodeproj/project.xcproj,*.xcodeproj/project.pbxproj,*.xcworkspace/contents.xcworkspacedata}';
const XCODE_AUX_GLOB = '**/*.{xcscheme,xcconfig,xctestplan,entitlements,plist}';
const SWIFT_RUNTIME = { runtime: 'swift -print-target-info | plutil -extract compilerVersion raw - && xcrun --show-sdk-build-version && uname -sm' } as const;
const SANITIZERS = { asan: ['-enableAddressSanitizer', 'YES', '-enableUndefinedBehaviorSanitizer', 'YES'], tsan: ['-enableThreadSanitizer', 'YES'] } as const;
const SPARKLE_CREDENTIALS = ['SPARKLE_ED_PRIVATE_KEY', 'SPARKLE_FEED_BUCKET', 'RCLONE_S3_ENDPOINT', 'RCLONE_S3_ACCESS_KEY_ID', 'RCLONE_S3_SECRET_ACCESS_KEY'] as const;

const MERGE_SPECS = {
    run: { keys: ['runs', 'outputs', 'results'], dedupe: false, serial: false },
    pack: { keys: ['products', 'exports', 'outputs'], dedupe: false, serial: true },
    install: { keys: ['runs', 'products'], dedupe: false, serial: true },
    upgrade: { keys: ['packages', 'requirements', 'containers'], dedupe: true, serial: true },
} as const;

// --- [MODELS] --------------------------------------------------------------------------

class Options extends Schema.Opaque<Options>()(
    Schema.Struct(Struct.Record(['outputPath', 'exportOptions', 'buildTargetName', 'checkTargetName', 'fixTargetName', 'testTargetName', 'packTargetName', 'installTargetName', 'cleanTargetName', 'upgradeTargetName', 'attachTargetName'], Schema.optionalKey(Schema.NonEmptyString))),
) {}

const Strings = Schema.Array(Schema.String).pipe(Schema.withDecodingDefaultKey(Effect.succeed([])));
const PackageFiles = Schema.fromJsonString(Schema.Struct({ files: Strings }));
const Payload = <S extends Schema.Top>(value: S) => Schema.optionalKey(Schema.Struct({ value }).pipe(Schema.encodeKeys({ value: '_0' })));
const Setting = Schema.Struct({
    tool: Schema.String,
    condition: Schema.optionalKey(Schema.Struct({ config: Schema.optionalKey(Schema.String), platformNames: Strings })),
    kind: Schema.Struct({ define: Payload(Schema.String), headerSearchPath: Payload(Schema.String), unsafeFlags: Payload(Strings) }),
});

class SwiftPackage extends Schema.Opaque<SwiftPackage>()(
    Schema.Struct({
        described: Schema.Struct({
            name: Schema.String,
            dependencies: Schema.Array(
                Schema.Struct({
                    url: Schema.optionalKey(Schema.String),
                    requirement: Schema.optionalKey(Schema.Struct({ range: Schema.Struct({ lower_bound: Schema.SemVerFromString, upper_bound: Schema.SemVerFromString }).pipe(Schema.Array, Schema.optionalKey) })),
                }),
            ),
            targets: Schema.Array(
                Schema.Struct({
                    name: Schema.String,
                    type: Schema.String,
                    module_type: Schema.String,
                    path: Schema.String,
                    sources: Strings,
                    target_dependencies: Strings,
                    product_dependencies: Strings,
                    resources: Schema.Unknown.pipe(Schema.Array, Schema.optionalKey),
                }),
            ),
            products: Schema.Array(Schema.Struct({ name: Schema.String, targets: Schema.Array(Schema.String), type: Schema.Record(Schema.String, Schema.Unknown) })),
        }).pipe(Schema.fromJsonString),
        dumped: Schema.Struct({
            dependencies: Schema.Array(
                Schema.Struct({
                    fileSystem: Schema.Struct({ identity: Schema.String, path: Schema.String, nameForTargetDependencyResolutionOnly: Schema.optionalKey(Schema.String) }).pipe(Schema.Array, Schema.optionalKey),
                }),
            ),
            targets: Schema.Array(
                Schema.Struct({
                    name: Schema.String,
                    exclude: Strings,
                    publicHeadersPath: Schema.optionalKey(Schema.String),
                    settings: Schema.Array(Setting),
                    dependencies: Schema.Array(Schema.Struct({ product: Schema.optionalKey(Schema.TupleWithRest(Schema.Tuple([Schema.String, Schema.NullOr(Schema.String)]), [Schema.Unknown])) })),
                }),
            ),
        }).pipe(Schema.fromJsonString),
        debug: Schema.String,
        release: Schema.String,
    }),
) {}

const Stamp = Schema.fromJsonString(Schema.Struct({ sources: Schema.Array(Schema.String), files: Schema.Record(Schema.String, Schema.String) }));

class AnalyzerScheme extends Schema.Opaque<AnalyzerScheme>()(
    Schema.Struct({
        name: Schema.String,
        containers: Schema.Array(Schema.String),
        plans: Schema.Array(Schema.Struct({ name: Schema.String, default: Schema.Boolean })),
        tests: Schema.Boolean,
        launch: Schema.optionalKey(Schema.String),
        archive: Schema.optionalKey(Schema.Struct({ configuration: Schema.String, feed: Schema.optionalKey(Schema.String) })),
    }),
) {}

class AnalyzerContainerRaw extends Schema.Opaque<AnalyzerContainerRaw>()(
    Schema.Struct({
        path: Schema.String,
        schemes: Schema.Array(AnalyzerScheme),
        configurations: Schema.Array(Schema.String),
        inputs: Schema.Array(Schema.String),
        projects: Schema.Array(Schema.String),
        products: Schema.Record(Schema.String, Schema.Array(Schema.String)),
        buildFiles: Schema.Array(Schema.String),
    }),
) {}

class AnalyzerReport extends Schema.Opaque<AnalyzerReport>()(
    Schema.Struct({
        containers: Schema.Array(AnalyzerContainerRaw),
        failures: Schema.Record(Schema.String, Schema.String),
    }),
) {}

const AnalyzerReportJson = Schema.fromJsonString(AnalyzerReport);

const BuildFilesMetadata = Schema.Struct({
    technologies: Schema.Array(Schema.String),
    buildFiles: Schema.Array(Schema.String),
});

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [PATHS]

const workspacePath = (at: string) => join('{workspaceRoot}', escapeGlob(at));

const isPackagePath = (at: string) => extname(at) !== '.xcodeproj';

const selfAndAncestors = (at: string, ancestors: (path: string) => readonly string[]): readonly string[] => [at, ...ancestors(at)];

const pruneExclusions = (inputs: NonNullable<TargetConfiguration['inputs']>, ancestors: (path: string) => readonly string[]) => {
    const [named, excluded] = Array.partition(inputs.filter(Predicate.isString), (input) => (input.startsWith('!') ? Result.fail(input) : Result.succeed(input)));
    const held = new Set(named.flatMap((input) => selfAndAncestors(input, ancestors)));
    const pruned = new Set<string>(excluded.filter((input) => held.has(input.slice(1).replace(/\/\*\*\/\*$/u, ''))));
    return Array.dedupe(inputs.filter((input) => !(Predicate.isString(input) && pruned.has(input))));
};

// --- [SWIFT_PACKAGES]

const describePackage = (file: string, { described, dumped, ...bins }: SwiftPackage, published: readonly string[], bundled: readonly string[], builder: { readonly name: string; readonly root: string } | undefined) => {
    const folder = dirname(file);
    const { name, root } = builder ?? { name: described.name, root: folder };
    const stated = new Map(dumped.targets.map((target) => [target.name, target] as const));
    const targets = described.targets.map((target) => {
        const at = join(folder, target.path);
        const { exclude = [], dependencies = [], publicHeadersPath = 'include', settings = [] } = stated.get(target.name) ?? {};
        const owners = Array.groupBy(
            dependencies.flatMap(({ product }) => Array.fromNullishOr(product)),
            ([used]) => used,
        );
        return {
            ...target,
            at,
            root: target.type === 'test' || target.name === described.name ? root : at,
            product: described.products.findLast(({ targets: members }) => target.type === 'executable' && members.includes(target.name))?.name,
            plist: bundled.find((held) => held === join(at, 'Info.plist')),
            entitlements: bundled.filter((held) => held === join(at, `${target.name}.entitlements`)),
            uses: target.product_dependencies.flatMap((used) => (owners[used] ?? [[used, null]]).map(([, owner]) => ({ used, owner }))),
            headers: target.module_type === 'ClangTarget' ? [`-I${join(at, publicHeadersPath)}`] : [],
            flags: settings
                .filter(({ tool, condition: { config = 'debug', platformNames = [] } = {} }) => (tool === 'c' || tool === 'cxx') && config === 'debug' && (platformNames.length === 0 || platformNames.includes('macos')))
                .flatMap(({ kind: { define, headerSearchPath, unsafeFlags } }) => [...Array.fromNullishOr(define).map(({ value }) => `-D${value}`), ...Array.fromNullishOr(headerSearchPath).map(({ value }) => `-I${join(at, value)}`), ...(unsafeFlags?.value ?? [])]),
            inputs: [join(workspacePath(at), '**/*'), ...exclude.map((row) => workspacePath(join(at, row))).flatMap((row) => [`!${row}`, `!${join(row, '**/*')}`])],
        };
    });
    const requirements = described.dependencies
        .flatMap(({ url, requirement }) => Array.cartesian(Array.fromNullishOr(url), requirement?.range ?? []))
        .filter(([url, range]) => !isAbsolute(url) && SemVer.equals(range.upper_bound, range.lower_bound.pipe(SemVer.release, SemVer.bumpMajor)))
        .map(([url, { lower_bound: from }]) => ({ package: folder, url, from: SemVer.format(from) }));
    const locals = dumped.dependencies.flatMap(({ fileSystem = [] }) => fileSystem).map(({ identity, path, nameForTargetDependencyResolutionOnly: key = identity }) => ({ key: key.toLowerCase(), path }));
    const inputs = ['Package.swift', 'Package@swift-*.swift', '.swiftpm/configuration/*.json'].map((entry) => join(workspacePath(folder), entry));
    return { ...bins, file, folder, name, root, title: described.name, built: builder !== undefined, products: described.products, published, targets, requirements, locals, inputs };
};

const findProductTargets = ({ products, targets }: DescribedPackage, names: readonly string[]) => targets.filter(({ name }) => products.some((product) => names.includes(product.name) && product.targets.includes(name)));

const isBuildTarget = (target: DescribedPackage['targets'][number]) => target.type !== 'test';

const relatePackages = (workspaceRoot: string, packages: readonly DescribedPackage[]) => {
    const placed = new Map(packages.map((local) => [resolve(workspaceRoot, local.folder), local] as const));
    const links = packages.flatMap((local) => {
        const held = local.locals.flatMap(({ key, path }) => Array.fromNullishOr(placed.get(path)).map((owner) => ({ key, owner })));
        const uses = local.targets.flatMap((from) => from.uses.map((use) => ({ from, ...use })));
        const used = Array.cartesian(uses, held).filter(([{ owner }, { key }]) => owner === null || owner.toLowerCase() === key);
        return [
            ...held.map(({ owner: to }) => ({ file: local.file, from: local, to, type: DependencyType.static as const, sourceFile: local.file })),
            ...local.targets.flatMap((from) => local.targets.filter(({ name }) => from.target_dependencies.includes(name)).map((to) => ({ file: local.file, from, to, type: DependencyType.implicit as const }))),
            ...used.flatMap(([{ from, used: product }, { owner }]) => findProductTargets(owner, [product]).map((to) => ({ file: local.file, from, to, type: DependencyType.implicit as const }))),
        ];
    });
    const nodes: readonly PackageGraphNode[] = [...packages, ...packages.flatMap(({ targets }) => targets)];
    const graph = Graph.fromSnapshot({ type: 'directed', nodes: nodes.map((data, index) => ({ index, data })), edges: links.map(({ from, to }, index) => ({ index, source: nodes.indexOf(from), target: nodes.indexOf(to), data: undefined })) });
    const owned = packages.flatMap((local) => local.targets.filter(({ root }) => root !== local.root).map((to) => ({ file: local.file, from: local, to, type: DependencyType.implicit as const })));
    const edgesByFile = new Map(
        Record.toEntries(Array.groupBy([...links, ...owned], Struct.get('file'))).map(([file, rows]) => [
            file,
            Array.dedupeWith(
                rows.filter(({ from, to }) => from.root !== to.root).map(({ from, to, file: _file, ...edge }): RawProjectGraphDependency => ({ ...edge, source: from.root, target: to.root })),
                (left, right) => left.source === right.source && left.target === right.target,
            ),
        ]),
    );
    const reach = (start: readonly PackageGraphNode[]) => [...graph.pipe(Graph.dfs({ start: start.map((node) => nodes.indexOf(node)) }), Graph.values)];
    const linkedTargets = (local: DescribedPackage, products?: readonly string[]) => (products === undefined ? local.targets : findProductTargets(local, products));
    return {
        packageAt: (at: string) => Array.fromNullishOr(placed.get(resolve(workspaceRoot, at))),
        edgesFor: (file: string): readonly RawProjectGraphDependency[] => edgesByFile.get(file) ?? [],
        linkedTargets,
        members: (local: DescribedPackage, products?: readonly string[]) => reach([local, ...linkedTargets(local, products)]),
        buildMembers: (local: DescribedPackage, products?: readonly string[]) => reach([local, ...linkedTargets(local, products).filter(isBuildTarget)]),
        reach,
    };
};

const buildPackageParts = (local: DescribedPackage, related: RelatedPackages, options: Options, { executor, targetName, ancestors, resolveOutput }: createPlugin<Options>): readonly ProjectPart[] => {
    const { file, folder, name, root, title, built, products, published, targets, requirements, ...bins } = local;
    const buildTarget = targetName('build');
    const runExecutor = executor('run');
    const resolvedLock = join(workspacePath(folder), 'Package.resolved');
    const buildInputs = [...related.buildMembers(local).flatMap(Struct.get('inputs')), resolvedLock];
    const testInputs = [...related.members(local).flatMap(Struct.get('inputs')), resolvedLock];
    const whole = Array.isReadonlyArrayNonEmpty(products) && products.every(({ type }) => 'executable' in type) && targets.every(({ resources = [] }) => resources.length === 0);
    const listOutputs = (bin: string) => (whole ? products.map((product) => workspacePath(join(bin, product.name))) : []);
    const suite = targets.find(({ type }) => type === 'test');
    const pinned = ['--package-path', folder, '--force-resolved-versions', '--disable-index-store'] as const;
    const buildCmd = ['swift', 'build', ...pinned] as const;
    const releaseCmd = [...buildCmd, '--configuration', 'release'] as const;
    const packageTargets: TargetPart[] = [
        ...(built
            ? []
            : [
                  {
                      verb: 'build',
                      technology: 'swift' as const,
                      target: {
                          executor: runExecutor,
                          cache: true,
                          inputs: buildInputs,
                          options: { runs: [buildCmd], outputs: listOutputs(bins.debug) },
                          configurations: { release: { runs: [releaseCmd], outputs: listOutputs(bins.release) } },
                          ...(products.some((product) => published.some((entry) => Glob.match(Glob.make(entry), relative(folder, join(bins.release, product.name))))) && { defaultConfiguration: 'release' }),
                          metadata: {
                              description: `Builds ${title}, caching its products where every one is an executable and no target holds resources`,
                              help: { command: 'swift build --help', example: { args: ['--product', products[0]?.name ?? title] } },
                          },
                      },
                  },
                  ...(suite === undefined
                      ? []
                      : [
                            {
                                verb: 'test',
                                technology: 'swift' as const,
                                target: {
                                    executor: runExecutor,
                                    cache: true,
                                    dependsOn: [buildTarget],
                                    inputs: testInputs,
                                    options: { runs: [['swift', 'test', ...pinned]] },
                                    metadata: { help: { command: 'swift test --help', example: { args: ['--filter', suite.name] } } },
                                },
                            },
                        ]),
              ]),
        {
            verb: 'upgrade',
            technology: 'swift',
            target: {
                executor: executor('upgrade'),
                inputs: testInputs,
                options: { packages: [folder], requirements },
                metadata: { help: { command: 'swift package update --help', example: { options: { dryRun: true } } } },
            },
        },
    ];
    const packageClean: CleanPart = {
        commands: [['swift', 'package', '--package-path', folder, 'clean']],
        cwd: '.',
        cacheCommands: [['swift', 'package', '--package-path', folder, 'reset']],
        metadata: {
            description: `Removes the build artifacts of ${title}, and under configuration cache its whole build folder, dependency checkouts included`,
            help: { command: 'swift package clean --help', example: {} },
        },
    };
    const tidyTargets = (target: DescribedPackage['targets'][number]): readonly TargetPart[] => {
        const reached = related.reach([target]);
        const lint = (...extra: readonly string[]) => ({
            runs: [['clang-tidy', '--experimental-custom-checks', '--checks=custom-*', '--quiet', ...extra, ...target.sources.map((source) => join(target.at, source)), '--', ...reached.flatMap((node) => ('headers' in node ? node.headers : [])), ...target.flags]],
        });
        return [
            {
                verb: 'check',
                technology: 'swift',
                target: {
                    executor: runExecutor,
                    cache: true,
                    inputs: [...bins.inputs, ...reached.flatMap((node) => node.inputs), ...selfAndAncestors(target.at, ancestors).map((at) => workspacePath(join(at, '.clang-tidy'))), { runtime: 'clang-tidy --version' }],
                    options: lint(),
                },
            },
            { verb: 'fix', technology: 'swift', target: { executor: runExecutor, options: lint('--fix', '--warnings-as-errors=-*') } },
        ];
    };
    const modules = targets
        .filter((target) => target.type !== 'test' && target.name !== title)
        .map((target): { readonly name: string; readonly root: string; readonly target: DescribedPackage['targets'][number] | undefined; readonly rows: readonly TargetPart[]; readonly clean: CleanPart | undefined } => ({
            name: target.name,
            root: target.at,
            target,
            rows: [],
            clean: undefined,
        }));
    return [{ name, root, target: targets.find((target) => target.name === title), rows: packageTargets, clean: packageClean }, ...modules].map(({ target, rows, clean, ...part }): ProjectPart => {
        const [product, plist, entitlements = []] = [target?.product, target?.plist, target?.entitlements];
        const tidy = target !== undefined && target.headers.length > 0 ? tidyTargets(target) : [];
        return Option.match(Option.fromUndefinedOr(product), {
            onNone: () => ({ file, name: part.name, root: part.root, technology: 'swift', manifest: undefined, feed: undefined, buildFiles: [], targets: [...rows, ...tidy], clean }),
            onSome: (productName) => {
                const productInputs = [...related.buildMembers(local, [productName]).flatMap(Struct.get('inputs')), resolvedLock];
                const signed = { run: [...releaseCmd, '--product', productName], sign: ['codesign', '--force', '--options', 'runtime', ...entitlements.flatMap((at) => ['--entitlements', at])] };
                const installRow: TargetPart = {
                    verb: 'install',
                    technology: 'swift',
                    target: { executor: executor('install'), inputs: productInputs, options: { products: [{ ...signed, product: productName }] }, metadata: { help: { command: 'swift build --help', example: { args: ['--jobs', '4'] } } } },
                };
                return Option.match(Option.fromUndefinedOr(plist), {
                    onNone: () => ({ file, name: part.name, root: part.root, technology: 'swift', manifest: undefined, feed: undefined, buildFiles: [], targets: [...rows, ...tidy, installRow], clean }),
                    onSome: (plistPath) => {
                        const productDir = options.outputPath === undefined ? bins.release : join(resolveOutput(options.outputPath, part.root, part.name), 'products', productName);
                        const packOutput = join('{workspaceRoot}', escapeGlob(productDir), `${escapeGlob(productName)}.zip`);
                        const packRow: TargetPart = {
                            verb: 'pack',
                            release: true,
                            technology: 'swift',
                            target: {
                                executor: executor('pack'),
                                cache: true,
                                ...(part.root === root && !built && { dependsOn: [buildTarget] }),
                                inputs: [workspacePath(plistPath), ...productInputs, { env: 'ASC_API_KEY_ID' }],
                                options: { products: [{ ...signed, executable: join(bins.release, productName), folder: productDir }], outputs: [packOutput] },
                                configurations: { release: { release: true, outputs: [packOutput] } },
                                metadata: { help: { command: 'man ditto', example: { args: ['--norsrc'] } } },
                            },
                        };
                        return { file, name: part.name, root: part.root, technology: 'swift', manifest: relative(part.root, plistPath), feed: undefined, buildFiles: [], targets: [...rows, ...tidy, installRow, packRow], clean };
                    },
                });
            },
        });
    });
};

// --- [XCODE_CONTAINERS]

const buildSparkleCommands = (feeds: readonly string[]) =>
    feeds.flatMap((raw) => {
        const url = new URL(raw);
        const prefix = posix.dirname(url.pathname).replace(/^\/+/u, '');
        const filename = posix.basename(url.pathname);
        const remote = prefix === '' ? '":s3:${SPARKLE_FEED_BUCKET}"' : `":s3:\${SPARKLE_FEED_BUCKET}/"${quoteShellArg(prefix)}`;
        const outputFlag = filename === 'appcast.xml' ? '' : ` -o {args.scratch}/${quoteShellArg(filename)}`;
        return [
            `rclone sync ${remote} {args.scratch}`,
            'dest=$(basename {args.file} .dmg) && cp {args.file} {args.scratch}/"${dest}-"{args.version}.dmg',
            `printenv SPARKLE_ED_PRIVATE_KEY | generate_appcast --ed-key-file - --download-url-prefix ${quoteShellArg(new URL('.', url).href)} --auto-prune-update-files${outputFlag} {args.scratch}`,
            `rclone sync {args.scratch} ${remote}`,
        ];
    });

const normalizeContainers = (found: readonly AnalyzerContainerRaw[], workspaceRoot: string, xcconfig: Option.Option<string>, marker: (containerPath: string) => string): readonly AnalyzedContainer[] => {
    const building = (containerPath: string) => {
        const workspaces = found.filter((container) => extname(container.path) === '.xcworkspace' && container.projects.includes(containerPath));
        return Predicate.isTupleOf(workspaces, 1) ? workspaces[0].path : containerPath;
    };
    const extraInputs = Option.toArray(xcconfig).map((at) => normalizePath(relative(workspaceRoot, resolve(workspaceRoot, at))));
    return found.map((container) => {
        const { path, schemes } = container;
        const listing = extname(path) === '.xcworkspace';
        const included = listing ? found.filter((other) => container.projects.includes(other.path)) : [];
        const packaging = Array.dedupe(schemes.filter((scheme) => listing && scheme.containers.some(isPackagePath)).map(Struct.get('name')));
        const held = found.filter((other) => building(other.path) === path).flatMap(Struct.get('schemes'));
        return {
            ...container,
            inputs: [...container.inputs, ...extraInputs],
            projects: Array.union(container.projects, included.flatMap(Struct.get('projects'))),
            buildFiles: Array.union(container.buildFiles, included.flatMap(Struct.get('buildFiles'))),
            schemes: schemes.filter((scheme) => scheme.containers.length > 0),
            packages: schemes
                .flatMap(Struct.get('containers'))
                .filter(isPackagePath)
                .map((at) => resolve(workspaceRoot, at)),
            file: marker(path),
            root: listing ? path : dirname(path),
            name: Predicate.isTupleOf(packaging, 1) ? packaging[0] : basename(path, extname(path)),
            built: building(path),
            located: held.find((scheme) => scheme.containers.some(Predicate.not(isPackagePath)))?.name,
        };
    });
};

const containerEdges = ({ root, projects, products }: AnalyzedContainer, { packageAt, linkedTargets }: RelatedPackages): readonly RawProjectGraphDependency[] =>
    Array.dedupeWith(
        projects.flatMap((at) =>
            packageAt(at)
                .filter((local) => local.root !== root)
                .flatMap((local) =>
                    linkedTargets(local, products[at])
                        .filter((target) => target.root !== root)
                        .map((target): RawProjectGraphDependency => ({ source: root, target: target.root, type: DependencyType.implicit })),
                ),
        ),
        (left, right) => left.source === right.source && left.target === right.target,
    );

const buildXcodePart = (options: Options, container: AnalyzedContainer, { packageAt, members, buildMembers }: RelatedPackages, { workspaceRoot, executor, nxExecutor, targetName, isContained, resolveOutput }: createPlugin<Options>): ProjectPart => {
    const { path, schemes, projects, products, file, root, name, built, located } = container;
    const resolvedOutput = options.outputPath === undefined ? undefined : resolveOutput(options.outputPath, root, name);
    const [buildTarget, packTarget, upgradeTarget] = [targetName('build'), targetName('pack'), targetName('upgrade')];
    const isWorkspace = extname(built) === '.xcworkspace';
    const released = extname(path) === '.xcodeproj';
    const lock = join(built, isWorkspace ? '' : 'project.xcworkspace', 'xcshareddata', 'swiftpm', 'Package.resolved');
    const flags = [isWorkspace ? '-workspace' : '-project', built, '-skipMacroValidation', '-skipPackagePluginValidation'] as const;
    const cloned = join(relative(workspaceRoot, workspaceDataDirectoryForWorkspace(workspaceRoot)), 'xcode-packages', path);
    const destination = ['-destination', `platform=macOS,arch=${machine()},variant=macos`] as const;
    const generic = ['-destination', 'generic/platform=macOS'] as const;
    const invoke = (action: string, scheme: string, ...extra: readonly string[]): Array.NonEmptyReadonlyArray<string> => ['xcodebuild', action, ...flags, '-onlyUsePackageVersionsFromResolvedFile', '-scheme', scheme, ...extra];

    const packages = projects.flatMap((at) => packageAt(at).map((local) => ({ ...Struct.pick(local, ['folder', 'name']), buildMembers: buildMembers(local, products[at]), testMembers: members(local, products[at]) })));
    const seed = packages.map(({ folder }) => join(folder, 'Package.resolved')).at(0);
    const configured = Record.fromIterableWith(container.configurations, (configuration) => [configuration, ['-configuration', configuration]] as const);
    const launches = Array.dedupe(schemes.flatMap(({ launch }) => Array.fromNullishOr(launch)));
    const launched = Predicate.isTupleOf(launches, 1) ? { defaultConfiguration: launches[0].toLowerCase() } : {};
    const builds = schemes.map((scheme) => invoke('build', scheme.name, ...destination));
    const analyzes = schemes.map((scheme) => invoke('analyze', scheme.name, ...destination));
    const archives = schemes.flatMap(({ name: scheme, archive, launch }) => Array.fromNullishOr(archive).map((held) => ({ scheme, launch, ...held })));
    const archived = Array.cartesianWith(Array.fromNullishOr(resolvedOutput), archives, (at, { scheme, configuration, feed }) => {
        const archive = join(at, 'archives', scheme, `${scheme}.xcarchive`);
        const packageDir = join(at, 'packages', scheme);
        const escapedRoot = escapeGlob(at);
        return {
            feed,
            archive,
            packageDir,
            archiveOutput: join('{workspaceRoot}', escapedRoot, 'archives', escapeGlob(scheme), `${escapeGlob(scheme)}.xcarchive`),
            zipOutput: join('{workspaceRoot}', escapedRoot, 'packages', escapeGlob(scheme), '*.zip'),
            dmgOutput: join('{workspaceRoot}', escapedRoot, 'packages', escapeGlob(scheme), '*.dmg'),
            archiveRun: invoke('archive', scheme, ...generic, '-archivePath', archive, '-configuration', configuration),
            devArchiveRun: invoke('archive', scheme, ...generic, '-configuration', configuration),
        };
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
    const configureTests = (rows: readonly { readonly run: Array.NonEmptyReadonlyArray<string>; readonly bundle: readonly string[] }[], added: readonly string[] = [], ...variant: readonly string[]) => ({
        runs: rows.map(({ run }) => [...run, ...added]),
        ...(resolvedOutput !== undefined && { results: rows.map(({ bundle }) => join(resolvedOutput, 'results', `${[...bundle, ...variant].join('-')}.xcresult`)) }),
    });

    const basePaths = [...container.inputs, lock, ...Array.fromNullishOr(seed), ...(isWorkspace ? [join(built, 'contents.xcworkspacedata')] : [])].filter(isContained);
    const buildFiles = container.buildFiles.filter(isContained);
    const sharedTail = [...buildFiles.flatMap((at) => [escapeGlob(at), join(escapeGlob(at), '**/*')]).flatMap((output) => [join('{workspaceRoot}', output), { dependentTasksOutputFiles: output }]), { runtime: 'xcodebuild -version' }] as const;
    const testInputs = ['{projectRoot}/**/*', ...basePaths.map(workspacePath), ...packages.flatMap(Struct.get('testMembers')).flatMap(Struct.get('inputs')), ...sharedTail];
    const buildInputs = ['{projectRoot}/**/*', '!{projectRoot}/**/*.xctestplan', ...basePaths.filter((at) => extname(at) !== '.xctestplan').map(workspacePath), ...packages.flatMap(Struct.get('buildMembers')).flatMap(Struct.get('inputs')), ...sharedTail];

    const syncGenerators = schemes.some((scheme) => scheme.containers.every(isPackagePath)) ? [executor('package-schemes')] : undefined;
    const ranBase = { executor: executor('run'), cache: true, parallelism: false, ...(syncGenerators !== undefined && { syncGenerators }) };
    const buildConfigurations: Record.ReadonlyRecord<string, Record.ReadonlyRecord<string, unknown>> = {
        ...Record.mapEntries(configured, (added, variant) => [variant.toLowerCase(), { runs: builds.map((run) => [...run, ...added]) }]),
        ...(archived.length > 0 && { release: { runs: archived.map(Struct.get('archiveRun')), outputs: archived.map(Struct.get('archiveOutput')) } }),
    };
    const maxTestResults = Math.max(defaults.length, ...Record.values(plans).map((rows) => rows.length));
    const otherPackageNames = Array.dedupe(packages.map(Struct.get('name'))).filter((packageName) => packageName !== name);
    const feeds = Array.dedupe(archived.flatMap(({ feed }) => Array.fromNullishOr(feed)));

    const targets: TargetPart[] = [
        ...(schemes.length > 0
            ? [
                  {
                      verb: 'build',
                      technology: 'xcode' as const,
                      target: {
                          ...ranBase,
                          inputs: buildInputs,
                          ...(archived.length === 0 && { outputs: [] }),
                          ...(released && { dependsOn: [`^${buildTarget}`] }),
                          options: { runs: builds },
                          configurations: buildConfigurations,
                          ...launched,
                          metadata: { description: 'Builds each shared scheme for the architecture of this Mac alone, archiving under configuration release', help: { command: 'xcodebuild build -help', example: { args: ['-quiet'] } } },
                      },
                  },
                  {
                      verb: 'check',
                      technology: 'xcode' as const,
                      target: {
                          ...ranBase,
                          inputs: buildInputs,
                          ...(released && { dependsOn: [`^${buildTarget}`] }),
                          options: { runs: analyzes },
                          configurations: Record.mapEntries(configured, (added, variant) => [variant.toLowerCase(), { runs: analyzes.map((run) => [...run, ...added]) }]),
                          ...launched,
                          metadata: { description: 'Builds and analyzes each shared scheme for the architecture of this Mac alone', help: { command: 'xcodebuild analyze -help', example: { args: ['-quiet'] } } },
                      },
                  },
                  {
                      verb: 'upgrade',
                      technology: 'xcode' as const,
                      target: {
                          executor: executor('upgrade'),
                          parallelism: false,
                          inputs: buildInputs,
                          ...(otherPackageNames.length > 0 && { dependsOn: [{ projects: otherPackageNames, target: upgradeTarget, params: 'forward' as const }] }),
                          options: {
                              containers: schemes.slice(0, 1).map(({ name: scheme }) => ({
                                  lock,
                                  cloned,
                                  ...(seed !== undefined && { seed }),
                                  resolve: ['xcodebuild', '-resolvePackageDependencies', ...flags, '-clonedSourcePackagesDirPath', cloned, '-scheme', scheme],
                              })),
                          },
                          metadata: {
                              description: seed === undefined ? `Moves Package.resolved of ${name} to the newest releases its requirements allow` : `Links Package.resolved of ${name} to ${seed}, then resolves its packages`,
                              help: { command: 'xcodebuild -resolvePackageDependencies -help', example: { options: { dryRun: true } } },
                          },
                      },
                  },
              ]
            : []),
        ...(tests.length > 0
            ? [
                  {
                      verb: 'test',
                      technology: 'xcode' as const,
                      target: {
                          ...ranBase,
                          inputs: testInputs,
                          dependsOn: [buildTarget],
                          options: configureTests(defaults),
                          ...(resolvedOutput !== undefined && maxTestResults > 0 && { outputs: Array.makeBy(maxTestResults, (index) => `{options.results.${index}}`) }),
                          configurations: { ...Record.mapEntries({ ...configured, ...SANITIZERS }, (added, variant) => [variant.toLowerCase(), configureTests(defaults, added, variant)]), ...Record.map(plans, (rows) => configureTests(rows)) },
                          ...launched,
                          metadata: { description: 'Tests the default test plan of each shared scheme, or a non-default plan under the configuration of its lowercase name', help: { command: 'xcodebuild test -help', example: { args: ['-parallel-testing-enabled', 'YES'] } } },
                      },
                  },
              ]
            : []),
        ...(archives.length > 0
            ? [
                  {
                      verb: 'install',
                      technology: 'xcode' as const,
                      target: {
                          executor: executor('install'),
                          parallelism: false,
                          dependsOn: [`^${buildTarget}`],
                          inputs: buildInputs,
                          options: { runs: archives.map(({ scheme, configuration }) => invoke('archive', scheme, ...generic, '-configuration', configuration)), ...(resolvedOutput !== undefined && { symbols: join(resolvedOutput, 'dSYMs') }) },
                          configurations: Record.map(debugged, (rows) => ({ runs: rows.map(Struct.get('run')) })),
                          metadata: { help: { command: 'xcodebuild archive -help', example: { args: ['-jobs', '4'] } } },
                      },
                  },
              ]
            : []),
        ...(archived.length > 0
            ? [
                  {
                      verb: 'pack',
                      release: true,
                      technology: 'xcode' as const,
                      target: {
                          executor: executor('pack'),
                          cache: true,
                          parallelism: false,
                          dependsOn: [buildTarget, `^${buildTarget}`],
                          inputs: [...buildInputs, { dependentTasksOutputFiles: '**/*' }, workspacePath(options.exportOptions ?? join('.config', 'ExportOptions.plist')), { env: 'ASC_API_KEY_ID' }],
                          options: { exports: archived.map(({ devArchiveRun, packageDir }) => ({ run: devArchiveRun, outputDir: packageDir })), outputs: archived.map(Struct.get('zipOutput')), ...(options.exportOptions !== undefined && { exportOptions: options.exportOptions }) },
                          configurations: { release: { release: true, exports: archived.map(({ archive, packageDir }) => ({ archive, outputDir: packageDir })), outputs: archived.map(Struct.get('dmgOutput')) } },
                          metadata: { help: { command: 'man ditto', example: { args: ['--norsrc'] } } },
                      },
                  },
              ]
            : []),
        ...(released && feeds.length > 0
            ? [
                  {
                      verb: 'nx-release-publish',
                      technology: 'xcode' as const,
                      target: {
                          executor: nxExecutor('release-publish'),
                          dependsOn: [packTarget],
                          inputs: [{ dependentTasksOutputFiles: '**/[!.]*.dmg' }],
                          options: { env: { RCLONE_S3_PROVIDER: 'Cloudflare' }, credentials: [...SPARKLE_CREDENTIALS], commands: buildSparkleCommands(feeds) },
                          metadata: { help: { command: 'generate_appcast --help', example: { options: { dryRun: true } } } },
                      },
                  },
              ]
            : []),
    ];

    const derivedDescription = located === undefined ? '' : `the DerivedData folder of ${name} and `;
    const clean: CleanPart | undefined =
        schemes.length > 0
            ? {
                  parallelism: false,
                  cwd: '.',
                  commands: schemes.map(({ name: scheme }) => invoke('clean', scheme)),
                  cacheCommands: Array.fromNullishOr(located).map((scheme) => ['sh', '-c', 'set -eo pipefail; root=$("$@" | plutil -extract 0.buildSettings.BUILD_ROOT raw -); [ -n "$root" ] && rm -rf "$(dirname "$(dirname "$root")")"', 'sh', ...invoke('-showBuildSettings', scheme, ...generic, '-json')]),
                  cachePatterns: [Glob.escape(cloned)],
                  metadata: {
                      description: `Removes the build products of each shared scheme, and under configuration cache ${derivedDescription}the package folder upgrade resolves into`,
                      help: { command: 'xcodebuild clean -help', example: { args: ['-quiet'] } },
                  },
              }
            : undefined;

    return { file, root, name, technology: 'xcode', manifest: released && archived.length > 0 ? relative(root, file) : undefined, feed: feeds[0], buildFiles, targets, clean };
};

// --- [ASSEMBLY]

const mergeTargetRow = (executor: (name: string) => string, first: TargetConfiguration, second: TargetConfiguration): TargetConfiguration => {
    const spec = first.executor === second.executor ? Record.toEntries(MERGE_SPECS).find(([name]) => first.executor === executor(name))?.[1] : undefined;
    const merged = mergeTargetConfigurations(second, first, undefined, undefined, undefined, false);
    return Option.match(Option.fromUndefinedOr(spec), {
        onNone: () => merged,
        onSome: (matched) => {
            const combine = (left: unknown, right: unknown) => {
                const list = [...(Array.isArray(left) ? left : []), ...(Array.isArray(right) ? right : [])];
                return matched.dedupe ? Array.dedupeWith(list, Equal.equals) : list;
            };
            const [firstOpts, secondOpts] = [Predicate.isObject(first.options) ? first.options : {}, Predicate.isObject(second.options) ? second.options : {}];
            const options = {
                ...firstOpts,
                ...secondOpts,
                ...Record.fromEntries(
                    matched.keys.flatMap((key) => {
                        const list = combine(firstOpts[key], secondOpts[key]);
                        return list.length > 0 || key in firstOpts || key in secondOpts ? [[key, list] as const] : [];
                    }),
                ),
            };
            const [firstConfigs, secondConfigs] = [first.configurations ?? {}, second.configurations ?? {}];
            const configNames = Array.dedupe([...Record.keys(firstConfigs), ...Record.keys(secondConfigs)]);
            const configurations =
                configNames.length > 0
                    ? Record.fromIterableWith(configNames, (cfgName) => {
                          const [left, right] = [Predicate.isObject(firstConfigs[cfgName]) ? firstConfigs[cfgName] : {}, Predicate.isObject(secondConfigs[cfgName]) ? secondConfigs[cfgName] : {}];
                          return [
                              cfgName,
                              {
                                  ...left,
                                  ...right,
                                  ...Record.fromEntries(
                                      matched.keys.flatMap((key) => {
                                          const list = combine(left[key] ?? firstOpts[key], right[key] ?? secondOpts[key]);
                                          return list.length > 0 ? [[key, list] as const] : [];
                                      }),
                                  ),
                              },
                          ] as const;
                      })
                    : undefined;
            return {
                ...merged,
                ...(matched.serial || first.parallelism === false || second.parallelism === false ? { parallelism: false } : {}),
                ...(first.dependsOn !== undefined || second.dependsOn !== undefined ? { dependsOn: Array.dedupe([...(first.dependsOn ?? []), ...(second.dependsOn ?? [])]) } : {}),
                ...(first.syncGenerators !== undefined || second.syncGenerators !== undefined ? { syncGenerators: Array.dedupe([...(first.syncGenerators ?? []), ...(second.syncGenerators ?? [])]) } : {}),
                ...(first.inputs !== undefined || second.inputs !== undefined ? { inputs: Array.dedupe([...(first.inputs ?? []), ...(second.inputs ?? [])]) } : {}),
                options,
                ...(configurations !== undefined && { configurations }),
            };
        },
    });
};

const assembleProject = (group: Array.NonEmptyReadonlyArray<ProjectPart>, { executor, ancestors }: createPlugin<Options>) => {
    const owner = group.find(({ technology }) => technology === 'xcode') ?? group[0];
    const manifest = owner.manifest ?? group.flatMap((part) => Array.fromNullishOr(part.manifest))[0];
    const feed = owner.feed ?? group.flatMap((part) => Array.fromNullishOr(part.feed))[0];
    const buildFiles = Array.dedupe(group.flatMap(Struct.get('buildFiles')));
    const cleanParts = group.flatMap((part) => Array.fromNullishOr(part.clean));
    const clean: CleanPart | undefined =
        cleanParts.length === 0
            ? undefined
            : {
                  cwd: '.',
                  ...(cleanParts.some((item) => (item.commands?.length ?? 0) > 0) && { commands: cleanParts.flatMap(({ commands = [] }) => commands) }),
                  ...(cleanParts.some((item) => (item.cacheCommands?.length ?? 0) > 0) && { cacheCommands: cleanParts.flatMap(({ cacheCommands = [] }) => cacheCommands) }),
                  ...(cleanParts.some((item) => (item.cachePatterns?.length ?? 0) > 0) && { cachePatterns: Array.dedupe(cleanParts.flatMap(({ cachePatterns = [] }) => cachePatterns)) }),
                  ...(cleanParts.some((item) => item.parallelism === false) && { parallelism: false }),
                  ...(cleanParts.at(-1)?.metadata !== undefined && { metadata: cleanParts.at(-1)?.metadata }),
              };
    const targets = Record.collect(Array.groupBy(group.flatMap(Struct.get('targets')), Struct.get('verb')), (verb, rows): TargetPart => {
        const merged = rows.slice(1).reduce<TargetConfiguration>((held, { target }) => mergeTargetRow(executor, held, target), rows[0].target);
        const techList = Array.dedupe(rows.map(Struct.get('technology')));
        const runtimeInput = verb === 'nx-release-publish' ? [] : [SWIFT_RUNTIME];
        const inputs = merged.inputs === undefined ? undefined : [...pruneExclusions(merged.inputs, ancestors), ...runtimeInput];
        return {
            verb,
            target: { ...merged, ...(inputs !== undefined && { inputs }), metadata: { ...merged.metadata, technologies: techList } },
            technology: techList[0] ?? 'swift',
            ...(rows.some((row) => row.release === true) && { release: true }),
        };
    });
    return {
        ownerFile: owner.file,
        root: owner.root,
        project: {
            name: owner.name,
            metadata: { technologies: Array.dedupe(group.map(Struct.get('technology'))), platforms: ['darwin'], ...(buildFiles.length > 0 && { buildFiles }) },
            ...(manifest !== undefined && { release: { version: { versionActionsOptions: { manifest, ...(feed !== undefined && { feed }) } } } }),
            targets,
            ...(clean !== undefined && { clean }),
        },
    };
};

// --- [CACHES]

const inspectSwiftPackage = Effect.fnUntraced(function* (run: RunProcess, workspaceRoot: string, folder: string) {
    const swift = (command: string, ...argv: readonly string[]) => Effect.map(run(['swift', command, '--package-path', folder, '--experimental-skip-acquiring-lock', ...argv], { cwd: workspaceRoot }), Struct.get('stdout'));
    const bin = (...argv: readonly string[]) => Effect.map(swift('build', ...argv, '--show-bin-path'), (at) => relative(workspaceRoot, at.trim()));
    return yield* Effect.fromResult(Result.all(yield* Effect.all({ described: swift('package', 'describe', '--type', 'json'), dumped: swift('package', 'dump-package'), debug: bin(), release: bin('--configuration', 'release') }, { concurrency: 'unbounded', mode: 'result' })));
});

const emptyJson = () => Effect.succeed('{}');

const readPackagesCached = Effect.fnUntraced(function* (run: RunProcess, workspaceRoot: string, manifests: readonly string[], installed: readonly string[], toolchains: Option.Option<string>) {
    const fs = yield* FileSystem.FileSystem;
    const cache = new PluginCache<{ readonly stamp: string; readonly raw: RawSwiftPackage }>(join(workspaceDataDirectoryForWorkspace(workspaceRoot), 'rasm-nx-swift-packages.hash'));
    const envGeneration = getDaemonClientEnvGeneration();
    const installedStamp = hashObject([...installed.map((at) => [at, hashFile(at)]), ['TOOLCHAINS', Option.getOrNull(toolchains)]]);
    const sourceHashes = yield* Effect.tryPromise({
        try: () =>
            hashMultiGlobWithWorkspaceContext(
                workspaceRoot,
                manifests.map((file) => [escapeGlob(file), join(escapeGlob(dirname(file)), 'Package@swift-*.swift')]),
            ),
        catch: (cause) => new Cause.UnknownError(cause, 'Failed to hash Swift package manifests'),
    });
    const dirtyRef = yield* Ref.make(false);
    const readOne = Effect.fnUntraced(function* (file: string, index: number) {
        const folder = dirname(file);
        const key = hashObject({ file, workspaceRoot });
        const stamp = hashObject([sourceHashes[index] ?? '', installedStamp]);
        const cached = Option.fromUndefinedOr(cache.get(key)).pipe(Option.filter((entry) => entry.stamp === stamp));
        const raw = yield* Option.match(cached, {
            onSome: ({ raw: held }) => Effect.succeed(held),
            onNone: Effect.fnUntraced(function* () {
                const fresh = yield* inspectSwiftPackage(run, workspaceRoot, folder);
                cache.set(key, { stamp, raw: fresh });
                yield* Ref.set(dirtyRef, true);
                return fresh;
            }),
        });
        const decoded = yield* Schema.decodeEffect(SwiftPackage)(raw);
        const { files } = yield* fs.readFileString(join(workspaceRoot, folder, 'package.json')).pipe(Effect.catchReason('PlatformError', 'NotFound', emptyJson), Effect.flatMap(Schema.decodeEffect(PackageFiles)));
        return { file, decoded, files };
    });
    const entries = yield* Effect.forEach(manifests, (file, index) => Effect.result(readOne(file, index)), { concurrency: 'unbounded' }).pipe(
        Effect.ensuring(Ref.get(dirtyRef).pipe(Effect.flatMap((dirty) => (dirty && getDaemonClientEnvGeneration() === envGeneration ? Effect.sync(() => cache.writeToDisk()) : Effect.void)))),
    );
    return Array.zip(manifests, entries);
});

const readXcodeCached = Effect.fnUntraced(function* (run: RunProcess, workspaceRoot: string, containers: readonly string[], binary: string) {
    const cache = new PluginCache<{ readonly stamp: string; readonly raw: string }>(join(workspaceDataDirectoryForWorkspace(workspaceRoot), 'rasm-nx-swift-xcode.hash'));
    const envGeneration = getDaemonClientEnvGeneration();
    const key = hashObject({ containers, workspaceRoot });
    const [sourceHash = ''] = yield* Effect.tryPromise({
        try: () => hashMultiGlobWithWorkspaceContext(workspaceRoot, [[XCODE_GLOB, XCODE_AUX_GLOB]]),
        catch: (cause) => new Cause.UnknownError(cause, 'Failed to hash Xcode container inputs'),
    });
    const stamp = hashObject([sourceHash, hashFile(binary)]);
    const cached = Option.fromUndefinedOr(cache.get(key)).pipe(Option.filter((entry) => entry.stamp === stamp));
    return yield* Option.match(cached, {
        onSome: ({ raw }) => Schema.decodeEffect(AnalyzerReportJson)(raw),
        onNone: Effect.fnUntraced(function* () {
            const { stdout } = yield* run([binary, 'analyze', ...containers], { cwd: workspaceRoot });
            const decoded = yield* Schema.decodeEffect(AnalyzerReportJson)(stdout).pipe(Effect.catchTag('SchemaError', ({ message }) => new Cause.NoSuchElementError(`nx-swift-analyzer report unreadable, ${analyzer.rebuildHint(binary, workspaceRoot)} rebuilds it: ${message}`)));
            const writeCache = () => {
                cache.set(key, { stamp, raw: stdout });
                cache.writeToDisk();
            };
            yield* getDaemonClientEnvGeneration() === envGeneration ? Effect.sync(writeCache) : Effect.void;
            return decoded;
        }),
    });
});

// --- [PRODUCERS]

const findProducers = (projects: Record.ReadonlyRecord<string, ProjectConfiguration>): readonly RawProjectGraphDependency[] => {
    const consumers = Record.collect(projects, (name, data) =>
        Schema.decodeUnknownOption(BuildFilesMetadata)(data.metadata).pipe(
            Option.filter(({ technologies, buildFiles }) => technologies.includes('xcode') && buildFiles.length > 0),
            Option.map(({ buildFiles }) => buildFiles.map((at) => ({ source: name, at }))),
            Option.getOrElse(Array.empty<{ readonly source: string; readonly at: string }>),
        ),
    ).flat();
    return Array.match(consumers, {
        onEmpty: Array.empty,
        onNonEmpty: (list) => {
            const outputs = Record.collect(projects, (name, data) =>
                Record.collect(
                    Record.filter(data.targets ?? {}, ({ outputs: targetOutputs }) => targetOutputs !== undefined),
                    (target, { configurations = {} }) =>
                        [{}, ...Record.keys(configurations).map((configuration) => ({ configuration }))]
                            .flatMap((selected) => getOutputsForTargetAndConfiguration({ project: name, target, ...selected }, {}, { name, type: 'lib', data }))
                            .filter((output) => !output.startsWith('!'))
                            .map((output) => ({ name, output, covering: Glob.make(`${output}{,/**}`, { dot: true }) })),
                ).flat(),
            ).flat();
            return list.flatMap(({ source, at }) => Array.dedupe(outputs.filter(({ name, output, covering }) => name !== source && (Glob.match(covering, at) || paths.dirChain(output).includes(at))).map(Struct.get('name'))).map((target): RawProjectGraphDependency => ({ source, target, type: DependencyType.implicit })));
        },
    });
};

// --- [PREPARE]

const checkAnalyzerStamp = Effect.fnUntraced(function* (binary: string, { workspaceRoot, relativize, multiGlob }: createPlugin<Options>) {
    const fs = yield* FileSystem.FileSystem;
    const { sources: stampSources, files: hashes } = yield* fs.readFileString(`${binary}.hash`).pipe(
        Effect.flatMap(Schema.decodeEffect(Stamp)),
        Effect.orElseSucceed(() => ({ sources: Array.empty<string>(), files: { [relativize(`${binary}.hash`)]: '' } })),
    );
    const found = yield* stampSources.length > 0 ? Effect.tryPromise({ try: () => multiGlob(stampSources), catch: (cause) => new Cause.UnknownError(cause, 'Failed to glob analyzer sources') }) : Effect.succeed(Array.empty<readonly string[]>());
    const changed = Array.union(found.flat(), Record.keys(hashes)).filter((file) => hashes[file] !== hashFile(join(workspaceRoot, file)));
    yield* Array.match(changed, {
        onEmpty: () => Effect.void,
        onNonEmpty: (stale) => Effect.fail(new Cause.UnknownError(stale, `nx-swift-analyzer predates ${stale.join(', ')}, ${analyzer.rebuildHint(binary, workspaceRoot)} rebuilds it`)),
    });
    return [...stampSources, escapeGlob(relativize(`${binary}.hash`))];
});

const verifyAnalyzerStamp = Effect.fnUntraced(function* (binary: string, context: createPlugin<Options>) {
    const { workspaceRoot, isProject, isContained, relativize } = context;
    const fs = yield* FileSystem.FileSystem;
    const analyzerDir = analyzer.root(binary);
    const ownerManifest = findPackageJSON(pathToFileURL(binary));
    const inWorkspace = isContained(relative(workspaceRoot, analyzerDir)) && ((yield* fs.exists(join(analyzerDir, 'Package.swift'))) || (ownerManifest !== undefined && isProject(relativize(dirname(ownerManifest)))));
    return yield* inWorkspace ? checkAnalyzerStamp(binary, context) : Effect.succeed(Array.empty<string>());
});

const runXcodeAnalysis = Effect.fnUntraced(
    function* (run: RunProcess, developer: Option.Option<string>, containers: readonly string[], context: createPlugin<Options>): Effect.fn.Return<XcodeOutcome, Error, FileSystem.FileSystem | ChildProcessSpawner.ChildProcessSpawner> {
        const fs = yield* FileSystem.FileSystem;
        yield* developer.pipe(
            Effect.fromOption,
            Effect.flatMap((dev) => fs.access(join(dev, 'usr', 'bin', 'xcodebuild'))),
            Effect.mapError(() => new Cause.NoSuchElementError('xcodebuild absent')),
        );
        const binary = yield* analyzer(context.workspaceRoot);
        const stampPatterns = yield* verifyAnalyzerStamp(binary, context);
        const report = yield* readXcodeCached(run, context.workspaceRoot, containers, binary);
        return { _tag: 'Analyzed' as const, binary, report, stampPatterns };
    },
    Effect.catchIf(Cause.isNoSuchElementError, ({ message }) => Effect.succeed({ _tag: 'Missing' as const, warning: message })),
);

const analyzeXcodeContainers = (run: RunProcess, developer: Option.Option<string>, containers: readonly string[], context: createPlugin<Options>) =>
    containers.length === 0 ? Effect.succeed<XcodeOutcome>({ _tag: 'Skipped' }) : runXcodeAnalysis(run, developer, containers, context).pipe(Effect.map((outcome) => (outcome._tag === 'Missing' ? { _tag: 'Missing' as const, warning: `no Xcode target from ${containers.join(', ')}: ${outcome.warning}` } : outcome)));

const makeFileEntry = (
    file: string,
    overrides: { readonly projects?: Record.ReadonlyRecord<string, AssembledProject>; readonly edges?: readonly RawProjectGraphDependency[]; readonly sources?: readonly string[]; readonly installed?: readonly string[]; readonly environment?: readonly string[]; readonly warnings?: readonly string[] } = {},
) =>
    [
        file,
        {
            projects: overrides.projects ?? {},
            edges: overrides.edges ?? Array.empty<RawProjectGraphDependency>(),
            sources: overrides.sources ?? Array.empty<string>(),
            installed: overrides.installed ?? Array.empty<string>(),
            environment: overrides.environment ?? Array.empty<string>(),
            warnings: overrides.warnings ?? Array.empty<string>(),
        },
    ] as const;

const prepareDarwinWorkspace = Effect.fnUntraced(function* (missed: Array.NonEmptyReadonlyArray<string>, options: Options, context: createPlugin<Options>) {
    const { workspaceRoot, configFiles, ancestors, multiGlob } = context;
    const fs = yield* FileSystem.FileSystem;
    const allFiles = new Set(configFiles);
    const manifests = configFiles.filter((file) => basename(file) === 'Package.swift').toSorted();
    const legacy = configFiles.filter((file) => basename(file) === 'project.pbxproj' && !allFiles.has(join(dirname(file), 'project.xcproj')));
    const containers = configFiles.filter((file) => basename(file) === 'project.xcproj' || (basename(file) === 'contents.xcworkspacedata' && isPackagePath(dirname(dirname(file))))).toSorted();
    const marker = (containerPath: string) => containers.find((file) => dirname(file) === containerPath) ?? containerPath;
    const [{ default: which }, { run }] = yield* Effect.all(
        [Effect.tryPromise({ try: () => import('which'), catch: (cause) => new Cause.UnknownError(cause, 'Failed to load which') }), Effect.tryPromise({ try: () => import('@rasm/process/run'), catch: (cause) => new Cause.UnknownError(cause, 'Failed to load @rasm/process/run') })],
        { concurrency: 'unbounded' },
    );
    const [developer, swiftBin, toolchains, xcconfig, bundledGlob] = yield* Effect.all(
        [
            Effect.firstSuccessOf([Config.option(Config.NonEmptyString('DEVELOPER_DIR')).pipe(Effect.flatMap(Effect.fromOption)), fs.readLink('/var/db/xcode_select_link'), Effect.map(run(['xcode-select', '--print-path'], { cwd: workspaceRoot }), ({ stdout }) => stdout.trim())]).pipe(
                Effect.tap(fs.access),
                Effect.option,
            ),
            Effect.tryPromise({ try: () => which('swift', { nothrow: true }), catch: (cause) => new Cause.UnknownError(cause, 'Failed to locate swift') }).pipe(Effect.map(Option.fromNullOr)),
            Config.option(Config.NonEmptyString('TOOLCHAINS')),
            Config.option(Config.NonEmptyString('XCODE_XCCONFIG_FILE')),
            Effect.tryPromise({ try: () => multiGlob(['**/{Info.plist,*.entitlements}']), catch: (cause) => new Cause.UnknownError(cause, 'Failed to glob Apple metadata files') }),
        ],
        { concurrency: 'unbounded' },
    );
    const bundled = bundledGlob[0] ?? [];
    const toolchain = Option.all([developer, swiftBin]);
    const swiftInstalled = Option.match(toolchain, { onNone: Array.empty<string>, onSome: ([dev, swift]) => [join(dev, '..', 'version.plist'), swift] });
    const xcodeOutcome = yield* analyzeXcodeContainers(run, developer, containers, context);
    const analyzerMissing = xcodeOutcome._tag === 'Missing';
    const analyzerInstalled = xcodeOutcome._tag === 'Analyzed' ? [xcodeOutcome.binary] : Array.empty<string>();
    const analyzerStampSources = xcodeOutcome._tag === 'Analyzed' ? xcodeOutcome.stampPatterns : Array.empty<string>();
    const analyzedContainers = xcodeOutcome._tag === 'Analyzed' ? normalizeContainers(xcodeOutcome.report.containers, workspaceRoot, xcconfig, marker) : Array.empty<AnalyzedContainer>();
    const xcodeFailures = xcodeOutcome._tag === 'Analyzed' ? Record.toEntries(xcodeOutcome.report.failures).map(([containerPath, reason]) => [marker(containerPath), new Cause.UnknownError(containerPath, reason)] as const) : Array.empty<readonly [string, Error]>();
    const packageEntries = yield* Option.isSome(toolchain) && manifests.length > 0
        ? readPackagesCached(run, workspaceRoot, manifests, swiftInstalled, toolchains)
        : Effect.succeed(Array.empty<readonly [string, Result.Result<{ readonly file: string; readonly decoded: SwiftPackage; readonly files: readonly string[] }, Error>]>());
    const [describedPackages, packageFailures] = Array.partition(packageEntries, ([file, result]) =>
        Result.match(result, {
            onFailure: (error) => Result.fail([file, error] as const),
            onSuccess: ({ decoded, files }) =>
                Result.succeed(
                    describePackage(
                        file,
                        decoded,
                        files,
                        bundled,
                        analyzedContainers.findLast(({ packages: built }) => built.includes(resolve(workspaceRoot, dirname(file)))),
                    ),
                ),
        }),
    );
    const warningPairs: readonly (readonly [string, string])[] = [
        ...(Option.isNone(toolchain) && manifests[0] !== undefined ? [[manifests[0], `no project from ${manifests.join(', ')}: no Swift toolchain`] as const] : []),
        ...(xcodeOutcome._tag === 'Missing' && containers[0] !== undefined ? [[containers[0], xcodeOutcome.warning] as const] : []),
        ...Array.cartesian(
            describedPackages.flatMap(({ file, targets }) => targets.map(({ at }) => ({ file, at }))),
            manifests,
        )
            .filter(([{ file, at }, inner]) => inner !== file && selfAndAncestors(dirname(inner), ancestors).includes(at))
            .map(([{ file }, inner]) => [file, `${inner}: compiled into a target of ${file}, exclude or move it`] as const),
    ];
    const warningsByFile = Array.groupBy(warningPairs, ([file]) => file);
    const warningsFor = (file: string) => (warningsByFile[file] ?? []).map(([, message]) => message);
    const related = relatePackages(workspaceRoot, describedPackages);
    const allParts = [...describedPackages.flatMap((local) => buildPackageParts(local, related, options, context)), ...analyzedContainers.map((container) => buildXcodePart(options, container, related, context))];
    const [validGroups, conflictGroups] = Array.partition(Record.toEntries(Array.groupBy(allParts, Struct.get('root'))), (entry) => (entry[1].every(({ name }) => name === entry[1][0].name) ? Result.succeed(entry) : Result.fail(entry)));
    const failures = new Map<string, Error>([
        ...legacy.map((file) => [file, new Cause.UnknownError(file, `${file}: no project.xcproj beside it`)] as const),
        ...xcodeFailures,
        ...packageFailures,
        ...conflictGroups.map(([root, group]) => [group[0].file, new Cause.UnknownError(root, `${root} holds projects named ${group.map(Struct.get('name')).join(' and ')}`)] as const),
    ]);
    const projectsByOwnerFile = new Map(
        Record.toEntries(
            Array.groupBy(
                validGroups.map(([, group]) => assembleProject(group, context)),
                Struct.get('ownerFile'),
            ),
        ).map(([ownerFile, rows]) => [ownerFile, Record.fromIterableWith(rows, ({ root, project }) => [root, project] as const)] as const),
    );
    const containerEdgesByFile = new Map(analyzedContainers.map((container) => [container.file, containerEdges(container, related)] as const));
    const containerEntryFor = (file: string) =>
        analyzerMissing
            ? makeFileEntry(file, { warnings: warningsFor(file) })
            : makeFileEntry(file, {
                  projects: projectsByOwnerFile.get(file) ?? {},
                  edges: containerEdgesByFile.get(file) ?? [],
                  sources: [XCODE_GLOB, XCODE_AUX_GLOB, ...analyzerStampSources, '**/Package.swift', '**/Package@swift-*.swift', '**/package.json'],
                  installed: [...analyzerInstalled, ...swiftInstalled],
                  environment: ['XCODE_XCCONFIG_FILE', 'DEVELOPER_DIR', 'TOOLCHAINS'],
                  warnings: warningsFor(file),
              });
    const byFile = new Map(
        missed
            .filter((file) => !failures.has(file))
            .map((file) =>
                Match.value(basename(file)).pipe(
                    Match.when('Package.swift', () =>
                        Option.match(toolchain, {
                            onNone: () => makeFileEntry(file, { warnings: warningsFor(file) }),
                            onSome: () =>
                                makeFileEntry(file, {
                                    projects: projectsByOwnerFile.get(file) ?? {},
                                    edges: related.edgesFor(file),
                                    sources: [escapeGlob(file), join(escapeGlob(dirname(file)), 'Package@swift-*.swift'), escapeGlob(join(dirname(file), 'package.json')), '**/Package.swift', '**/{Info.plist,*.entitlements}', XCODE_GLOB, '**/*.xcscheme'],
                                    installed: [...swiftInstalled, ...analyzerInstalled],
                                    environment: ['DEVELOPER_DIR', 'TOOLCHAINS'],
                                    warnings: warningsFor(file),
                                }),
                        }),
                    ),
                    Match.when('project.pbxproj', () => makeFileEntry(file, { sources: [escapeGlob(file), escapeGlob(join(dirname(file), 'project.xcproj'))] })),
                    Match.when('contents.xcworkspacedata', () => (isPackagePath(dirname(dirname(file))) ? containerEntryFor(file) : makeFileEntry(file, { sources: [escapeGlob(file)] }))),
                    Match.orElse(() => containerEntryFor(file)),
                ),
            ),
    );
    return { byFile, failures };
});

const prepareWorkspace = (missed: Array.NonEmptyReadonlyArray<string>, options: Options, context: createPlugin<Options>) =>
    platform === 'darwin' ? prepareDarwinWorkspace(missed, options, context) : Effect.succeed({ byFile: new Map(missed.map((file) => makeFileEntry(file, { sources: [escapeGlob(file)] }))), failures: new Map<string, Error>() });

// --- [COMPOSITION] ---------------------------------------------------------------------

const base = createPlugin({
    module: import.meta.url,
    glob: GLOB,
    options: Options,
    versionActions: true,
    dependencies: true,
    prepare: prepareWorkspace,
    nodes: (file, _options, _context, prepared) => {
        const failure = prepared.failures.get(file);
        return failure === undefined ? prepared.byFile.get(file) : Effect.fail(failure);
    },
});

const plugin: NxPlugin<Options> = {
    ...base,
    createDependencies: (options, context) => Promise.resolve(base.createDependencies?.(options, context) ?? []).then((edges) => [...edges, ...findProducers(context.projects)]),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export default plugin;
