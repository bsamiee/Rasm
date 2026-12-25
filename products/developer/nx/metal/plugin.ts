import { existsSync, globSync, realpathSync, statSync } from 'node:fs';
import { extname, join, posix, relative, resolve } from 'node:path';
import { escapeGlob } from '@nx/devkit';
import { quoteShellArg } from '@nx/devkit/internal';
import { SwiftPackage } from '@rasm/nx-swift/swift-package';
import { Plugin } from '@rasm/nx/plugin';
import { Traversal } from '@rasm/nx/traversal';
import { NxWorkspace } from '@rasm/nx/workspace';
import { Array, Effect, Option, Record, Schema, Struct } from 'effect';

// --- [VALUES] --------------------------------------------------------------------------

const HEADERS = '*.{h,hh,hpp,hxx,h++,hp,H,def,inc,inl,ipp,tpp}';
const INCLUDE_ENVIRONMENT = ['CPATH', 'CPLUS_INCLUDE_PATH'] as const;

// --- [TYPES] ---------------------------------------------------------------------------

const Options = Schema.Struct({ ...Struct.Record(['includes', 'headers'] as const, NxWorkspace.listOf(Schema.NonEmptyString)), manifests: Schema.Array(Schema.NonEmptyString).pipe(Schema.withDecodingDefaultKey(Effect.succeed(['**/Package.swift']))), checks: Schema.Array(Schema.NonEmptyString) });

// --- [ENTRY_POINTS] --------------------------------------------------------------------

const plugin = Plugin({
    module: import.meta.url,
    glob: '**/metal.cfg',
    options: Options,
    technology: 'metal',
    nodes: Effect.fnUntraced(function* (_missed, context) {
        const { options, workspaceRoot, glob, executor } = context;
        const { includes } = options;
        const [manifestGlobs, shaderGlobs] = yield* Effect.all([glob(options.manifests), glob(options.checks)], { concurrency: 'unbounded' });
        const manifests = manifestGlobs.flat();
        const reader = yield* SwiftPackage.open(context, manifests);
        const packages = yield* Effect.forEach(reader.manifests, reader.read, { concurrency: 'unbounded' });
        const byRoot = new Map(
            packages.map(({ file, folder, localDependencies, ...manifest }) => {
                const targets = new Map(manifest.targets.map((target) => [target.name, { ...target, file, metal: posix.join(target.path, 'Metal') }] as const));
                const targetsNamed = (names: readonly string[]) => names.flatMap((name) => Array.fromNullishOr(targets.get(name)));
                const products = new Map(manifest.products.map((product) => [product.name, targetsNamed(product.targets)] as const));
                return [resolve(workspaceRoot, folder), { targets, targetsNamed, products, locals: localDependencies }] as const;
            }),
        );
        const dependencies = new Map(
            byRoot.values().flatMap(({ targets, targetsNamed, locals }) => {
                const imports = locals.flatMap(({ key, path }) => Array.fromNullishOr(byRoot.get(path)).map(({ products }) => ({ key, products })));
                return targets.values().map((target) => {
                    const linkedTargets = target.productDependencies.flatMap(({ used, owner }) => imports.flatMap(({ key, products }) => (owner === null || owner.toLowerCase() === key ? (products.get(used) ?? []) : [])));
                    return [target, [...targetsNamed(target.targetDependencies), ...linkedTargets]] as const;
                });
            }),
        );
        const targets = [...dependencies.keys()];
        const direct = (target: (typeof targets)[number]) => dependencies.get(target) ?? [];
        const isNative = ({ headerRoot }: (typeof targets)[number]) => headerRoot !== undefined;
        const libraries = targets
            .filter(({ targetDependencies, productDependencies }) => [...targetDependencies, ...productDependencies.map(Struct.get('used'))].includes('MetalShaderPlugin'))
            .map((entry) => {
                const reachable = Traversal.from([entry], direct);
                const imported = reachable.filter((dep) => dep !== entry && dep.moduleType === 'SwiftTarget' && statSync(join(workspaceRoot, dep.metal), { throwIfNoEntry: false })?.isDirectory() === true);
                const inherited = new Set(imported.flatMap(direct).filter(isNative));
                const directNative = direct(entry).filter((dep) => isNative(dep) && !inherited.has(dep));
                const nativeTargets = [entry, ...Traversal.from([...directNative, ...inherited], direct)].filter(isNative);
                const declaredShaders = entry.sources.filter((file) => extname(file) === '.metal').map((file) => posix.join(entry.path, file));
                const foundShaders = [entry.metal, ...directNative.map(Struct.get('path'))].flatMap((folder) => globSync('**/*.metal', { cwd: join(workspaceRoot, folder) }).map((unit) => posix.join(folder, unit)));
                const ownFolders = new Set([entry.metal, ...declaredShaders.map((file) => posix.dirname(file)), ...nativeTargets.flatMap(({ headerRoot }) => Array.fromNullishOr(headerRoot)), ...imported.map(Struct.get('metal'))]);
                const searchFolders = Array.dedupe([...ownFolders, ...nativeTargets.flatMap(Struct.get('searchPaths')), ...(nativeTargets.length > 0 ? includes : [])]);
                return {
                    name: entry.name,
                    root: entry.path,
                    units: Array.dedupe([...foundShaders, ...declaredShaders]).toSorted(),
                    includes: searchFolders,
                    pkgConfig: Array.dedupe(reachable.flatMap(Struct.get('pkgConfig'))),
                    manifests: reachable.map(Struct.get('file')),
                    headers: searchFolders.map((folder) => posix.join(escapeGlob(folder), !ownFolders.has(folder) && ownFolders.values().some((ownFolder) => NxWorkspace.isContained(posix.relative(folder, ownFolder))) ? '' : '**', HEADERS)),
                };
            });
        const empty = libraries.filter(({ units }) => units.length === 0).map(({ name }) => `${name}: applies MetalShaderPlugin and holds no shader to check`);
        const unownedShaders = [...new Set(shaderGlobs.flat()).difference(new Set(libraries.flatMap(Struct.get('units'))))];
        const groups = [...libraries, { name: undefined, root: undefined, units: unownedShaders, includes, pkgConfig: [], manifests: [], headers: [...options.headers, ...unownedShaders.map((unit) => posix.join(escapeGlob(posix.dirname(unit)), '**', HEADERS))] }].filter(
            ({ units }) => units.length > 0,
        );
        const redirected = INCLUDE_ENVIRONMENT.some((name) => Option.isSome(context.env(name)));
        const checkout = realpathSync(workspaceRoot);
        return (configFile: string) => {
            const folder = NxWorkspace.normalizeRoot(posix.dirname(configFile));
            const ownerRoot = folder === '.config' ? '.' : folder;
            const projects = Record.map(
                Array.groupBy(groups, ({ root = ownerRoot }) => root),
                (members) => {
                    const name = members.find((group) => group.name !== undefined)?.name;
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
                                    cache:
                                        !redirected &&
                                        [configFile, ...members.flatMap((group) => [...group.units, ...group.includes])].every((file) => {
                                            const path = resolve(checkout, file);
                                            return NxWorkspace.isContained(relative(checkout, existsSync(path) ? realpathSync(path) : path));
                                        }),
                                    inputs: [
                                        { runtime: 'xcrun --sdk macosx --show-sdk-build-version && xcrun --sdk macosx metal --version | head -n 1' },
                                        { env: 'MACOSX_DEPLOYMENT_TARGET' },
                                        ...members.flatMap(({ pkgConfig }) => pkgConfig.map((library) => ({ runtime: ['--modversion', '--cflags'].map((option) => ['pkg-config', option, library].map(quoteShellArg).join(' ')).join(' && ') }))),
                                        ...[configFile, ...members.flatMap(Struct.get('units'))].map((file) => NxWorkspace.fileset(file)),
                                        ...[...members.flatMap((group) => group.manifests.flatMap(SwiftPackage.manifestGlobs)), ...members.flatMap(Struct.get('headers')).filter(NxWorkspace.isWorkspacePath)].map((pattern) => posix.join('{workspaceRoot}', pattern)),
                                    ],
                                    options: { config: configFile, groups: members.map(Struct.pick(['units', 'includes', 'pkgConfig'])) },
                                    metadata: { description: 'Runs Metal static analysis and LLVM AIR recursion and instruction limit checks over shader translation units' },
                                },
                            },
                        ],
                    };
                },
            );
            return {
                projects,
                warnings: [...reader.warnings, ...empty],
                sources: [escapeGlob(configFile), ...manifests.flatMap(SwiftPackage.manifestGlobs)],
                listings: [...options.manifests, ...options.checks, ...packages.flatMap(Struct.get('listings'))],
                installed: reader.installed,
                environment: [...INCLUDE_ENVIRONMENT, ...SwiftPackage.environment],
                executables: reader.executables,
            };
        };
    }),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default plugin;
