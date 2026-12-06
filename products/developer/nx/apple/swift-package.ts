import { dirname, isAbsolute, join, relative, resolve } from 'node:path';
import { DependencyType, escapeGlob, type TargetConfiguration } from '@nx/devkit';
import { globWithWorkspaceContext } from '@nx/devkit/internal';
import type { Workspace } from '@rasm/nx/inference';
import { spawn } from '@rasm/nx/runtime';
import { Array, Config, Effect, FileSystem, Glob, Graph, Option, Result, Schema, SemVer } from 'effect';
import { ancestorDirectories } from 'nx/src/utils/registry-config/utils';
import which from 'which';
import type { Container } from '#/xcode-project';

// --- [MODELS] --------------------------------------------------------------------------

const Strings = Schema.Array(Schema.String).pipe(Schema.withDecodingDefaultKey(Effect.succeed([])));
const PackageFiles = Schema.fromJsonString(Schema.Struct({ files: Strings }));
const Payload = <S extends Schema.Top>(value: S) => Schema.optionalKey(Schema.Struct({ value }).pipe(Schema.encodeKeys({ value: '_0' })));
const Setting = Schema.Struct({ tool: Schema.String, condition: Schema.optionalKey(Schema.Struct({ config: Schema.optionalKey(Schema.String), platformNames: Strings })), kind: Schema.Struct({ define: Payload(Schema.String), headerSearchPath: Payload(Schema.String), unsafeFlags: Payload(Strings) }) });
const Compiled = { publicHeadersPath: Schema.optionalKey(Schema.String), settings: Schema.Array(Setting) };
const SwiftPackage = Schema.Struct({
    described: Schema.Struct({
        name: Schema.String,
        dependencies: Schema.Array(Schema.Struct({ url: Schema.optionalKey(Schema.String), requirement: Schema.optionalKey(Schema.Struct({ range: Schema.Struct({ lower_bound: Schema.SemVerFromString, upper_bound: Schema.SemVerFromString }).pipe(Schema.Array, Schema.optionalKey) })) })),
        targets: Schema.Array(Schema.Struct({ name: Schema.String, type: Schema.String, module_type: Schema.String, path: Schema.String, sources: Strings, target_dependencies: Strings, product_dependencies: Strings, resources: Schema.Unknown.pipe(Schema.Array, Schema.optionalKey) })),
        products: Schema.Array(Schema.Struct({ name: Schema.String, targets: Schema.Array(Schema.String), type: Schema.Record(Schema.String, Schema.Unknown) })),
    }).pipe(Schema.fromJsonString),
    dumped: Schema.Struct({
        dependencies: Schema.Array(Schema.Struct({ fileSystem: Schema.Struct({ identity: Schema.String, path: Schema.String, nameForTargetDependencyResolutionOnly: Schema.optionalKey(Schema.String) }).pipe(Schema.Array, Schema.optionalKey) })),
        targets: Schema.Array(Schema.Struct({ name: Schema.String, exclude: Strings, ...Compiled, dependencies: Schema.Array(Schema.Struct({ product: Schema.optionalKey(Schema.TupleWithRest(Schema.Tuple([Schema.String, Schema.NullOr(Schema.String)]), [Schema.Unknown])) })) })),
    }).pipe(Schema.fromJsonString),
    debug: Schema.String,
    release: Schema.String,
});

// --- [OPERATIONS] ----------------------------------------------------------------------

const workspacePath = (at: string) => join('{workspaceRoot}', escapeGlob(at));

const describe = (file: string, { described, dumped, ...bins }: typeof SwiftPackage.Type, published: readonly string[], bundled: readonly string[], builder: Container | undefined) => {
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

const findProductTargets = ({ products, targets }: ReturnType<typeof describe>, names: readonly string[]) => targets.filter(({ name }) => products.some((product) => names.includes(product.name) && product.targets.includes(name)));

const relate = (workspaceRoot: string, packages: readonly ReturnType<typeof describe>[]) => {
    const placed = new Map(packages.map((local) => [resolve(workspaceRoot, local.folder), local] as const));
    const links = packages.flatMap((local) => {
        const held = local.locals.flatMap(({ key, path }) => Array.fromNullishOr(placed.get(path)).map((owner) => ({ key, owner })));
        const uses = local.targets.flatMap((from) => from.uses.map((use) => ({ from, ...use })));
        const used = Array.cartesian(uses, held).filter(([{ owner }, { key }]) => owner === null || owner.toLowerCase() === key);
        return [
            ...held.map(({ owner: to }) => ({ from: local, to, type: DependencyType.static as const, sourceFile: local.file })),
            ...local.targets.flatMap((from) => local.targets.filter(({ name }) => from.target_dependencies.includes(name)).map((to) => ({ from, to, type: DependencyType.implicit as const }))),
            ...used.flatMap(([{ from, used: product }, { owner }]) => findProductTargets(owner, [product]).map((to) => ({ from, to, type: DependencyType.implicit as const }))),
        ];
    });
    const nodes = [...packages, ...packages.flatMap(({ targets }) => targets)];
    const graph = Graph.fromSnapshot({ type: 'directed', nodes: nodes.map((data, index) => ({ index, data })), edges: links.map(({ from, to }, index) => ({ index, source: nodes.indexOf(from), target: nodes.indexOf(to), data: undefined })) });
    const edges = links.map(({ from, to, ...edge }) => ({ ...edge, source: from.root, target: to.root }));
    const reach = (start: readonly (typeof nodes)[number][]) => [...graph.pipe(Graph.dfs({ start: start.map((node) => nodes.indexOf(node)) }), Graph.values)];
    return {
        packageAt: (at: string) => Array.fromNullishOr(placed.get(resolve(workspaceRoot, at))),
        edges: Array.dedupeWith(edges, (left, right) => left.source === right.source && left.target === right.target),
        members: (local: (typeof packages)[number], products?: readonly string[]) => reach([local, ...(products === undefined ? local.targets : findProductTargets(local, products))]),
        reach,
    };
};

const packageParts = ({ file, folder, name, root, title, built, products, published, targets, requirements, ...bins }: ReturnType<typeof describe>, read: readonly string[], reach: ReturnType<typeof relate>['reach'], outputPath: string | undefined) => {
    const inputs = [...read, join(workspacePath(folder), 'Package.resolved')];
    const whole = Array.isReadonlyArrayNonEmpty(products) && products.every(({ type }) => 'executable' in type) && targets.every(({ resources = [] }) => resources.length === 0);
    const listOutputs = (bin: string) => (whole ? products.map((product) => workspacePath(join(bin, product.name))) : []);
    const suite = targets.find(({ type }) => type === 'test');
    const pinned = ['--package-path', folder, '--force-resolved-versions', '--disable-index-store'];
    const build = ['swift', 'build', ...pinned];
    const release = [...build, '--configuration', 'release'];
    const work: Record<string, TargetConfiguration> = {
        'build--swift-build': {
            executor: 'run',
            cache: true,
            inputs,
            options: { runs: [build], outputs: listOutputs(bins.debug) },
            configurations: { release: { runs: [release], outputs: listOutputs(bins.release) } },
            ...(products.some((product) => published.some((entry) => Glob.match(Glob.make(entry), relative(folder, join(bins.release, product.name))))) && { defaultConfiguration: 'release' }),
            metadata: {
                description: `Builds ${title}, caching its products where every one is an executable and no target holds resources`,
                help: { command: 'swift build --help', example: { args: ['--product', products[0]?.name ?? title] } },
            },
        },
        'check--swift-build': { executor: 'nx:noop', dependsOn: ['build--swift-build'], inputs, metadata: { help: { command: 'swift build --help', example: { args: ['--configuration', 'release'] } } } },
        ...(suite !== undefined && {
            'test--swift': {
                executor: 'run',
                cache: true,
                dependsOn: ['build--swift-build'],
                inputs,
                options: { runs: [['swift', 'test', ...pinned]] },
                metadata: { help: { command: 'swift test --help', example: { args: ['--filter', suite.name] } } },
            },
        }),
    };
    const rows: Record<string, TargetConfiguration> = {
        ...(!built && work),
        'upgrade--swift-package': { inputs: ['...', ...inputs], options: { packages: ['...', folder], requirements: ['...', ...requirements] }, metadata: { help: { command: 'swift package update --help', example: { options: { dryRun: true } } } } },
        'clean--swift-package': {
            options: { commands: ['...', ['swift', 'package', '--package-path', folder, 'clean']], cwd: '.' },
            configurations: { cache: { commands: ['...', ['swift', 'package', '--package-path', folder, 'reset']] } },
            metadata: {
                description: `Removes the build artifacts of ${title}, and under configuration cache its whole build folder, dependency checkouts included`,
                help: { command: 'swift package clean --help', example: {} },
            },
        },
    };
    const tidy = (target: (typeof targets)[number]) => {
        const reached = reach([target]);
        const lint = (...options: readonly string[]) => ({ runs: [['clang-tidy', '--experimental-custom-checks', '--checks=custom-*', '--quiet', ...options, ...target.sources.map((source) => join(target.at, source)), '--', ...reached.flatMap((node) => ('headers' in node ? node.headers : [])), ...target.flags]] });
        return {
            'check--clang-tidy': { executor: 'run', cache: true, inputs: [...bins.inputs, ...reached.flatMap((node) => node.inputs), ...ancestorDirectories(target.at).map((at) => workspacePath(join(at, '.clang-tidy'))), { runtime: 'clang-tidy --version' }], options: lint() },
            'fix--clang-tidy': { executor: 'run', options: lint('--fix', '--warnings-as-errors=-*') },
        };
    };
    const modules = targets.filter((target) => target.type !== 'test' && target.name !== title).map((target) => ({ name: target.name, root: target.at, target, rows: {} }));
    return [{ name, root, target: targets.find((target) => target.name === title), rows }, ...modules].map(({ target, ...part }) => {
        const [product, plist, entitlements = []] = [target?.product, target?.plist, target?.entitlements];
        const held = { file, name: part.name, root: part.root, technology: 'swift' };
        const own = { ...part.rows, ...(target !== undefined && target.headers.length > 0 && tidy(target)) };
        if (product === undefined) {
            return { ...held, manifest: undefined, targets: own };
        }
        const signed = { run: [...release, '--product', product], sign: ['codesign', '--force', '--options', 'runtime', ...entitlements.flatMap((at) => ['--entitlements', at])] };
        const installed = { ...own, 'install--swift-package': { inputs, options: { ...signed, product }, metadata: { help: { command: 'swift build --help', example: { args: ['--jobs', '4'] } } } } };
        if (plist === undefined) {
            return { ...held, manifest: undefined, targets: installed };
        }
        const output = outputPath === undefined ? bins.release : join(outputPath, product);
        const pack: TargetConfiguration = {
            executor: 'package',
            dependsOn: ['...', ...(part.root === root && !built ? ['build--swift-build'] : [])],
            inputs: ['...', workspacePath(plist), ...inputs],
            options: { products: ['...', { ...signed, executable: join(bins.release, product), folder: output }] },
            outputs: ['...', join('{workspaceRoot}', outputPath === undefined ? escapeGlob(output) : output, `${product}.zip`)],
            metadata: { help: { command: 'man ditto', example: { args: ['--norsrc'] } } },
        };
        return { ...held, manifest: relative(part.root, plist), targets: { 'clean--swift-package': {}, ...installed, 'pack--ditto': pack } };
    });
};

const swiftPackages = Effect.fnUntraced(function* ({ workspaceRoot, options: { outputPath }, forEach, memoize }: Workspace, manifests: readonly string[], developer: Option.Option<string>, containers: readonly Container[]) {
    const toolchain = Option.all([developer, Option.fromNullOr(yield* Effect.promise(() => which('swift', { nothrow: true })))]);
    const [fs, toolchains, bundled] = yield* Effect.all([FileSystem.FileSystem, Config.option(Config.String('TOOLCHAINS')), Effect.promise(() => globWithWorkspaceContext(workspaceRoot, ['**/{Info.plist,*.entitlements}']))]);
    yield* Effect.when(Effect.logWarning(`no project from ${manifests.join(', ')}: no Swift toolchain`), Effect.succeed(Option.isNone(toolchain) && manifests.length > 0));
    const installed = Option.match(toolchain, { onNone: () => [], onSome: ([path, swift]) => [join(path, '..', 'version.plist'), swift] });
    const read = Effect.fnUntraced(function* (file: string) {
        const folder = dirname(file);
        const swift = (command: string, ...argv: readonly string[]) => spawn(['swift', command, '--package-path', folder, '--experimental-skip-acquiring-lock', ...argv], { cwd: workspaceRoot });
        const bin = (...argv: readonly string[]) => Effect.map(swift('build', ...argv, '--show-bin-path'), (at) => relative(workspaceRoot, at.trim()));
        const fresh = Effect.all({ described: swift('package', 'describe', '--type', 'json'), dumped: swift('package', 'dump-package'), debug: bin(), release: bin('--configuration', 'release') }, { concurrency: 'unbounded', mode: 'result' }).pipe(
            Effect.flatMap((results) => Effect.fromResult(Result.all(results))),
            Effect.map((printed) => ({ ...printed, sources: [file, join(folder, 'Package@swift-*.swift')], installed })),
        );
        const printed = yield* memoize(file, fresh, () => Effect.succeed([...installed, ...Option.toArray(toolchains)])).pipe(Effect.flatMap(Schema.decodeEffect(SwiftPackage)));
        const published = fs.readFileString(join(workspaceRoot, folder, 'package.json')).pipe(Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeed('{}')));
        const { files } = yield* Effect.flatMap(published, Schema.decodeEffect(PackageFiles));
        const builder = containers.findLast(({ packages: built }) => built.includes(resolve(workspaceRoot, folder)));
        return describe(file, printed, files, bundled, builder);
    });
    const packages = (yield* forEach(Option.isSome(toolchain) ? manifests : [], read)).map(([, local]) => local);
    const folders = packages.flatMap(({ file, targets }) => targets.map(({ at }) => ({ file, at })));
    const nested = Array.cartesian(folders, manifests).filter(([{ file, at }, inner]) => inner !== file && ancestorDirectories(inner).includes(at));
    yield* Effect.forEach(nested, ([{ file }, inner]) => Effect.logWarning(`${inner}: compiled into a target of ${file}, exclude or move it`), { discard: true });
    const related = relate(workspaceRoot, packages);
    const parts = packages.flatMap((local) => {
        const packageInputs = related.members(local).flatMap(({ inputs }) => inputs);
        return packageParts(local, packageInputs, related.reach, outputPath);
    });
    return { ...related, parts };
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { swiftPackages };
