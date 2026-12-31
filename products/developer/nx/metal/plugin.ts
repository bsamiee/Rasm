import { posix } from 'node:path';
import { escapeGlob } from '@nx/devkit';
import { quoteShellArg } from '@nx/devkit/internal';
import { Includes } from '@rasm/compilation/includes';
import { MetalCompiler } from '@rasm/compilation/metal/compiler';
import { SwiftPackage } from '@rasm/nx-swift/swift-package';
import { Plugin } from '@rasm/nx/plugin';
import { Traversal } from '@rasm/nx/traversal';
import { NxWorkspace } from '@rasm/nx/workspace';
import { Array, Effect, Order, Record, Schema, Struct } from 'effect';

// --- [VALUES] --------------------------------------------------------------------------

const BUILD_PLUGIN = 'MetalShaderPlugin';
const CONFIGURATIONS = '**/metal.cfg';

// --- [TYPES] ---------------------------------------------------------------------------

const Options = Schema.Struct({
    ...Struct.Record(['includes', 'headerRoots'], NxWorkspace.listOf(Schema.NonEmptyString)),
    manifests: Schema.Array(Schema.NonEmptyString).pipe(Schema.withDecodingDefaultKey(Effect.succeed(['**/Package.swift']))),
    checks: Schema.Array(Schema.NonEmptyString),
    cmakePreset: Schema.optionalKey(Schema.NonEmptyString),
    textures: Schema.optionalKey(Schema.NonEmptyString),
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const plugin = Plugin({
    module: import.meta.url,
    glob: CONFIGURATIONS,
    options: Options,
    technology: 'metal',
    nodes: Effect.fnUntraced(function* (_missed, context) {
        const { options, workspaceRoot, glob, executor, targetName } = context;
        const { includes, textures } = options;
        const inputs = (folder: string) => posix.join(escapeGlob(folder), '**', `*{.metal,${[...Includes.headers].join(',')}}`);
        const [manifestGlobs, shaderGlobs, configurations] = yield* Effect.all([glob(options.manifests), glob(options.checks), glob([CONFIGURATIONS])], { concurrency: 'unbounded' });
        const reader = yield* SwiftPackage.open(context, manifestGlobs.flat());
        const packages = yield* Effect.forEach(reader.manifests, reader.read, { concurrency: 'unbounded' });
        const modules = packages.map((manifest) => {
            const targets = new Map(
                manifest.targets.map((target) => {
                    const folder = posix.join(target.path, 'Metal');
                    const files = target.files.filter((file) => file.startsWith(`${folder}/`));
                    const metal = files.some((file) => ['.h', '.hxx', '.metal'].includes(posix.extname(file))) ? [folder] : [];
                    return [target.name, { ...target, folder: manifest.folder, manifest: manifest.inputs, metal, responses: files.filter((file) => posix.extname(file) === '.cfg') }] as const;
                }),
            );
            const targetsNamed = (names: readonly string[]) => Array.flatMapNullishOr(names, (name) => targets.get(name));
            const products = new Map(manifest.products.map((product) => [product.name, targetsNamed(product.targets)] as const));
            return { ...Struct.pick(manifest, ['folder', 'localDependencies']), targets, targetsNamed, products };
        });
        const { providers } = SwiftPackage.link(workspaceRoot, modules);
        const dependencies = new Map(
            modules.values().flatMap((local) => {
                const { targets, targetsNamed } = local;
                return targets.values().map((target) => {
                    const linkedTargets = target.productDependencies.flatMap(({ used, owner }) => providers(local, owner).flatMap(({ products }) => products.get(used) ?? []));
                    return [target, [...targetsNamed(target.targetDependencies), ...linkedTargets]] as const;
                });
            }),
        );
        const targets = [...dependencies.keys()];
        const direct = (target: (typeof targets)[number]) => dependencies.get(target) ?? [];
        const isNative = ({ headerRoot }: (typeof targets)[number]) => headerRoot !== undefined;
        const { reachable, topo } = Traversal(
            targets,
            targets.flatMap((from) => direct(from).map((to) => [from, to] as const)),
        );
        const dependencyOrder = topo().toReversed();
        const [workspaceConfiguration = '', ...packageConfigurations] = Array.sortWith(configurations.flat(), ({ length }) => length, Order.Number);
        const tools = targets.filter(({ name, type }) => type === 'plugin' && name === BUILD_PLUGIN);
        const libraries = targets
            .filter(({ targetDependencies, productDependencies }) => [...targetDependencies, ...productDependencies.map(Struct.get('used'))].includes(BUILD_PLUGIN))
            .map((entry) => {
                const members = new Set(reachable([entry], 'outgoing', true));
                const linked = dependencyOrder.filter((target) => members.has(target));
                const inherited = new Set(linked.flatMap((target) => (target.compilationConditions.includes('METAL_SHADER_LIBRARY') ? direct(target) : [])).filter(isNative));
                const owned = direct(entry).filter((dep) => isNative(dep) && !inherited.has(dep));
                const nativeTargets = Traversal.from([...owned, ...inherited], direct).filter(isNative);
                const headerRoots = nativeTargets.filter(({ path }) => !includes.some((root) => NxWorkspace.isContained(posix.relative(root, path)))).flatMap(({ headerRoot }) => Array.fromNullishOr(headerRoot));
                const searchFolders = Array.dedupe([...entry.metal, ...headerRoots, ...linked.flatMap(Struct.get('metal')), ...nativeTargets.flatMap(Struct.get('headerSearchPaths')), ...includes]);
                return {
                    name: entry.name,
                    root: entry.path,
                    policy: [entry, ...tools].map(({ folder }) => posix.join(folder, '.config/metal.cfg')).find((file) => packageConfigurations.includes(file)) ?? workspaceConfiguration,
                    units: Array.dedupe([...entry.shaders, ...owned.flatMap(Struct.get('shaders'))]).toSorted(),
                    includes: searchFolders,
                    pkgConfig: Array.dedupe(nativeTargets.flatMap(Struct.get('pkgConfig'))),
                    options: [...Array.dedupe(nativeTargets.flatMap(Struct.get('preprocessorDefinitions'))), ...entry.responses.map((file) => `@${file}`)],
                    manifests: Array.dedupe([...[entry, ...linked].flatMap(Struct.get('manifest')), ...entry.responses.map((file) => NxWorkspace.fileset(file))]),
                    headers: searchFolders.map(inputs),
                };
            });
        const listed = Array.dedupe(shaderGlobs.flat()).toSorted();
        const unowned = Array.difference(listed, libraries.flatMap(Struct.get('units')));
        const native = Array.difference(
            listed,
            libraries.flatMap(({ root, units }) => units.filter((unit) => NxWorkspace.isContained(posix.relative(root, unit)))),
        );
        const preset = native.length > 0 ? options.cmakePreset : undefined;
        const roots = Array.dedupe([...includes, ...options.headerRoots]);
        const local = Array.dedupe(native.map(posix.dirname)).filter((folder) => !roots.some((root) => NxWorkspace.isContained(posix.relative(root, folder))));
        const loose = { name: undefined, root: undefined, policy: workspaceConfiguration, units: unowned, includes, pkgConfig: [], options: [], manifests: [], headers: [...roots, ...local].map(inputs) };
        const groups = [...libraries.filter(({ units }) => units.length > 0), ...(unowned.length > 0 || preset !== undefined ? [loose] : [])];
        return (configFile: string) => {
            const folder = NxWorkspace.normalizeRoot(posix.dirname(configFile));
            const ownerRoot = folder === '.config' ? '.' : folder;
            const projects = Record.map(
                Array.groupBy(
                    groups.filter(({ policy }) => policy === configFile),
                    ({ root = ownerRoot }) => root,
                ),
                (members, root) => {
                    const name = members.find((group) => group.name !== undefined)?.name;
                    const cmake = root === ownerRoot && configFile === workspaceConfiguration && preset !== undefined ? { tree: ownerRoot, preset, units: native } : undefined;
                    const sources = Array.dedupe([configFile, ...members.flatMap(Struct.get('units')), ...(cmake?.units ?? [])]);
                    return {
                        ...(name !== undefined && { name }),
                        targets: [
                            {
                                verb: 'check',
                                merge: true,
                                technology: 'metal',
                                platforms: SwiftPackage.platforms,
                                target: {
                                    executor: executor('analyze'),
                                    weight: context.parallel,
                                    ...(cmake !== undefined && { dependsOn: [{ target: targetName('configure'), configuration: cmake.preset }] }),
                                    cache: false,
                                    inputs: [
                                        { runtime: 'xcrun --sdk macosx --show-sdk-build-version && xcrun --sdk macosx metal --version | head -n 1' },
                                        ...MetalCompiler.environment.map((env) => ({ env })),
                                        ...Array.fromNullishOr(textures).map((source) => NxWorkspace.fileset(source, '**/*')),
                                        ...Array.dedupe(members.flatMap(Struct.get('pkgConfig')))
                                            .map(quoteShellArg)
                                            .map((library) => ({ runtime: `pkg-config --modversion ${library} && pkg-config --cflags ${library}` })),
                                        ...sources.map((file) => NxWorkspace.fileset(file)),
                                        ...(cmake === undefined ? [] : [NxWorkspace.fileset(ownerRoot, '**/{CMakeLists.txt,*.cmake,CMake*Presets.json,vcpkg*.json}')]),
                                        ...members.flatMap(Struct.get('manifests')),
                                        ...members
                                            .flatMap(Struct.get('headers'))
                                            .filter(NxWorkspace.isWorkspacePath)
                                            .map((pattern) => posix.join('{workspaceRoot}', pattern)),
                                    ],
                                    options: { config: configFile, ...(textures !== undefined && { textures }), groups: members.filter(({ units }) => units.length > 0).map(Struct.pick(['units', 'includes', 'pkgConfig', 'options'])), ...(cmake !== undefined && { cmake }) },
                                    metadata: { description: 'Runs Metal static analysis and checks LLVM AIR for recursion and oversized values passed to or returned from out-of-line calls' },
                                },
                            },
                        ],
                    };
                },
            );
            return {
                projects,
                warnings: reader.warnings,
                sources: [escapeGlob(configFile), ...reader.sources],
                listings: [CONFIGURATIONS, ...options.manifests, ...options.checks, ...packages.flatMap(Struct.get('listings'))],
                installed: [...reader.installed, ...targets.flatMap(Struct.get('installed'))],
                environment: [...Includes.environment, ...reader.environment],
                executables: reader.executables,
            };
        };
    }),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default plugin;
