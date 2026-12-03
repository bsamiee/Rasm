import { join, relative } from 'node:path';
import { DependencyType, type RawProjectGraphDependency } from '@nx/devkit';
import { inside, type Verbs } from '@rasm/nx/inference';
import { spawned } from '@rasm/nx/runtime';
import { Array, Effect, Glob, Graph, Option, Predicate, Record, Schema } from 'effect';
import { ATTACH, EXECUTORS, INPUTS, type Options, type Part, PLUGIN, sequenced, SWIFTPM } from '#/targets';

// --- [TYPES] ---------------------------------------------------------------------------

interface Package {
    readonly file: string;
    readonly root: string;
    readonly plists: Readonly<Record<string, string>>;
    readonly entitled: Readonly<Record<string, string>>;
    readonly declared: Declared;
    readonly bins: Readonly<Record<'debug' | 'release', string>>;
    readonly shipped: readonly string[];
    readonly manifest: Described;
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const MANIFEST = 'Package.swift';
const PACKAGED = 'package.json';
const INFO = 'Info.plist';
const ENTITLEMENTS = '.entitlements';
const RESOLVED = 'Package.resolved';

// --- [MODELS] --------------------------------------------------------------------------

const Listed = Schema.Array(Schema.String).pipe(Schema.withDecodingDefaultKey(Effect.succeed([])));
const Tests = Schema.Literal('test');
const Executable = Schema.Literal('executable');
class Described extends Schema.Struct({
    name: Schema.String,
    targets: Schema.Array(Schema.Struct({ name: Schema.String, type: Schema.String, path: Schema.String, target_dependencies: Listed, product_dependencies: Listed, resources: Schema.Array(Schema.Unknown).pipe(Schema.withDecodingDefaultKey(Effect.succeed([]))) })),
    products: Schema.Array(Schema.Struct({ name: Schema.String, targets: Schema.Array(Schema.String), type: Schema.Record(Schema.String, Schema.Unknown) })),
}).pipe(Schema.fromJsonString, Schema.Opaque<Described>()) {
    static readonly read = (workspaceRoot: string, root: string) => Effect.flatMap(swift(workspaceRoot, root)('package', 'describe', '--type', 'json'), Schema.decodeEffect(Described));
}
class Declared extends Schema.Struct({
    dependencies: Schema.Array(
        Schema.Struct({
            fileSystem: Schema.optionalKey(Schema.Tuple([Schema.Struct({ identity: Schema.String, path: Schema.String, nameForTargetDependencyResolutionOnly: Schema.optionalKey(Schema.String) })])),
            sourceControl: Schema.Array(
                Schema.Struct({
                    location: Schema.Struct({ remote: Schema.Array(Schema.Struct({ urlString: Schema.String })).pipe(Schema.withDecodingDefaultKey(Effect.succeed([]))) }),
                    requirement: Schema.Struct({ range: Schema.Array(Schema.Struct({ lowerBound: Schema.SemVerFromString, upperBound: Schema.SemVerFromString })).pipe(Schema.withDecodingDefaultKey(Effect.succeed([]))) }),
                }),
            ).pipe(Schema.withDecodingDefaultKey(Effect.succeed([]))),
        }),
    ),
    targets: Schema.Array(Schema.Struct({ name: Schema.String, type: Schema.String, exclude: Listed, dependencies: Schema.Array(Schema.Struct({ product: Schema.optionalKey(Schema.TupleWithRest(Schema.Tuple([Schema.String, Schema.NullOr(Schema.String)]), [Schema.Unknown])) })) })),
}).pipe(Schema.fromJsonString, Schema.Opaque<Declared>()) {
    static readonly read = (workspaceRoot: string, root: string) => Effect.flatMap(swift(workspaceRoot, root)('package', 'dump-package'), Schema.decodeEffect(Declared));
}
const Shipped = Schema.fromJsonString(Schema.Struct({ files: Listed }));

// --- [OPERATIONS] ----------------------------------------------------------------------

const swift =
    (workspaceRoot: string, root: string) =>
    (command: string, ...argv: readonly string[]) =>
        spawned(['swift', command, '--package-path', root, '--experimental-skip-acquiring-lock', ...argv], { cwd: workspaceRoot });

const locals = ({ dependencies }: Declared, described: ReadonlyMap<string, Package>) =>
    dependencies.flatMap(({ fileSystem }) => fileSystem?.flatMap(({ identity, path, nameForTargetDependencyResolutionOnly }) => Array.fromNullishOr(described.get(path)).map((held) => ({ key: (nameForTargetDependencyResolutionOnly ?? identity).toLowerCase(), held }))) ?? []);

const productsOf = ({ targets }: Declared, linked: ReturnType<typeof locals>) => {
    const named = Map.groupBy(
        linked.flatMap(({ key, held }) => held.manifest.products.map((product) => ({ key, held, product }))),
        ({ product }) => product.name,
    );
    const qualified = new Map(
        targets.map(
            ({ name, dependencies }) =>
                [
                    name,
                    Map.groupBy(
                        dependencies.flatMap(({ product }) => Array.fromNullishOr(product)),
                        ([product]) => product,
                    ),
                ] as const,
        ),
    );
    return ({ name, product_dependencies }: Described['targets'][number]) =>
        product_dependencies.flatMap((product) => {
            const choices = qualified.get(name)?.get(product) ?? [];
            return (named.get(product) ?? []).filter(({ key }) => choices.length === 0 || choices.some(([, owner]) => owner === null || owner.toLowerCase() === key));
        });
};

const modules = ({ name: named, targets }: Described) => targets.filter(({ name, type }) => !Schema.is(Tests)(type) && name !== named);

const sources = ({ root, manifest, declared }: Package, described: ReadonlyMap<string, Package>, products: Option.Option<readonly string[]>): readonly string[] => {
    const indexed = new Map(manifest.targets.map(({ name }, index) => [name, index] as const));
    const excluded = new Map(declared.targets.map(({ name, exclude }) => [name, exclude] as const));
    const graph = Graph.fromSnapshot({
        type: 'directed',
        nodes: manifest.targets.map((data, index) => ({ index, data })),
        edges: manifest.targets.flatMap(({ target_dependencies }, source) => target_dependencies.flatMap((name) => Array.fromNullishOr(indexed.get(name))).map((target) => ({ source, target, data: undefined }))).map((edge, index) => ({ ...edge, index })),
    });
    const linked = Option.map(products, (names) => new Set(manifest.products.filter(({ name }) => names.includes(name)).flatMap(({ targets }) => targets)));
    const reached = graph.pipe(Graph.dfs({ start: Graph.findNodes(graph, ({ name }) => Option.match(linked, { onNone: () => true, onSome: (held) => held.has(name) })) }), Graph.values, Array.fromIterable);
    const dependencies = locals(declared, described);
    const used = reached.flatMap(productsOf(declared, dependencies));
    return [
        ...reached.flatMap((module) => [join('{workspaceRoot}', root, module.path, '**/*'), ...(excluded.get(module.name) ?? []).flatMap((row) => [row, join(row, '**/*')].map((path) => `!${join('{workspaceRoot}', root, module.path, path)}`))]),
        ...[MANIFEST, 'Package@swift-*.swift', '.swiftpm/configuration/*.json'].map((file) => join('{workspaceRoot}', root, file)),
        ...dependencies.flatMap(({ held }) => sources(held, described, Option.some(used.filter((dependency) => dependency.held === held).map(({ product }) => product.name)))),
    ];
};

const pruneExclusions = <A>(inputs: readonly (string | A)[]) => {
    const negated = (input: string | A): input is string => Predicate.isString(input) && input.startsWith('!');
    const named = inputs.filter((input): input is string => Predicate.isString(input) && !negated(input));
    return inputs.filter((input) => !negated(input) || !named.some(inside(input.slice(1).replace(/\/\*\*\/\*$/u, ''))));
};

const packageParts = (options: Options, local: Package, described: ReadonlyMap<string, Package>, owners: ReadonlyMap<Package, Part>): readonly Part[] => {
    const { file, root, plists, entitled, manifest, bins, shipped } = local;
    const whole = Array.isReadonlyArrayNonEmpty(manifest.products) && manifest.products.every(({ type }) => 'executable' in type) && manifest.targets.every(({ resources }) => resources.length === 0);
    const suites = manifest.targets.filter(({ type }) => Schema.is(Tests)(type));
    const inputs = pruneExclusions([...sources(local, described, Option.none()), join('{workspaceRoot}', root, RESOLVED), ...INPUTS]);
    const build = ['swift', 'build', '--package-path', root, ...SWIFTPM] as const;
    const test = ['swift', 'test', '--package-path', root, ...SWIFTPM] as const;
    const written = (folder: string) => (whole ? manifest.products.map(({ name }) => join('{workspaceRoot}', folder, name)) : []);
    const released = written(bins.release);
    const work: Verbs = {
        build: {
            'swift-build': sequenced(
                [build],
                {
                    technologies: ['swift'],
                    description: `Builds ${manifest.name} with swift build, in release under the release configuration, restoring its products from the cache where they are executables alone`,
                    help: { command: 'swift build --help', example: { args: ['--product', manifest.products[0]?.name ?? manifest.name] } },
                },
                {
                    cache: true,
                    inputs,
                    options: { outputs: written(bins.debug) },
                    outputs: released.map((_, index) => `{options.outputs.${index}}`),
                    configurations: { release: { runs: [[...build, '--configuration', 'release']], outputs: released } },
                    ...(manifest.products.some(({ name }) => shipped.some((entry) => Glob.match(Glob.make(entry), relative(root, join(bins.release, name))))) && { defaultConfiguration: 'release' }),
                },
            ),
        },
        check: { 'swift-build': { dependsOn: ['build--swift-build'], inputs, metadata: { technologies: ['swift'], description: `Type-checks ${manifest.name} with swift build`, help: { command: 'swift build --help', example: { args: ['--configuration', 'release'] } } } } },
        test: {
            ...(Array.isReadonlyArrayNonEmpty(suites) && {
                swift: sequenced(
                    [test],
                    {
                        technologies: ['swift'],
                        description: `Tests ${manifest.name} with swift test`,
                        help: { command: 'swift test --help', example: { args: ['--filter', Array.headNonEmpty(suites).name] } },
                    },
                    { cache: true, dependsOn: ['build--swift-build'], inputs },
                ),
            }),
        },
    };
    const executables = new Set(manifest.targets.filter(({ type }) => Schema.is(Executable)(type)).map(({ name }) => name));
    const products = new Map(manifest.products.flatMap(({ name, targets }) => targets.filter((owner) => executables.has(owner)).map((owner) => [owner, name] as const)));
    const scheme = Option.fromUndefinedOr(owners.get(local));
    const [compiler, home] = Option.match(scheme, { onNone: () => [manifest.name, root] as const, onSome: ({ name, root: at }) => [name, at] as const });
    const owned: Verbs = {
        ...(Option.isNone(scheme) && work),
        upgrade: {
            'swift-package': {
                executor: EXECUTORS.upgrade,
                inputs,
                options: { package: root },
                metadata: {
                    technologies: ['swift'],
                    description: `Moves the lower bound of each remote from: requirement of ${manifest.name} to the newest semver tag of its repository, prereleases included, published at or after the bound's tag, then rewrites Package.resolved with swift package update`,
                    help: { command: 'swift package update --help', example: { options: { dryRun: true } } },
                },
            },
        },
    };
    return [
        {
            module: manifest.name,
            name: compiler,
            at: home,
            own: owned,
            swept: [['swift', 'package', '--package-path', root, 'clean']],
            reset: [['swift', 'package', '--package-path', root, 'reset']],
            description: `Removes the build folder of ${manifest.name} with swift package clean, and under configuration cache removes the build folder whole, dependency checkouts and repositories included, with swift package reset`,
        },
        ...modules(manifest).map((module) => ({ module: module.name, name: module.name, at: join(root, module.path), own: Record.empty<string, Verbs[string]>(), swept: [], reset: [], description: undefined })),
    ].map(({ module, name, at, own, swept, reset, description }): Part => {
        const product = Option.fromUndefinedOr(products.get(module));
        const signing = Option.getOrUndefined(Option.zipWith(product, Record.get(entitled, module), (_, entitlements) => ({ entitlements })));
        const zipped = Option.zipWith(product, Record.get(plists, module), (held, plist) => ({ held, plist, folder: options.outputPath === undefined ? bins.release : join(options.outputPath, held) }));
        const tools: Verbs = {
            ...own,
            ...Option.getOrUndefined(
                Option.map(product, (held) => ({
                    install: {
                        'swift-package': {
                            executor: EXECUTORS.install,
                            inputs,
                            options: { package: root, product: held, ...signing },
                            metadata: { technologies: ['swift'], description: `Builds ${held} in release with swift build, signs it, and replaces it in ~/.local/bin`, help: { command: 'swift build --help', example: { args: ['--jobs', '4'] } } },
                        },
                    },
                })),
            ),
            ...Option.getOrUndefined(
                Option.map(zipped, ({ held, plist, folder }) => ({
                    pack: {
                        ditto: {
                            executor: EXECUTORS.package,
                            dependsOn: Record.keys(own['build'] ?? {}).map((tool) => `build--${tool}`),
                            inputs: pruneExclusions([join('{workspaceRoot}', plist), ...inputs]),
                            options: { products: [{ package: root, product: held, folder, bin: bins.release, ...signing }] },
                            outputs: [join('{workspaceRoot}', folder, `${held}.zip`)],
                            metadata: { technologies: ['swift'], description: `Signs the release build of ${held} and zips it with ditto for a GitHub release`, help: { command: 'man ditto', example: { args: ['--norsrc'] } } },
                        },
                    },
                    attach: { gh: ATTACH },
                })),
            ),
        };
        return {
            root: at,
            name,
            file,
            technologies: ['swift'],
            tools: {
                ...tools,
                ...((swept.length > 0 || Option.isSome(zipped)) && {
                    clean: {
                        'swift-package': {
                            options: { commands: swept, cwd: '.' },
                            ...(reset.length > 0 && { configurations: { cache: { commands: reset } } }),
                            metadata: { technologies: ['swift'], ...(description !== undefined && { description }), help: { command: 'swift package clean --help', example: {} } },
                        },
                    },
                }),
            },
            ...Option.getOrUndefined(Option.map(zipped, ({ plist }) => ({ release: { version: { versionActions: `${PLUGIN}/release/version-actions`, versionActionsOptions: { manifest: relative(at, plist) } } } }))),
        };
    });
};

const packageEdges = (local: Package, described: ReadonlyMap<string, Package>, owners: ReadonlyMap<Package, Part>): readonly RawProjectGraphDependency[] => {
    const { file, manifest, declared } = local;
    const root = (held: Package) => owners.get(held)?.root ?? held.root;
    const project = (held: Package) => {
        const paths = new Map(modules(held.manifest).map(({ name, path }) => [name, join(held.root, path)] as const));
        return (module: string) => paths.get(module) ?? root(held);
    };
    const own = project(local);
    const linked = locals(declared, described);
    const productLinks = productsOf(declared, linked);
    return Array.dedupeWith(
        [
            ...linked.map(({ held }): RawProjectGraphDependency => ({ source: root(local), target: root(held), type: DependencyType.static, sourceFile: file })),
            ...manifest.targets.flatMap((module) => [...module.target_dependencies.map(own), ...productLinks(module).flatMap(({ held, product }) => product.targets.map(project(held)))].map((target): RawProjectGraphDependency => ({ source: own(module.name), target, type: DependencyType.implicit }))),
        ],
        (left, right) => left.source === right.source && left.target === right.target,
    );
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Declared, Described, ENTITLEMENTS, INFO, MANIFEST, PACKAGED, type Package, packageEdges, packageParts, pruneExclusions, RESOLVED, Shipped, sources, swift, Tests };
