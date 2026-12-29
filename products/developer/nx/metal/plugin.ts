import { extname, posix } from 'node:path';
import { escapeGlob } from '@nx/devkit';
import { quoteShellArg } from '@nx/devkit/internal';
import { Includes } from '@rasm/compilation/includes';
import { MetalCompiler } from '@rasm/compilation/metal/compiler';
import { SwiftPackage } from '@rasm/nx-swift/swift-package';
import { Plugin } from '@rasm/nx/plugin';
import { Traversal } from '@rasm/nx/traversal';
import { NxWorkspace } from '@rasm/nx/workspace';
import { Array, Effect, Record, Schema, Struct } from 'effect';

// --- [VALUES] --------------------------------------------------------------------------

const INPUTS = '*.{metal,h,hh,hpp,hxx,h++,hp,H,def,inc,inl,ipp,tpp}';

// --- [TYPES] ---------------------------------------------------------------------------

const Options = Schema.Struct({
    ...Struct.Record(['includes', 'headers'], NxWorkspace.listOf(Schema.NonEmptyString)),
    manifests: Schema.Array(Schema.NonEmptyString).pipe(Schema.withDecodingDefaultKey(Effect.succeed(['**/Package.swift']))),
    checks: Schema.Array(Schema.NonEmptyString),
    cmakePreset: Schema.optionalKey(Schema.NonEmptyString),
    textures: Schema.optionalKey(Schema.NonEmptyString),
});

// --- [ENTRY_POINTS] --------------------------------------------------------------------

const plugin = Plugin({
    module: import.meta.url,
    glob: '**/metal.cfg',
    options: Options,
    technology: 'metal',
    nodes: Effect.fnUntraced(function* (_missed, context) {
        const { options, workspaceRoot, glob, executor, targetName } = context;
        const { includes, textures } = options;
        const [manifestGlobs, shaderGlobs, [metalFiles = []]] = yield* Effect.all([glob(options.manifests), glob(options.checks), glob(['**/Metal/**/*'])], { concurrency: 'unbounded' });
        const manifests = manifestGlobs.flat();
        const reader = yield* SwiftPackage.open(context, manifests);
        const packages = yield* Effect.forEach(reader.manifests, reader.read, { concurrency: 'unbounded' });
        const modules = packages.map((manifest) => {
            const targets = new Map(
                manifest.targets.map((target) => {
                    const folder = posix.join(target.path, 'Metal');
                    const local = metalFiles.filter((file) => file.startsWith(`${folder}/`));
                    return [target.name, { ...target, manifest: manifest.inputs, metal: local.length > 0 ? [folder] : [], local }] as const;
                }),
            );
            const targetsNamed = (names: readonly string[]) => names.flatMap((name) => Array.fromNullishOr(targets.get(name)));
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
        const nativeModules = targets.filter((target) => isNative(target) && target.hasShaders);
        const kernels = new Map(Array.zip(nativeModules, yield* glob(nativeModules.map(({ path }) => posix.join(escapeGlob(path), '**/*.metal')))));
        const entries = targets.filter(({ targetDependencies, productDependencies }) => [...targetDependencies, ...productDependencies.map(Struct.get('used'))].includes('MetalShaderPlugin'));
        const libraries = entries.map((entry) => {
            const reachable = Traversal.from([entry], direct);
            const imported = reachable.filter((dep) => dep !== entry && dep.moduleType === 'SwiftTarget' && (dep.metal.length > 0 || (entries.includes(dep) && direct(dep).some((module) => kernels.has(module)))));
            const inherited = new Set(imported.flatMap(direct).filter(isNative));
            const directNative = direct(entry).filter((dep) => isNative(dep) && !inherited.has(dep));
            const nativeTargets = [entry, ...Traversal.from([...directNative, ...inherited], direct)].filter(isNative);
            const declaredShaders = entry.sources.filter((file) => extname(file) === '.metal').map((file) => posix.join(entry.path, file));
            const foundShaders = [...entry.local.filter((file) => extname(file) === '.metal'), ...directNative.flatMap((module) => kernels.get(module) ?? [])];
            const headerRoots = nativeTargets.filter(({ hasCMakeLists }) => !hasCMakeLists).flatMap(({ headerRoot }) => Array.fromNullishOr(headerRoot));
            const ownFolders = [...entry.metal, ...declaredShaders.map(posix.dirname), ...headerRoots, ...imported.flatMap(Struct.get('metal'))];
            const searchFolders = Array.dedupe([...ownFolders, ...nativeTargets.flatMap(Struct.get('searchPaths')), ...(nativeTargets.length > 0 ? includes : [])]);
            return {
                name: entry.name,
                root: entry.path,
                units: Array.dedupe([...foundShaders, ...declaredShaders]).toSorted(),
                includes: searchFolders,
                pkgConfig: Array.dedupe(reachable.flatMap(Struct.get('pkgConfig'))),
                options: Array.dedupe(nativeTargets.flatMap(({ compilerFlags }) => compilerFlags.cxx.filter((flag) => flag.startsWith('-D')))),
                manifests: Array.dedupe(reachable.flatMap(Struct.get('manifest'))),
                headers: searchFolders.map((folder) => posix.join(escapeGlob(folder), '**', INPUTS)),
            };
        });
        const empty = libraries.filter(({ units }) => units.length === 0).map(({ name }) => `${name}: applies MetalShaderPlugin and holds no shader to check`);
        const listed = Array.dedupe(shaderGlobs.flat()).toSorted();
        const unowned = Array.difference(listed, libraries.flatMap(Struct.get('units')));
        const native = Array.difference(
            listed,
            libraries.flatMap(({ root, units }) => units.filter((unit) => NxWorkspace.isContained(posix.relative(root, unit)))),
        );
        const preset = native.length > 0 ? options.cmakePreset : undefined;
        const loose = { name: undefined, root: undefined, units: unowned, includes, pkgConfig: [], options: [], manifests: [], headers: [...options.headers, ...unowned.map((unit) => posix.join(escapeGlob(posix.dirname(unit)), '**', INPUTS))] };
        const groups = [...libraries.filter(({ units }) => units.length > 0), ...(unowned.length > 0 || preset !== undefined ? [loose] : [])];
        return (configFile: string) => {
            const folder = NxWorkspace.normalizeRoot(posix.dirname(configFile));
            const ownerRoot = folder === '.config' ? '.' : folder;
            const projects = Record.map(
                Array.groupBy(groups, ({ root = ownerRoot }) => root),
                (members, root) => {
                    const name = members.find((group) => group.name !== undefined)?.name;
                    const cmake = root === ownerRoot && preset !== undefined ? { tree: ownerRoot, preset, units: native } : undefined;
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
                                        ...Array.fromNullishOr(textures).map((source) => NxWorkspace.fileset(source, '*')),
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
                                    metadata: { description: 'Runs Metal static analysis and checks LLVM AIR for recursion, instruction limits and oversized values passed to or returned from out-of-line calls' },
                                },
                            },
                        ],
                    };
                },
            );
            return {
                projects,
                warnings: [...reader.warnings, ...empty],
                sources: [escapeGlob(configFile), ...reader.sources],
                listings: [...options.manifests, ...options.checks, ...packages.flatMap(Struct.get('listings'))],
                installed: [...reader.installed, ...targets.flatMap(Struct.get('installed'))],
                environment: [...Includes.environment, ...reader.environment],
                executables: reader.executables,
            };
        };
    }),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default plugin;
