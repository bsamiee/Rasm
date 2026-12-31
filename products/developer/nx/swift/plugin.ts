import { machine } from 'node:os';
import { basename, delimiter, dirname, extname, isAbsolute, posix, relative, resolve } from 'node:path';
import process, { platform } from 'node:process';
import { DependencyType, escapeGlob, getOutputsForTargetAndConfiguration, type RawProjectGraphDependency, type TargetConfiguration } from '@nx/devkit';
import { Includes } from '@rasm/compilation/includes';
import { Plugin } from '@rasm/nx/plugin';
import { Traversal } from '@rasm/nx/traversal';
import { NxWorkspace } from '@rasm/nx/workspace';
import { Array, Cache, Cause, Effect, Function, Glob, Number, Option, Predicate, Record, RegExp, Result, Schema, Struct, UndefinedOr } from 'effect';
import type { SwiftPackage } from '#/swift-package';
import { XcodeTestPlan } from '#/test-plan';
import { Xcconfig } from '#/xcconfig';
import { XcodeProject } from '#/xcode-project';

// --- [VALUES] --------------------------------------------------------------------------

const SEARCH = ['CMAKE_PREFIX_PATH', 'CMAKE_PROGRAM_PATH', 'CMAKE_APPBUNDLE_PATH'] as const;
const COMPILER = ['DEVELOPER_DIR', 'TOOLCHAINS', 'MACOSX_DEPLOYMENT_TARGET', 'C_INCLUDE_PATH', 'OBJC_INCLUDE_PATH'];
const PROJECT_MARKERS = '**/{Package.swift,*.xcodeproj/project.xcproj,*.xcodeproj/project.pbxproj,*.xcworkspace/contents.xcworkspacedata}';
const XCODE_VERSION = { runtime: 'xcodebuild -version' };
const RUN_LIMIT = 600;
const CXX_HEADERS = ['.H', '.hh', '.hpp', '.hxx', '.h++'];
const UNCACHED_TIDY_FLAGS = ['@', '-M', '-save-temps', '-fmodule', '-fcxx-modules', '-fimplicit-modules', '-fprebuilt-module-path', '--precompile'] as const;

// --- [TYPES] ---------------------------------------------------------------------------

type LocalPackage = Omit<SwiftPackage, 'targets'> & { readonly packageName: string; readonly root: string; readonly hasScheme: boolean; readonly targets: readonly PackageTarget[] };
type PackageTarget = SwiftPackage['targets'][number] & { readonly root: string };
type PackageNode = LocalPackage | PackageTarget;
type XcodeScheme = Effect.Success<ReturnType<typeof XcodeProject.read>>['containers'][number]['schemes'][number];

interface ProjectPart {
    readonly file: string;
    readonly root: string;
    readonly name: string;
    readonly technology: 'swift' | 'xcode';
    readonly targets: readonly Plugin['TargetRow'][];
    readonly release?: { readonly manifest: string; readonly feed?: string | undefined } | undefined;
    readonly buildFiles?: readonly string[];
    readonly clean?: Plugin['CleanContribution'] | undefined;
    readonly host?: PackageTarget['host'];
    readonly dependencies?: readonly string[];
}

const Options = Schema.Struct({
    ...Struct.Record(['outputPath', 'exportOptions', 'swiftlint'], Schema.optionalKey(Schema.NonEmptyString)),
    suiteArtifacts: Schema.Record(Schema.NonEmptyString, Schema.Struct({ project: Schema.NonEmptyString, ...XcodeTestPlan.Artifact.fields })).pipe(Schema.withDecodingDefaultKey(Effect.succeed({}))),
});
const decodeBuildFiles = Schema.decodeUnknownOption(Schema.Struct({ buildFiles: Schema.NonEmptyArray(Schema.String) }));

// --- [OPERATIONS] ----------------------------------------------------------------------

const enabledTargets = (...rows: readonly (false | Plugin['TargetRow'])[]) => rows.filter((row) => row !== false);
const isPackagePath = (path: string) => extname(path) !== '.xcodeproj';
const joinDefined = (...words: readonly (string | undefined)[]) => words.filter(Predicate.isNotUndefined).join('-');

const attachmentInputs = Effect.fnUntraced(function* (graph: ReturnType<typeof SwiftPackage.link<LocalPackage>>, { paths, clang }: typeof SwiftPackage) {
    const { native, nativeRoot, rows, direct, dependenciesOf, owner } = graph;
    const { absolute, real, moduleMap, contains, files, present } = native;
    const environment = (name: string) => (process.env[name] ?? '').split(delimiter).filter((path) => path !== '');
    const host = Array.dedupe(environment('PATH').filter(isAbsolute));
    const programsByPath = SEARCH.map(environment);
    const tool = (type: string, searches: readonly ReturnType<typeof Plugin.locate>[], extra: readonly string[] = [], settings?: object, watch: readonly string[] = []) => {
        const selected = [...searches.flatMap(Struct.get('selected')), ...extra.map(Plugin.installedPath)];
        const identity = selected.map((file) => ({ ...file, hash: file.readable ? Plugin.installedFileHash(file.real) : null }));
        return { node: Plugin.external(type, { settings, identity }), installed: [...watch, ...selected.flatMap(({ path, real }) => [path, real])], executables: searches.flatMap(Struct.get('executables')) };
    };
    const cmake = yield* Effect.cached(Effect.sync(() => tool('swift-cmake', [Plugin.locate(host, 'cmake')])));
    const listingTools = Includes.byPath((provider) => {
        const farm = posix.join(provider, '.cache/listing-tools');
        const dirs = native.directory(farm) ? [posix.join(farm, 'bin')] : host;
        const compiler = Plugin.locate(dirs, 'clang');
        return tool('swift-listing', [Plugin.locate(dirs, 'bash'), Plugin.locate(dirs, 'jq'), compiler], compiler.selected.map(({ path }) => posix.join(dirname(path), 'clang.cfg')), undefined, [farm]);
    });
    const scanner = yield* Cache.makeWith(Effect.fnUntraced(function* (cwd: string) {
        const resolvePath = (path: string) => resolve(cwd, path);
        const [prefixes = [], ...programs] = programsByPath;
        const prefix = prefixes.map(resolvePath).flatMap((path) => [posix.join(path, 'bin'), posix.join(path, 'sbin'), ...(dirname(path) === path ? [] : [path])]);
        const directories = Array.dedupe([...prefix, ...programs.flat().map(resolvePath), ...host]);
        const apps = Plugin.locate(platform === 'darwin' ? directories : [], 'clang.app', Struct.get('directory'));
        const bundles = apps.selected.map(Struct.get('path'));
        const metadata = bundles.flatMap((path) => [posix.join(path, 'Contents/Info.plist'), posix.join(path, 'Info.plist')]);
        const binaries = (yield* Effect.forEach(bundles, Effect.fnUntraced(function* (path: string) {
            const { CoreFoundation } = yield* Effect.promise(() => import('@rasm/darwin/core-foundation'));
            const bundle = yield* CoreFoundation.use((cf) => cf.readBundle(path)).pipe(Effect.provide(CoreFoundation.layer));
            return Option.toArray(Option.flatMap(bundle, Struct.get('executable'))).map(Plugin.installedPath);
        }))).flat().filter(Struct.get('regular'));
        const selected = binaries.length > 0 ? { executables: binaries.map(Struct.get('path')), selected: binaries } : Plugin.locate(directories, 'clang', (file) => file.executable || file.readable);
        const settings = { ...(programsByPath.flat().some((path) => !isAbsolute(path)) && { cwd }), search: SEARCH.map((name) => process.env[name] ?? null) };
        return tool('swift-scanner', [apps, selected], metadata, settings, bundles.map((path) => posix.join(path, 'Contents/MacOS')));
    }), { capacity: graph.packageFolders.size });

    // --- [MODULES]

    const module = Function.memoize((target: PackageTarget) => ({ target, folder: target.path, headers: target.headerRoot ?? target.path }));
    type Module = { readonly target?: PackageTarget; readonly folder: string; readonly headers: string };
    const declarations = rows.map(Struct.get('target')).filter(({ headerRoot }) => headerRoot !== undefined);
    const bindings = Map.groupBy(declarations, owner);
    const externalMaps = new Map<string, Map<string | undefined, Module[]>>();
    const mapsAt = (folder: string) => externalMaps.getOrInsertComputed(folder, () => Map.groupBy(
        files(folder).filter((path) => posix.basename(path) === 'module.modulemap').map(posix.dirname).map((folder): Module => ({ folder, headers: folder })),
        ({ headers }) => moduleMap(headers).name,
    ));
    const moduleName = (target: PackageTarget) => target.moduleType === 'SystemLibraryTarget' ? moduleMap(target.headerRoot ?? target.path).name : target.name;
    const imported = (target: PackageTarget) => direct(target).filter(({ headerRoot }) => headerRoot !== undefined);
    const visibleTo = Function.memoize((local: LocalPackage) => graph.closureOf(local).flatMap((provider) => bindings.get(provider) ?? []));
    const modulesFrom = (root: PackageTarget, provider: PackageTarget, client: PackageTarget) => {
        const base = nativeRoot(provider);
        const visible = visibleTo(owner(client));
        const local = visible.filter(({ path }) => contains(real(base), real(path)));
        const resolveUse = (referrer: PackageTarget | undefined, name: string): readonly Module[] => {
            const peers = referrer === undefined ? [] : [imported(referrer), bindings.get(owner(referrer)) ?? []];
            const choices = [...peers, local, ...(provider.name === 'PresetsPlugin' ? [visible] : [])];
            const matches = choices.values().map((members) => members.filter((member) => moduleMap(member.headerRoot ?? member.path).name === name)).find((group) => group.length > 0);
            return matches?.map(module) ?? mapsAt(base).get(name) ?? [];
        };
        return Traversal.from<Module>([module(root)], ({ target, headers }) => [
            ...(target === undefined ? [] : imported(target).map(module)),
            ...moduleMap(headers).uses.flatMap((name) => resolveUse(target, name)),
        ]);
    };

    const includeTargets = Function.memoize((local: LocalPackage) => {
        const exported = graph.productTargets(local, ['NativeHeaders']);
        return new Set(exported.length > 0 ? exported : local.targets.filter(({ name }) => name === 'NativeHeaders' && local.products.some(({ targets }) => targets.length > 1 && targets.includes(name))));
    });
    const layouts = (target: PackageTarget, plugin: PackageTarget) => {
        const digest = plugin.name === 'InterfaceDigestPlugin';
        const prefix = digest ? 'INTERFACE_DIGEST_' : 'PRESETS_';
        const eligible = (member: PackageTarget) => {
            const local = owner(member);
            const provider = local === owner(plugin) || bindings.get(local)?.some(({ name }) => name === 'ParametersLayout') === true;
            return digest ? contains(real(nativeRoot(plugin)), real(member.path)) : !provider || (member.name !== 'ParametersLayout' && !includeTargets(local).has(member));
        };
        const select = (client: PackageTarget) => {
            const markers = [...client.conditions].filter((condition) => condition.startsWith(prefix));
            const selected = imported(client).filter(eligible).filter((member) => markers.length > 0
                ? markers.includes(prefix + (digest ? member.name : moduleName(member)))
                : member.moduleType === (digest ? 'SystemLibraryTarget' : 'ClangTarget'));
            return { marked: markers.length > 0, selected };
        };
        const { selected, marked } = select(target);
        const inherited = digest || marked ? [] : dependenciesOf(target).filter(({ moduleType }) => moduleType === 'SwiftTarget').flatMap((client) => select(client).selected);
        return digest ? selected.filter(({ path, headerRoot }) => {
            const tree = files(path);
            return native.inventory(path).cmake && present(moduleMap(headerRoot ?? path).path) && tree.some((file) => extname(file) === '.h') &&
                tree.some((file) => ['.c', '.cc', '.cpp', '.cxx', '.m', '.mm'].includes(extname(file)) && !contains(posix.join(path, 'processor'), file));
        }) : target.moduleType === 'ClangTarget' ? [target].filter(eligible) : target.moduleType === 'SwiftTarget' ? selected.filter((member) => !inherited.includes(member)) : [];
    };

    // --- [ATTACHMENTS]

    const generatedFiles = (target: PackageTarget, layout: PackageTarget, plugin: PackageTarget) => {
        const digest = plugin.name === 'InterfaceDigestPlugin';
        const swift = !digest && target.moduleType === 'SwiftTarget';
        const modules = modulesFrom(layout, plugin, target);
        const parameters = modules.flatMap(({ target }) => target?.name === 'ParametersLayout' ? [target] : []);
        const providers = digest ? [] : parameters.length > 0 ? parameters : imported(target).filter(({ name }) => name === 'ParametersLayout');
        const roots = Array.dedupe([...modules.flatMap(({ folder, headers }) => [folder, headers]), ...providers.map(Struct.get('path'))]);
        const declared = digest ? [] : layout.headerSearchPaths;
        const folders = Array.dedupe([...roots, ...declared]);
        const manifests = roots.flatMap((folder) => {
            const { manifests, explicit } = native.inventory(folder);
            return [moduleMap(folder).path, ...manifests, ...explicit.filter(Includes.header)];
        });
        const candidates = folders.flatMap((folder) => {
            const tree = files(folder);
            const pruned = digest ? [] : tree.filter((file) => posix.basename(file) === 'CMakeCache.txt').map(posix.dirname);
            return tree.filter((file) => (Includes.header(file) || (swift && extname(file) === '.json')) && !pruned.some((path) => contains(path, file)));
        });
        const listing = providers.flatMap(({ path }) => files(posix.join(path, 'listing')).filter((file) => (swift && extname(file) === '.in') || ['.jq', '.sh'].includes(extname(file))));
        const base = digest ? [nativeRoot(plugin)] : providers.map(nativeRoot);
        const search = Array.dedupe([layout.headerRoot ?? layout.path, ...declared, ...modules.map(Struct.get('headers')), ...base, ...native.cIncludes(owner(target).folder)]);
        const trace = native.trace([...candidates.filter(Includes.header), ...manifests.filter(Includes.header), ...listing.filter((file) => file.endsWith('.in'))], search);
        const reached = [...trace.files, ...trace.assets, ...trace.spellings];
        const adjacent = swift ? Array.dedupe([...roots, ...reached.map(real).map(posix.dirname)]) : [];
        const documents = adjacent.flatMap((folder) => native.children(folder).filter((file) => ['.jq', '.json'].includes(extname(file))));
        const shaders = swift ? files(layout.path).filter((file) => extname(file) === '.metal') : [];
        const inputs = [...manifests.filter(present), ...reached, ...candidates, ...listing, ...documents, ...shaders];
        return { inputs, folders, adjacent, manifests, lookups: [...trace.lookups], links: [...trace.links], providers: providers.map((member) => absolute(owner(member).folder)) };
    };

    const groups = Map.groupBy(graph.libraries.filter(Struct.get('active')), Struct.get('target'));
    const attachments = yield* Effect.forEach(rows, Effect.fnUntraced(function* ({ local, target, plugins }: (typeof rows)[number]) {
        const generators = plugins.filter(({ name }) => name === 'InterfaceDigestPlugin' || name === 'PresetsPlugin');
        const generated = generators.flatMap((plugin) => layouts(target, plugin).map((layout) => ({ plugin, ...generatedFiles(target, layout, plugin) })));
        const digests = generated.filter(({ plugin }) => plugin.name === 'InterfaceDigestPlugin');
        const libraries = groups.get(target) ?? [];
        const scripts = [...digests, ...libraries].flatMap(({ plugin }) => [paths.digest, ...(plugin.name === 'InterfaceDigestPlugin' ? [paths.package] : [])].map((file) => posix.join(owner(plugin).folder, file)));
        const config = [...scripts, ...(libraries.length > 0 ? [posix.join(local.folder, paths.xcode)] : [])];
        const builds = [
            ...(scripts.length > 0 ? [yield* cmake] : []),
            ...(digests.length > 0 || libraries.some(({ seeds }) => seeds.length > 0) ? [yield* Cache.get(scanner, absolute(local.folder))] : []),
            ...Array.dedupe(generated.flatMap(Struct.get('providers'))).map(listingTools),
        ];
        const resources = target.links.filter(native.directory);
        const categories = Array.fromNullishOr(target.headerRoot).flatMap(native.links);
        const roots = categories.filter(native.directory).map(real);
        const search = target.headerRoot === undefined ? [] : [target.headerRoot, ...target.searchPaths, ...Array.flatMapNullishOr(dependenciesOf(target), Struct.get('headerRoot'))];
        const compiled = search.length === 0 ? [] : target.declared.filter((file) => Includes.header(file) || (target.moduleType === 'ClangTarget' && clang.extensions.has(extname(file))));
        const trace = native.trace(compiled, search);
        const reached = native.physical([
            ...config.filter(present), ...libraries.flatMap((library) => [...library.files, ...files(library.textures)]), ...generated.flatMap(Struct.get('inputs')),
            ...target.links, ...resources.flatMap(files), ...categories, ...trace.files, ...trace.assets, ...trace.spellings,
        ]);
        const own = native.physical(roots.flatMap(files).filter(Includes.header));
        const identities = [...reached.nodes, ...builds.map(Struct.get('node'))];
        const dependencies = (nodes: typeof identities) => nodes.length === 0 ? [] : [{ externalDependencies: nodes.map(Struct.get('name')) }];
        const inputs = [...reached.inputs, ...dependencies(identities), ...(builds.length > 0 ? COMPILER.map((env) => ({ env })) : [])];
        const standalone = [...own.inputs, ...dependencies(own.nodes)];
        const sources = [...config, ...generated.flatMap(Struct.get('manifests')), ...reached.workspace].filter((path) => NxWorkspace.isWorkspacePath(path) && !native.directory(path)).map(escapeGlob);
        const searched = [...generated.flatMap(Struct.get('lookups')), ...trace.lookups];
        const watched = Array.dedupe([...generated.flatMap(Struct.get('folders')), ...roots, ...resources.map(real), ...search].filter(NxWorkspace.isWorkspacePath));
        const listings = [
            ...watched.map((folder) => posix.join(escapeGlob(folder), '**/*')),
            ...generated.flatMap(Struct.get('adjacent')).filter(NxWorkspace.isWorkspacePath).map((folder) => posix.join(escapeGlob(folder), '*.{jq,json}')),
            ...native.missing(searched, watched).map(escapeGlob),
        ];
        const installed = [...reached.installed, ...own.installed, ...[...generated.flatMap(Struct.get('links')), ...trace.links, ...searched.filter((path) => !NxWorkspace.isWorkspacePath(path))].map(absolute)];
        return { target, inputs, standalone, roots, sources, listings, installed, builds, nodes: [...identities, ...own.nodes] };
    }));
    const commands = [...new Set(attachments.flatMap(Struct.get('builds')))];
    const byTarget = new Map(attachments.map((entry) => [entry.target, entry]));
    const members = (targets: readonly PackageTarget[]) => targets.flatMap((target) => {
        const entry = byTarget.get(target);
        const paired = entry?.roots.some((root) => targets.some((member) => member !== target && member.headerRoot !== undefined && contains(root, real(member.path))));
        return entry === undefined ? [] : [...entry.inputs, ...(paired === true ? [] : entry.standalone)];
    });
    const maps = [...externalMaps.keys()].map((folder) => posix.join(escapeGlob(folder), '**/module.modulemap'));
    return {
        members,
        sources: Array.dedupe([...maps, ...attachments.flatMap(Struct.get('sources')), ...graph.libraries.flatMap(Struct.get('discovery')).filter(NxWorkspace.isWorkspacePath).map(escapeGlob)]),
        listings: Array.dedupe([...maps, ...attachments.flatMap(Struct.get('listings')), ...graph.libraries.flatMap(Struct.get('listings'))]),
        installed: Array.dedupe([...attachments.flatMap(Struct.get('installed')), ...commands.flatMap(Struct.get('installed')), ...graph.libraries.flatMap(Struct.get('installed'))]),
        executables: Array.dedupe(commands.flatMap(Struct.get('executables'))),
        environment: commands.length === 0 ? [] : ['C_INCLUDE_PATH', 'PATH', ...(commands.some(({ node }) => node.type === 'swift-scanner') ? SEARCH : [])],
        externalNodes: Record.fromIterableWith(attachments.flatMap(Struct.get('nodes')), (node) => [node.name, node]),
    };
});

// --- [ENTRY_POINTS] --------------------------------------------------------------------

const plugin = Plugin({
    module: import.meta.url,
    glob: PROJECT_MARKERS,
    options: Options,
    versionActions: true,
    dependencies: ({ projects }) => {
        const consumers = Record.collect(projects, (source, { metadata }) => Option.match(decodeBuildFiles(metadata), { onNone: () => [], onSome: ({ buildFiles }) => buildFiles.map((path) => ({ source, path })) })).flat();
        const producers =
            consumers.length === 0
                ? []
                : Record.collect(projects, (name, data) =>
                      Array.dedupe(
                          Record.collect(data.targets ?? {}, (target, { outputs, configurations = {} }) =>
                              outputs === undefined ? [] : [undefined, ...Record.keys(configurations)].flatMap((configuration) => getOutputsForTargetAndConfiguration({ project: name, target, ...(configuration !== undefined && { configuration }) }, {}, { name, type: 'lib', data })),
                          ).flat(),
                      )
                          .filter((output) => !output.startsWith('!'))
                          .map((output) => ({ name, covering: Glob.make(`${output}{,/**}`, { dot: true }), ancestors: new Set(NxWorkspace.ancestorsOrSelf(output)) })),
                  ).flat();
        return consumers.flatMap(({ source, path }) => Array.dedupe(producers.filter(({ name, covering, ancestors }) => name !== source && (Glob.match(covering, path) || ancestors.has(path))).map(Struct.get('name'))).map((target): RawProjectGraphDependency => ({ source, target, type: DependencyType.implicit })));
    },
    nodes: Effect.fnUntraced(function* (_missed, context) {
        const { options, workspaceRoot, glob, relativize, executor, targetName, resolveOutput, publish, upgrade, cacheRoot, cores } = context;
        const configFiles = context.configFiles.toSorted();
        const manifests = configFiles.filter((file) => basename(file) === 'Package.swift');
        const { SwiftPackage } = yield* Effect.promise(() => import('#/swift-package'));
        const reader = yield* SwiftPackage.open(context, manifests);
        const containerFiles = reader.available ? configFiles.filter((file) => basename(file) === 'project.xcproj' || (basename(file) === 'contents.xcworkspacedata' && isPackagePath(dirname(dirname(file))))) : [];
        const xcodeCache = posix.join(cacheRoot, 'xcode');
        const xcode = yield* XcodeProject.read(workspaceRoot, containerFiles);
        const xcconfigs = yield* context.env('XCODE_XCCONFIG_FILE').pipe(
            Option.toArray,
            Effect.forEach((file) => Xcconfig.read(workspaceRoot, resolve(workspaceRoot, file))),
        );
        const [xcconfigOverride, xcconfigInstalled] = Array.partition(xcconfigs.flatMap(Struct.get('files')), ({ path }) => Result.liftPredicate(relativize(path), NxWorkspace.isWorkspacePath, () => path));
        const benchmarkFlags = Xcconfig.releaseFlags(xcconfigs);
        const containers = yield* Effect.forEach(
            xcode.containers,
            Effect.fnUntraced(function* (container) {
                const { path, file, schemes, buildFiles } = container;
                const workspace = extname(path) === '.xcworkspace';
                const packaging = Array.dedupe(schemes.filter((scheme) => workspace && scheme.containers.some(isPackagePath)).map(Struct.get('name')));
                const root = workspace ? path : dirname(path);
                const documents = buildFiles.filter((buildFile) => NxWorkspace.isContained(buildFile) && extname(buildFile) === '.icon');
                return {
                    ...container,
                    root,
                    released: !workspace,
                    inputs: [file, ...container.inputs, ...xcconfigOverride],
                    schemes: schemes.filter((scheme) => scheme.containers.length > 0),
                    packages: new Set(
                        schemes
                            .flatMap(Struct.get('containers'))
                            .filter(isPackagePath)
                            .map((packagePath) => resolve(workspaceRoot, packagePath)),
                    ),
                    codegen: yield* Effect.forEach(documents.slice(0, 1), () => context.codegen({ root, technology: 'xcode', module: `${context.pluginName}/icons`, options: { documents } })),
                    name: Predicate.isTupleOf(packaging, 1) ? packaging[0] : basename(path, extname(path)),
                };
            }),
        );
        const sourceFolders = Array.dedupe(containers.flatMap(Struct.get('buildFiles'))).filter(NxWorkspace.isWorkspacePath);
        const sourceGlobs = sourceFolders.map((folder) => posix.join(escapeGlob(folder), `**/*{.swift,${[...SwiftPackage.clang.extensions].join(',')}}`));
        const sourceFiles = new Map(Array.zip(sourceFolders, sourceGlobs.length > 0 ? yield* glob(sourceGlobs) : []));
        const [packages, unreadable] = yield* Effect.partition(reader.manifests, (file) => Effect.mapError(reader.read(file), (error) => ({ file, error })), { concurrency: 'unbounded' });
        const locals = packages.map((swiftPackage): LocalPackage => {
            const builder = containers.findLast((container) => container.packages.has(resolve(workspaceRoot, swiftPackage.folder)));
            const { name, root } = builder ?? { name: swiftPackage.name, root: swiftPackage.folder };
            return { ...swiftPackage, packageName: swiftPackage.name, name, root, hasScheme: builder !== undefined, targets: swiftPackage.targets.map((target) => ({ ...target, root: target.hasOwnProject ? target.path : root })) };
        });
        const modules = locals.flatMap(Struct.get('targets'));
        const [aliases, direct] = Array.partition(modules, (target) => (target.isSymlink ? Result.succeed(target) : Result.fail(target)));
        const nativeOwners = new Map([...direct, ...aliases].toReversed().flatMap((target) => (target.headerRoot === undefined ? [] : [[target.path, target] as const])));
        const ownsCheck = (target: PackageTarget) => target.headerRoot === undefined || (!target.hasCMakeLists && nativeOwners.get(target.path) === target);
        const rootOf = (node: PackageNode) => ('path' in node ? (nativeOwners.get(node.path)?.root ?? node.root) : node.root);
        const graph = SwiftPackage.link(workspaceRoot, locals);
        const { packageFolders, packageAt, providers, productTargets } = graph;
        const attachments = yield* attachmentInputs(graph, SwiftPackage);
        const imports = Map.groupBy(graph.links, ({ from }) => graph.owner(from));
        const links = [
            ...graph.links,
            ...locals.flatMap((from) => {
                const linked = new Set((imports.get(from) ?? []).map(({ to }) => graph.owner(to)));
                return providers(from).filter((owner) => !linked.has(owner)).map((to) => ({ from, to }));
            }),
        ];
        const { reachable } = Traversal<PackageNode>(
            [...locals, ...modules],
            links.map(({ from, to }) => [from, to] as const),
        );
        const importers = Map.groupBy(
            links.flatMap(({ from, to }) => ('moduleType' in from && from.moduleType === 'SwiftTarget' && 'moduleType' in to && to.moduleType === 'SystemLibraryTarget' ? [{ path: to.path, ...from.importer }] : [])),
            Struct.get('path'),
        );
        const inputsOf = (nodes: readonly PackageNode[]) => {
            const inputs = [...nodes.flatMap(Struct.get('inputs')), ...attachments.members(nodes.filter((node) => 'moduleType' in node))];
            const required = new Set(inputs.filter(Predicate.isString).filter((path) => !path.startsWith('!')).flatMap(NxWorkspace.ancestorsOrSelf));
            return inputs.filter((input) => !Predicate.isString(input) || !input.startsWith('!') || !required.has(input.slice(1).replace(/\/\*\*\/\*$/v, '')));
        };
        const projectContainers = new Map(containers.filter(Struct.get('released')).map((container) => [container.path, container] as const));
        const compilation = { weight: cores };
        const runTarget = (technology: ProjectPart['technology'] | 'swiftlint', verb: string, target: TargetConfiguration): Plugin['TargetRow'] => ({
            verb,
            technology,
            ...((verb === 'test' || verb === 'test-host') && { toolchain: SwiftPackage.home }),
            merge: verb === 'check' || verb === 'fix',
            target: { executor: executor('run'), ...(verb !== 'fix' && { cache: true }), ...target },
        });

        const installTarget = (technology: ProjectPart['technology'], target: TargetConfiguration): Plugin['TargetRow'] => ({ verb: 'install', technology, target: { executor: executor('install'), ...compilation, ...target } });
        const packTarget = (technology: ProjectPart['technology'], target: Pick<TargetConfiguration, 'inputs' | 'cache' | 'dependsOn'> & { readonly options: object }, outputs: readonly string[], released = outputs): Plugin['TargetRow'] => ({
            verb: 'pack',
            release: true,
            technology,
            target: { executor: executor('pack'), ...compilation, cache: true, ...target, options: { ...target.options, outputs }, configurations: { release: { release: true, outputs: released } }, metadata: { help: Plugin.help('man ditto', '--norsrc') } },
        });

        // --- [PACKAGES]

        const packageParts = locals.flatMap((local): readonly ProjectPart[] => {
            const { file, folder, name, root, packageName, hasScheme, hasBenchmarks, products, targets, requirements, deploymentArguments } = local;
            const technology = 'swift' as const;
            const scratch = SwiftPackage.scratchPath(cacheRoot, folder);
            const releaseProducts = SwiftPackage.binPath(scratch, 'Release');
            const closure = graph.closureOf(local);
            const remote = closure.some(Struct.get('hasRemoteDependencies'));
            const dynamicManifest = closure.some((local) => local.dynamicManifest || local.targets.some((module) => module.pluginUsages.length > 0));
            const localOwners = Array.dedupe(closure.map(Struct.get('name'))).filter((owner) => owner !== name);
            const resolvedLock = remote ? [NxWorkspace.fileset(folder, 'Package.resolved')] : [];
            const packageInputs = (members: readonly PackageTarget[]) => [...inputsOf(reachable([...closure, ...members])), ...resolvedLock];
            const buildInputs = packageInputs(targets.filter(({ type }) => type !== 'test'));
            const testInputs = packageInputs(targets);
            const releasing = products.some(({ isPublished, dynamic }) => isPublished || dynamic);
            const emittedProducts = products.filter((product) => !product.targets.every((member) => targets.some((target) => target.name === member && target.moduleType === 'SystemLibraryTarget')));
            const cacheable = Array.isReadonlyArrayNonEmpty(emittedProducts) && emittedProducts.every(({ binaries }) => binaries.length > 0) && NxWorkspace.isWorkspacePath(scratch);
            const outputsOf = (configuration: 'Debug' | 'Release') => {
                const bin = SwiftPackage.binPath(scratch, configuration);
                return cacheable ? [...products.flatMap(({ binaries }) => binaries.flatMap((binary) => [binary, `${binary}.dSYM`])).map((artifact) => NxWorkspace.fileset(posix.join(bin, artifact))), ...['*.bundle', '*.framework'].map((bundle) => NxWorkspace.fileset(bin, bundle))] : [];
            };
            const swiftFlags = ['--package-path', folder, '--scratch-path', scratch, ...deploymentArguments, ...(remote ? ['--force-resolved-versions'] : []), ...SwiftPackage.buildCaching(dynamicManifest), '--explicit-target-dependency-import-check', 'error', '--no-color-diagnostics', '--disable-index-store'] as const;
            const debugBuild = ['swift', 'build', ...swiftFlags] as const;
            const releaseBuild = [...debugBuild, '--configuration', 'release'] as const;
            const builds = { debug: { commands: [debugBuild], outputs: outputsOf('Debug') }, release: { commands: [releaseBuild], outputs: outputsOf('Release') } };
            const checks = `Checks ${packageName} by building its SwiftPM targets, suites included`;
            const hasTests = targets.some(({ type }) => type === 'test');
            const portableTestTarget = targets.find(({ type, host }) => type === 'test' && host === undefined);
            const hostTargets = hasScheme ? [] : targets.flatMap((target) => (target.type === 'test' && target.host !== undefined ? [{ ...target, host: target.host }] : []));
            const standalone = !hasScheme && !hasBenchmarks;
            const defaultConfiguration = releasing ? 'release' : 'debug';
            const packageTargets = enabledTargets(
                standalone &&
                    runTarget(technology, 'build', {
                        ...compilation,
                        cache: cacheable,
                        inputs: buildInputs,
                        options: builds.debug,
                        configurations: builds,
                        ...(releasing && { defaultConfiguration }),
                        metadata: { description: `Builds ${packageName}${releasing ? ' in release by default' : ''}${cacheable ? ', caching its product files' : ''}`, help: Plugin.help('swift build --help', '--product', products[0]?.name ?? packageName) },
                    }),
                !hasScheme &&
                    !containers.some((container) => container.root === root) &&
                    (cacheable && !hasBenchmarks && !hasTests
                        ? { verb: 'check', technology, target: { executor: 'nx:noop', dependsOn: [targetName('build')], inputs: buildInputs, metadata: { description: checks } } }
                        : runTarget(technology, 'check', { ...compilation, inputs: hasTests ? testInputs : buildInputs, options: { commands: hasTests ? [[...debugBuild, '--build-tests']] : builds[defaultConfiguration].commands }, metadata: { description: checks } })),
                !hasScheme &&
                    portableTestTarget !== undefined &&
                    runTarget(technology, 'test', {
                        ...compilation,
                        inputs: testInputs,
                        options: { commands: [['swift', 'test', '--parallel', ...swiftFlags, ...hostTargets.flatMap((target) => ['--skip', `^${RegExp.escape(target.name)}\\.`])]] },
                        metadata: { help: Plugin.help('swift test --help', '--filter', portableTestTarget.name) },
                    }),
                upgrade({
                    technology,
                    inputs: testInputs,
                    ...(localOwners.length > 0 && { dependsOn: [{ projects: localOwners, target: targetName('upgrade'), params: 'forward' as const }] }),
                    options: { commands: [{ executor: executor('upgrade'), options: { packages: [folder], requirements } }] },
                    description: `Moves the remote requirements of ${packageName} to the newest releases their ranges allow and updates Package.resolved`,
                    help: 'swift package update --help',
                }),
            );
            const scratches = `${Glob.escape(scratch)}*`;
            const clean: Plugin['CleanContribution'] = {
                patterns: [`${scratches}/!(artifacts|checkouts|repositories|workspace-state.json)`],
                cachePatterns: [scratches],
                metadata: { description: `Removes the build artifacts of each build folder of ${packageName}, trait builds included, and under configuration cache each whole build folder, dependency checkouts included` },
            };
            const suites = (hasScheme ? [] : targets).flatMap((target) =>
                Array.fromNullishOr(target.suite).map((suite): ProjectPart => {
                    const inputs = Array.dedupe(packageInputs([target]));
                    const bench = { packagePath: folder, ...(dynamicManifest && { dynamicManifest }), ...(options.outputPath !== undefined && { outputPath: resolveOutput(options.outputPath, target.root, target.name) }) };
                    const invocation = suite.gated
                        ? { options: { ...bench, target: target.name }, configurations: { stacks: { mode: 'stacks' } }, description: `Runs Release benchmark target ${target.name} of ${packageName} via ordo-one/benchmark, comparing it with the merge base`, help: 'swift package benchmark --help' }
                        : { options: { ...bench, mode: 'executable', executable: target.name }, description: `Runs companion executable ${target.name} of ${packageName} in release`, help: 'swift run --help' };
                    return {
                        file,
                        name: target.name,
                        root: target.root,
                        technology,
                        host: links.some(({ from, to }) => from === target && 'shaders' in to && to.shaders.length > 0) ? 'metal' : target.host,
                        targets: [
                            runTarget(technology, 'build', {
                                ...compilation,
                                cache: false,
                                inputs,
                                options: { commands: [[...releaseBuild, ...benchmarkFlags, '--product', target.name]] },
                                metadata: { description: `Builds benchmark target ${target.name} of ${packageName} in release`, help: Plugin.help('swift build --help', '--jobs', '4') },
                            }),
                            Plugin.bench(context, { technology, toolchain: SwiftPackage.home, ...compilation, inputs, ...invocation }),
                        ],
                    };
                }),
            );
            const members = targets
                .filter((target) => (hasScheme || target.suite === undefined) && (target.name === packageName || (target.hasOwnProject && ownsCheck(target))))
                .map((target): ProjectPart => {
                    const project = target.name === packageName ? { name, root } : { name: target.name, root: target.path };
                    const reachableNodes = reachable([target]);
                    const includeFlags = Array.dedupe(reachableNodes.flatMap((node) => ('headerRoot' in node ? Array.fromNullishOr(node.headerRoot) : []))).map((dir) => `-I${dir}`);
                    const consumers = target.moduleType === 'SystemLibraryTarget' ? importers.get(target.path) : undefined;
                    const sources = Array.groupBy(target.moduleType === 'ClangTarget' ? target.sources : [], extname);
                    const headers = Array.groupBy(
                        Array.fromNullishOr(target.headerRoot).flatMap((directory) => target.files.filter((entry) => NxWorkspace.isContained(posix.relative(directory, entry)))),
                        extname,
                    );
                    const units = Record.map(SwiftPackage.clang.languages, ({ extensions }) => extensions.flatMap((extension) => sources[extension] ?? []));
                    const objcxx = units['objective-c++'].length > 0;
                    const views = { c: true, 'objective-c': objcxx || units['objective-c'].length > 0, 'c++': !objcxx || units['c++'].length > 0, 'objective-c++': objcxx };
                    const languages = { c: { filter: [], declarations: headers['.h'] ?? [] }, cxx: { filter: [`--header-filter=(^|/)${RegExp.escape(target.path)}/`], declarations: CXX_HEADERS.flatMap((extension) => headers[extension] ?? []) } } as const;
                    const invocations = Record.collect(SwiftPackage.clang.languages, (dialect, { language, flags }) => {
                        const { filter, declarations } = languages[language];
                        const declared = target.compilerFlags[language];
                        const configurations = consumers === undefined ? [declared] : Array.dedupe(consumers.map((consumer) => SwiftPackage.clang.compilerFlags(language, [...declared, ...consumer.flags])));
                        return configurations.flatMap((configuration) => {
                            const args = [...flags, ...includeFlags, ...configuration];
                            const modular = args.lastIndexOf('-fmodules') > args.lastIndexOf('-fno-modules');
                            const argumentsForUnit = modular && !args.some((flag) => flag.startsWith('-fmodule-name=')) ? [...args, `-fmodule-name=${target.name}`] : args;
                            return [
                                { files: units[dialect], filter, flags: argumentsForUnit },
                                { files: views[dialect] ? declarations : [], filter, flags: [...argumentsForUnit, '-x', `${dialect}-header`] },
                            ].filter(({ files }) => files.length > 0);
                        });
                    }).flat();
                    const lint = (isCached: boolean, ...extraFlags: readonly string[]) =>
                        invocations.map(({ files, filter, flags }): Array.NonEmptyReadonlyArray<string> => {
                            const argv = ['clang-tidy', '--experimental-custom-checks', '--allow-enabling-analyzer-alpha-checkers', '--checks=custom-*', '--quiet', ...filter, ...extraFlags, ...files, '--', ...flags] as const;
                            return isCached && !flags.some((flag) => UNCACHED_TIDY_FLAGS.some((prefix) => flag.startsWith(prefix))) ? ['clang-tidy-cache', ...argv] : argv;
                        });
                    const lintConfigs = Array.dedupe([target.path, ...Array.fromNullishOr(target.headerRoot)].flatMap(NxWorkspace.ancestorsOrSelf)).map((directory) => NxWorkspace.fileset(directory, '.clang-tidy'));
                    const clangTidyTargets =
                        invocations.length === 0 || !ownsCheck(target)
                            ? []
                            : [
                                  runTarget('swift', 'check', {
                                      inputs: [...Array.dedupe([...inputsOf(reachableNodes), ...(consumers?.flatMap(Struct.get('inputs')) ?? [])]), ...lintConfigs, { runtime: 'clang-tidy --version' }, { runtime: `xcrun --sdk ${SwiftPackage.sdk} clang --version | head -n 1` }],
                                      options: { sdk: SwiftPackage.sdk, commands: [], checks: lint(true) },
                                  }),
                                  runTarget('swift', 'fix', { options: { sdk: SwiftPackage.sdk, commands: lint(false, '--fix', '--warnings-as-errors=-*') } }),
                              ];
                    const { plist } = target;
                    const delivery = Array.fromNullishOr(target.product).flatMap((product): readonly Plugin['TargetRow'][] => {
                        const signedProduct = { command: [...releaseBuild, '--product', product], sign: ['codesign', '--force', '--options', 'runtime', ...target.entitlements.flatMap((entitlements) => ['--entitlements', entitlements])], executable: posix.join(releaseProducts, product) };
                        const inputs = [...packageInputs(productTargets(local, [product]).filter(({ type }) => type !== 'test')), ...target.entitlements.map((path) => NxWorkspace.fileset(path))];
                        const productDir = options.outputPath === undefined ? releaseProducts : posix.join(resolveOutput(options.outputPath, project.root, project.name), 'products', product);
                        const outputs = [NxWorkspace.fileset(posix.join(productDir, `${product}.zip`))];
                        return enabledTargets(
                            !products.some((candidate) => candidate.isPublished && candidate.name === product) && installTarget(technology, { inputs, options: { products: [{ ...signedProduct, name: product }] }, metadata: { help: Plugin.help('swift build --help', '--jobs', '4') } }),
                            plist !== undefined && packTarget(technology, { inputs: [NxWorkspace.fileset(plist), ...inputs, { env: 'ASC_API_KEY_ID' }], options: { products: [{ ...signedProduct, outputPath: productDir }] } }, outputs),
                        );
                    });
                    return { file, technology, ...project, targets: [...clangTidyTargets, ...delivery], ...(target.product !== undefined && plist !== undefined && { release: { manifest: relative(project.root, plist) } }) };
                });
            return [
                { file, name, root, technology, clean, targets: packageTargets },
                ...members,
                ...hostTargets.map((target): ProjectPart => ({
                    file,
                    name: target.name,
                    root: target.path,
                    technology,
                    host: target.host,
                    dependencies: [root],
                    targets: [
                        runTarget(technology, 'test-host', {
                            cache: false,
                            parallelism: false,
                            ...compilation,
                            inputs: testInputs,
                            options: { commands: [['swift', 'test', ...swiftFlags, '--filter', `^${RegExp.escape(target.name)}\\.`]] },
                            metadata: { description: `Runs ${target.host} host tests of ${target.name} through ${packageName}`, help: Plugin.help('swift test --help', '--verbose') },
                        }),
                    ],
                })),
                ...suites,
            ];
        });

        // --- [CONTAINERS]

        const containerParts = containers
            .filter((container) => container.packages.isSubsetOf(packageFolders))
            .flatMap((container): readonly ProjectPart[] => {
                const { path, file, schemes, root, name, codegen, released } = container;
                const owners = released ? containers.filter((other) => !other.released && other.referencedContainers.includes(path)) : [];
                const buildContainer = Predicate.isTupleOf(owners, 1) ? owners[0] : container;
                const containerCache = posix.join(xcodeCache, name);
                const derivedData = posix.join(xcodeCache, buildContainer.name, 'DerivedData');
                const technology = 'xcode' as const;
                const output = options.outputPath === undefined ? undefined : resolveOutput(options.outputPath, root, name);
                const firstScheme = buildContainer.path === path ? schemes[0] : undefined;
                const isWorkspace = !buildContainer.released;
                const lock = posix.join(buildContainer.path, isWorkspace ? '' : 'project.xcworkspace', 'xcshareddata', 'swiftpm', 'Package.resolved');
                const flags = [isWorkspace ? '-workspace' : '-project', buildContainer.path, '-skipMacroValidation', '-skipPackagePluginValidation'] as const;
                const stateIn = (folder: string) => ['-derivedDataPath', folder] as const;
                const invokeIn = (folder: string, action: string, scheme: string, ...extraFlags: readonly string[]): Array.NonEmptyReadonlyArray<string> => [
                    'xcodebuild',
                    action,
                    ...flags,
                    ...stateIn(folder),
                    '-onlyUsePackageVersionsFromResolvedFile',
                    '-IDEBuildingContinueBuildingAfterErrors=YES',
                    '-scheme',
                    scheme,
                    ...extraFlags,
                ];
                const invoke = (action: string, scheme: string, ...extraFlags: readonly string[]) => invokeIn(derivedData, action, scheme, ...extraFlags);
                const destination = ['-destination', `platform=macOS,arch=${machine()},variant=macos`] as const;
                const generic = ['-destination', 'generic/platform=macOS'] as const;

                const scopeOf = (entries: XcodeScheme['testables'], files: readonly string[]) => {
                    const projects = Traversal.from(
                        [...entries.map(Struct.get('container')), ...(released ? [path] : [])].flatMap((projectPath) => Array.fromNullishOr(projectContainers.get(projectPath))),
                        ({ referencedContainers }) => referencedContainers.flatMap((projectPath) => Array.fromNullishOr(projectContainers.get(projectPath))),
                    );
                    const entryNodes = entries.flatMap((entry) => packageAt(entry.container).flatMap((local) => [local, ...local.targets.filter((member) => member.name === entry.target), ...productTargets(local, [entry.target])]));
                    const productNodes = projects.flatMap(({ packageProducts }) => Record.collect(packageProducts, (packagePath, names) => packageAt(packagePath).flatMap((local) => [local, ...productTargets(local, names)])).flat());
                    return { projects, files, members: reachable([...entryNodes, ...productNodes]) };
                };
                const scopeFor = (action: keyof XcodeScheme['actions'], actionSchemes = schemes) =>
                    scopeOf(
                        actionSchemes.flatMap(({ actions }) => actions[action]),
                        actionSchemes.map(Struct.get('file')),
                    );
                const buildScope = scopeFor('build');
                const checkScope = scopeFor('analyze');
                const archiveScope = scopeFor(
                    'archive',
                    schemes.filter(({ archive }) => archive !== undefined),
                );
                const testSchemes = schemes.filter(Struct.get('hasTests'));
                const scopes = [buildScope, checkScope, scopeFor('test', testSchemes), archiveScope];
                const schemePackages = Array.dedupe(scopes.flatMap(Struct.get('members'))).filter((node): node is LocalPackage => 'packageName' in node);
                const packageLock = schemePackages[0] === undefined ? undefined : posix.join(schemePackages[0].folder, 'Package.resolved');
                const locks = [lock, ...Array.fromNullishOr(packageLock)];
                const sharedFiles = [buildContainer.file, ...locks, ...container.inputs.filter((input) => extname(input) !== '.xctestplan')];
                const filesets = (files: readonly string[]) => files.filter(NxWorkspace.isContained).map((filePath) => NxWorkspace.fileset(filePath));
                const inputsFor = ({ projects, files, members }: ReturnType<typeof scopeOf>, isTested = false): NonNullable<TargetConfiguration['inputs']> => [
                    ...projects.flatMap((project) => [...NxWorkspace.filesIn(project.root), ...(isTested ? [] : [`!${NxWorkspace.fileset(project.root, '**/*.xctestplan')}`])]),
                    ...filesets([...sharedFiles, ...projects.flatMap(Struct.get('inputs')).filter((input) => extname(input) !== '.xctestplan'), ...files]),
                    ...inputsOf(members),
                    ...projects
                        .flatMap(({ buildFiles, scriptFiles }) => [...buildFiles, ...scriptFiles])
                        .filter(NxWorkspace.isContained)
                        .flatMap((buildFile) => [escapeGlob(buildFile), posix.join(escapeGlob(buildFile), '**/*')])
                        .flatMap((pattern) => [posix.join('{workspaceRoot}', pattern), { dependentTasksOutputFiles: pattern }]),
                    XCODE_VERSION,
                ];
                const buildInputs = inputsFor(buildScope);

                const codegenTargets = codegen.map(() => targetName('codegen'));
                const buildDependencies = [...(released ? [`^${targetName('build')}`, `^${targetName('codegen')}`] : []), ...codegenTargets];
                const dependsOn = buildDependencies.length > 0 ? { dependsOn: buildDependencies } : {};
                const syncGenerators = schemes.some((scheme) => scheme.containers.every(isPackagePath)) ? { syncGenerators: [executor('package-schemes')] } : {};
                const run = { ...compilation, cache: xcconfigInstalled.length === 0, ...syncGenerators };
                const configurations = container.configurations.map((configuration) => ({ name: configuration, flags: ['-configuration', configuration], sanitized: false }));
                const testConfigurations = [...configurations, { name: 'asan', flags: ['-enableAddressSanitizer', 'YES', '-enableUndefinedBehaviorSanitizer', 'YES'], sanitized: true }, { name: 'tsan', flags: ['-enableThreadSanitizer', 'YES'], sanitized: true }];
                type Variant = (typeof testConfigurations)[number];
                const configured = <A>(variants: readonly Variant[], make: (variant: Variant) => A) => Record.fromIterableWith(variants, (variant) => [variant.name.toLowerCase(), make(variant)] as const);
                const launches = Array.dedupe(Array.flatMapNullishOr(schemes, Struct.get('launchConfiguration')));
                const launchDefaults = Predicate.isTupleOf(launches, 1) ? { defaultConfiguration: launches[0].toLowerCase() } : {};
                const configurationOf = (action: keyof XcodeScheme['configurations']) => schemes[0]?.configurations[action] ?? 'Debug';
                const logOf = (configuration: string) => posix.join(derivedData, 'Logs', `${configuration}.log`);
                const logOptions = (configuration: string) => (options.swiftlint === undefined ? {} : { compilerLog: logOf(configuration) });
                const schemeCommands = (action: 'build' | 'analyze', extraFlags: readonly string[] = []) => schemes.map((scheme) => invoke(action, scheme.name, ...destination, ...extraFlags));
                const lint = (configuration: string, sources: readonly string[], refresh: { readonly folders: readonly string[]; readonly commands?: readonly Array.NonEmptyReadonlyArray<string>[] }) => ({
                    checks: Array.fromNullishOr(options.swiftlint).flatMap((config) => (sources.length === 0 ? [] : [['swiftlint', 'analyze', '--quiet', '--config', config, '--compiler-log-path', logOf(configuration), ...sources]])),
                    compilerLog: logOf(configuration),
                    ...(sources.length > 0 && { refresh }),
                });
                const lintInputs = Array.fromNullishOr(options.swiftlint).flatMap((config) => [NxWorkspace.fileset(config), { runtime: 'realpath "$(command -v swiftlint)" && swiftlint version' }]);
                const compiledFiles = checkScope.projects
                    .flatMap(Struct.get('buildFiles'))
                    .flatMap((buildFile) => [buildFile, ...(sourceFiles.get(buildFile) ?? [])])
                    .filter(NxWorkspace.isContained);
                const appSources = released && options.swiftlint !== undefined ? Array.dedupe(compiledFiles.filter((source) => extname(source) === '.swift')).toSorted() : [];
                const lintTargets =
                    released || options.swiftlint === undefined
                        ? []
                        : checkScope.members.flatMap((member) => {
                              const sources = 'moduleType' in member && member.moduleType === 'SwiftTarget' ? member.sources.filter((source) => extname(source) === '.swift') : [];
                              return 'moduleType' in member && sources.length > 0 ? [{ member, sources }] : [];
                          });
                const hasAnalysis = compiledFiles.some((source) => SwiftPackage.clang.extensions.has(extname(source))) || (!released && checkScope.members.some((member) => 'moduleType' in member && member.moduleType === 'ClangTarget')) || appSources.length > 0 || lintTargets.length > 0;
                const schemeTarget = (action: 'build' | 'analyze', inputs: NonNullable<TargetConfiguration['inputs']>, description: string, report: (configuration: string) => object) => {
                    const invocation = (variant?: Variant) => ({ commands: schemeCommands(action, variant?.flags), ...report(variant?.name ?? configurationOf(action)) });
                    return runTarget(technology, action === 'build' ? 'build' : 'check', {
                        ...run,
                        ...(action === 'build' && { cache: false }),
                        inputs,
                        ...dependsOn,
                        options: invocation(),
                        configurations: configured(configurations, invocation),
                        ...launchDefaults,
                        metadata: { description, help: Plugin.help(`xcodebuild ${action} -help`, '-quiet') },
                    });
                };

                const tests = testSchemes.flatMap((scheme) =>
                    (scheme.plans.length === 0 ? [{ name: undefined, file: undefined, default: true, codeCoverage: false, entries: scheme.testables }] : scheme.plans).map((plan) => {
                        const hosted = plan.entries.flatMap((entry) => packageAt(entry.container).flatMap(({ targets }) => targets.filter((member) => member.name === entry.target && member.type === 'test' && member.host !== undefined).map((member) => ({ member, whole: !('partial' in entry) }))));
                        const bundle = joinDefined(scheme.name, plan.name);
                        return { scheme: scheme.name, plan: plan.name, planFile: plan.file, primary: plan.default, codeCoverage: plan.codeCoverage ?? false, entries: plan.entries, hosted, bundle, product: bundle, selection: Array.empty<string>() };
                    }),
                );
                type Row = (typeof tests)[number];
                const portable = tests.filter(({ entries, hosted }) => entries.length > hosted.length).map((row) => ({ ...row, product: joinDefined(row.product, row.hosted.length > 0 ? 'portable' : undefined), selection: row.hosted.map(({ member }) => `-skip-testing:${member.name}`) }));
                const byPlan = (rows: readonly Row[]) => Array.groupBy(rows, ({ plan = '' }) => plan.toLowerCase());
                const [defaults, secondary] = Array.partition(portable, (row) => (row.primary ? Result.succeed(row) : Result.fail(row)));
                const plans = byPlan(secondary);
                const testArguments = ({ product, plan }: Row, variant?: Variant) => [...destination, '-testProductsPath', posix.join(containerCache, 'Products', `${joinDefined(product, variant?.name)}.xctestproducts`), ...(plan === undefined ? [] : ['-testPlan', plan])];
                const runTests = (rows: readonly Row[], variant?: Variant) => {
                    const allowance = variant?.sanitized === true ? ['-default-test-execution-time-allowance', String(RUN_LIMIT)] : [];
                    return {
                        commands: [],
                        checks: rows.map((row): Array.NonEmptyReadonlyArray<string> => ['xcodebuild', 'test-without-building', ...testArguments(row, variant), ...row.selection, ...allowance]),
                        timeLimit: allowance.length === 0 ? RUN_LIMIT : null,
                        ...(output !== undefined && { results: rows.map(({ bundle }) => posix.join(output, 'results', joinDefined(bundle, variant?.name))), stage: posix.join(containerCache, 'Results') }),
                    };
                };
                const buildTests = (rows: readonly Row[], variant?: Variant) => {
                    const distinctRows = Array.dedupeWith(rows, (left, right) => left.product === right.product);
                    const sanitizer = variant?.sanitized === true ? variant.name : undefined;
                    return {
                        commands: distinctRows.map((row) => invokeIn(joinDefined(derivedData, sanitizer, row.codeCoverage ? 'coverage' : undefined), 'build-for-testing', row.scheme, 'DISABLE_STALE_FILE_REMOVAL=YES', ...testArguments(row, variant), ...(variant?.flags ?? []))),
                        ...(sanitizer === undefined && distinctRows.every(({ codeCoverage }) => !codeCoverage) ? logOptions(variant?.name ?? configurationOf('test')) : { compilerLog: null }),
                    };
                };
                const testOptions = (rows: readonly Row[], variant?: Variant) => ({ ...runTests(rows, variant), ...buildTests(rows, variant) });
                const resultsOf = (rows: readonly Row[], variants: ReturnType<typeof byPlan>) => (output === undefined ? {} : { outputs: Array.makeBy(Array.max([rows.length, ...Record.values(variants).map(Array.length)], Number.Order), (index) => `{options.results.${index}}`) });
                const testInputs = (rows: readonly Row[]) => {
                    const rowSchemes = schemes.filter((scheme) => rows.some((row) => row.scheme === scheme.name));
                    return inputsFor(scopeOf([...rowSchemes.flatMap(Struct.get('buildForTesting')), ...rows.flatMap(Struct.get('entries'))], [...rowSchemes.map(Struct.get('file')), ...rows.flatMap(({ planFile }) => Array.fromNullishOr(planFile))]), true);
                };
                const hostedTests = tests.filter(({ hosted }) => hosted.length > 0);
                const hosts = Map.groupBy(
                    hostedTests.flatMap((row) => row.hosted.map(({ member }) => ({ member, row }))),
                    Struct.get('member'),
                );

                const installation = output === undefined ? posix.join(containerCache, 'Installation', name) : posix.join(output, 'installation');
                const installable = schemes.flatMap((scheme) =>
                    Array.fromNullishOr(scheme.archive).map(({ configuration, feed }) => {
                        const install = (buildConfiguration: string, target: readonly string[]) => ({ command: invoke('install', scheme.name, ...target, '-configuration', buildConfiguration), folder: posix.join(installation, scheme.name, buildConfiguration) });
                        const archivePath = posix.join(output ?? '', 'archives', scheme.name, `${scheme.name}.xcarchive`);
                        return {
                            feed,
                            install: install(configuration, generic),
                            launched: Array.fromNullishOr(scheme.launchConfiguration).map((buildConfiguration) => ({ configuration: buildConfiguration.toLowerCase(), install: install(buildConfiguration, destination) })),
                            archive: { command: invoke('archive', scheme.name, ...generic, '-archivePath', archivePath, '-configuration', configuration), path: archivePath, folder: posix.join(output ?? '', 'packages', scheme.name) },
                        };
                    }),
                );
                const archives = output === undefined ? [] : installable.map(Struct.get('archive'));
                const feeds = Array.dedupe(archives.length > 0 && released ? installable.flatMap(({ feed }) => Array.fromNullishOr(feed)) : []);
                const archiveInputs = installable.length > 0 ? inputsFor(archiveScope) : [];
                const packageProjects = Array.dedupe(schemePackages.map(Struct.get('name'))).filter((projectName) => projectName !== name);
                const archiveOutputs = (pattern: string) => archives.map(({ folder }) => NxWorkspace.fileset(folder, pattern));
                const targets = enabledTargets(
                    ...codegen.map(Struct.get('row')),
                    schemes.length > 0 && schemeTarget('build', buildInputs, 'Builds each shared scheme for the architecture of this Mac only', logOptions),
                    hasAnalysis &&
                        schemeTarget(
                            'analyze',
                            [...inputsFor(checkScope), ...(appSources.length > 0 ? lintInputs : [])],
                            `Analyzes each shared scheme for the architecture of this Mac only${appSources.length > 0 ? ', then runs the SwiftLint analyzer rules over the compiler invocation of its sources' : ''}`,
                            (configuration) => lint(configuration, appSources, { folders: [] }),
                        ),
                    lintTargets.length > 0 && { verb: 'check', target: { dependsOn: ['...', { projects: lintTargets.map(({ member }) => member.name), target: targetName('check', 'swiftlint') }] } },
                    firstScheme !== undefined &&
                        upgrade({
                            technology,
                            parallelism: false,
                            inputs: buildInputs,
                            ...(packageProjects.length > 0 && { dependsOn: [{ projects: packageProjects, target: targetName('upgrade'), params: 'forward' as const }] }),
                            options: { commands: [{ executor: executor('upgrade'), options: { containers: [{ lock, ...(packageLock !== undefined && { packageLock }), resolve: ['xcodebuild', '-resolvePackageDependencies', ...flags, ...stateIn(derivedData), '-scheme', firstScheme.name] }] } }] },
                            description: packageLock === undefined ? `Moves Package.resolved of ${name} to the newest releases its requirements allow` : `Links Package.resolved of ${name} to ${packageLock}, then resolves its packages`,
                            help: 'xcodebuild -resolvePackageDependencies -help',
                        }),
                    hostedTests.length > 0 &&
                        runTarget(technology, 'build-for-testing', {
                            ...run,
                            cache: false,
                            inputs: testInputs(hostedTests),
                            ...dependsOn,
                            options: buildTests(hostedTests),
                            metadata: { description: 'Builds the tests of each plan holding a hosted suite once for those suites to run', help: Plugin.help('xcodebuild build-for-testing -help', '-quiet') },
                        }),
                    portable.length > 0 &&
                        runTarget(technology, 'test', {
                            ...run,
                            inputs: testInputs(portable),
                            ...dependsOn,
                            options: defaults.length > 0 ? testOptions(defaults) : { commands: [] },
                            ...resultsOf(defaults, plans),
                            configurations: { ...(defaults.length > 0 && configured(testConfigurations, (variant) => testOptions(defaults, variant))), ...Record.map(plans, (rows) => testOptions(rows)) },
                            metadata: { description: 'Runs portable tests in the default plans or in a selected plan by its lowercase name. Hosted suites have their own test-host targets', help: Plugin.help('xcodebuild test-without-building -help', '-quiet') },
                        }),
                    installable.length > 0 &&
                        installTarget(technology, {
                            dependsOn: buildDependencies,
                            inputs: archiveInputs,
                            options: { commands: installable.map(Struct.get('install')), ...(output !== undefined && { symbols: posix.join(output, 'dSYMs') }) },
                            configurations: Record.map(Array.groupBy(installable.flatMap(Struct.get('launched')), Struct.get('configuration')), (rows) => ({ commands: rows.map(Struct.get('install')) })),
                            metadata: { help: Plugin.help('xcodebuild install -help', '-jobs', '4') },
                        }),
                    archives.length > 0 &&
                        runTarget(technology, 'archive', {
                            ...run,
                            inputs: archiveInputs,
                            dependsOn: buildDependencies,
                            options: { commands: archives.map(Struct.get('command')), outputs: archives.map((archive) => NxWorkspace.fileset(archive.path)) },
                            metadata: { description: 'Archives each scheme its archive action builds for release under the artifacts folder of this project', help: Plugin.help('xcodebuild archive -help', '-archivePath') },
                        }),
                    archives.length > 0 &&
                        packTarget(
                            technology,
                            {
                                cache: run.cache,
                                dependsOn: [targetName('archive')],
                                inputs: [{ dependentTasksOutputFiles: '**/*' }, ...Array.fromNullishOr(options.exportOptions).map((plistPath) => NxWorkspace.fileset(plistPath)), { env: 'ASC_API_KEY_ID' }, XCODE_VERSION],
                                options: { archives: archives.map((archive) => ({ path: archive.path, outputPath: archive.folder })), ...Struct.pick(options, ['exportOptions']) },
                            },
                            archiveOutputs('*.zip'),
                            archiveOutputs('*.dmg'),
                        ),
                    Array.isReadonlyArrayNonEmpty(feeds) &&
                        publish({
                            technology,
                            dependsOn: [targetName('pack')],
                            files: ['**/[!.]*.dmg'],
                            options: {
                                credentials: ['SPARKLE_ED_PRIVATE_KEY', 'SPARKLE_REMOTE'],
                                commands: Array.flatMap(feeds, (feed) => {
                                    const { href, pathname } = new URL(feed);
                                    const prefix = posix.dirname(pathname).slice(1);
                                    const appcast = posix.basename(pathname) === 'appcast.xml' ? [] : ['-o', `{args.scratch}/${posix.basename(pathname)}`];
                                    return Array.make(
                                        ['bash', '-c', 'rclone sync "${SPARKLE_REMOTE%/}/$1" "$2"', '_', prefix, '{args.scratch}'] as const,
                                        ['bash', '-c', 'dest=${1##*/} && cp "$1" "$2/${dest%.dmg}-$3.dmg"', '_', '{args.file}', '{args.scratch}', '{args.version}'] as const,
                                        ['bash', '-c', 'generate_appcast "${@:3}" "$2" <<< "$SPARKLE_ED_PRIVATE_KEY" && rclone sync "$2" "${SPARKLE_REMOTE%/}/$1"', '_', prefix, '{args.scratch}', '--ed-key-file', '-', '--download-url-prefix', new URL('.', href).href, '--auto-prune-update-files', ...appcast] as const,
                                    );
                                }),
                            },
                            help: 'generate_appcast --help',
                        }),
                );
                const installationPatterns = installable.length > 0 ? [Glob.escape(installation)] : [];
                const clean: Plugin['CleanContribution'] = {
                    patterns: [Glob.escape(posix.join(containerCache, 'Products')), ...installationPatterns],
                    cachePatterns: [Glob.escape(containerCache)],
                    ...(firstScheme === undefined
                        ? { metadata: { description: `Removes the outputs, test products and installation folder of ${name} and under configuration cache its staging folders` } }
                        : {
                              parallelism: false,
                              commands: [{ command: invoke('clean', firstScheme.name), when: ['xcodebuild', '-version'] }],
                              metadata: { description: `Removes the build folders of every scheme of ${buildContainer.path} and its installation folder, and under configuration cache its DerivedData`, help: Plugin.help('xcodebuild clean -help', '-quiet') },
                          }),
                };
                return [
                    {
                        file,
                        root,
                        name,
                        technology,
                        targets,
                        clean: schemes.length === 0 ? undefined : clean,
                        release: released && archives.length > 0 ? { manifest: relative(root, file), feed: feeds[0] } : undefined,
                        buildFiles: Array.dedupe(scopes.flatMap(({ projects }) => projects.flatMap(({ buildFiles, scriptFiles }) => [...buildFiles, ...scriptFiles]))).filter(NxWorkspace.isContained),
                    },
                    ...lintTargets.map(({ member, sources }): ProjectPart => {
                        const members = reachable([member]);
                        const folders = members.flatMap((node) => ('moduleType' in node && node.moduleType === 'SwiftTarget' ? [node.path] : []));
                        return {
                            file,
                            root: member.path,
                            name: member.name,
                            technology,
                            targets: [
                                runTarget('swiftlint', 'check', {
                                    ...run,
                                    weight: 1,
                                    inputs: [...filesets([...locks, ...xcconfigOverride]), ...inputsOf(members), XCODE_VERSION, ...lintInputs],
                                    dependsOn: [{ projects: [name], target: targetName('check', technology) }],
                                    options: { commands: [], ...lint(configurationOf('analyze'), sources, { folders, commands: schemeCommands('analyze') }) },
                                    metadata: { description: `Runs the SwiftLint analyzer rules over the compiler invocation of ${member.name}`, help: Plugin.help('swiftlint analyze --help', '--quiet') },
                                }),
                            ],
                        };
                    }),
                    ...hosts.entries().map(([member, uses]): ProjectPart => {
                        const eligible = [...new Set(uses.map(Struct.get('row')))];
                        const hosting = Record.values(Array.groupBy(eligible, Struct.get('scheme'))).map((rows) => rows.find(Struct.get('primary')) ?? rows.find(({ hosted }) => hosted.some((use) => use.member === member && use.whole)) ?? rows[0]);
                        const variants = byPlan(Array.difference(eligible, hosting));
                        const reachableNodes = reachable([member]);
                        const suite = Option.match(Record.get(options.suiteArtifacts, member.name), {
                            onNone: () => ({ inputs: [], dependsOn: [], options: {} }),
                            onSome: ({ project, ...artifact }) => ({ inputs: [{ dependentTasksOutputFiles: posix.join('**', escapeGlob(project), '*') }], dependsOn: [{ projects: [project], target: targetName('build') }], options: { artifact } }),
                        });
                        const memberTests = (rows: readonly Row[]) => ({
                            ...runTests(rows.map((row) => ({ ...row, bundle: joinDefined(row.bundle, member.name), selection: [`-only-testing:${member.name}`] }))),
                            ...suite.options,
                        });
                        return {
                            file,
                            root: member.path,
                            name: member.name,
                            technology,
                            host: member.host,
                            dependencies: reachableNodes.map(rootOf).filter((dependencyRoot) => dependencyRoot !== root),
                            targets: [
                                runTarget(technology, 'test-host', {
                                    ...run,
                                    cache: false,
                                    parallelism: false,
                                    inputs: [...filesets([...sharedFiles, ...eligible.flatMap(({ planFile }) => Array.fromNullishOr(planFile)), ...testSchemes.map(Struct.get('file'))]), ...inputsOf(reachableNodes), XCODE_VERSION, ...suite.inputs],
                                    dependsOn: [{ projects: [name], target: targetName('build-for-testing') }, ...suite.dependsOn],
                                    options: memberTests(hosting),
                                    ...(!Record.isEmptyReadonlyRecord(variants) && { configurations: Record.map(variants, memberTests) }),
                                    ...resultsOf(hosting, variants),
                                    metadata: { description: `Runs ${member.host} host tests of ${member.name} through the test plans of ${name}`, help: Plugin.help('xcodebuild test-without-building -help', '-quiet') },
                                }),
                            ],
                        };
                    }),
                ];
            });

        // --- [PROJECTS]

        const parts = [...packageParts, ...containerParts];
        const partsByRoot = Record.toEntries(Array.groupBy(parts, Struct.get('root')));
        const conflicts = partsByRoot.filter(([, group]) => group.some(({ name }) => name !== group[0].name)).map(([root, group]) => ({ file: group[0].file, error: new Cause.UnknownError(root, `${root} holds projects named ${group.map(Struct.get('name')).join(' and ')}`) }));
        const legacy = (reader.available ? configFiles : []).filter((file) => basename(file) === 'project.pbxproj' && !configFiles.includes(posix.join(dirname(file), 'project.xcproj'))).map((file) => ({ file, error: new Cause.UnknownError(file, `${file}: no project.xcproj beside it`) }));
        const failures = new Map<string, Error>([...legacy, ...xcode.failures, ...unreadable, ...conflicts].map(({ file, error }) => [file, error] as const));
        const projects = Record.fromIterableWith(partsByRoot, ([root, group]) => {
            const owner = group.find(({ technology }) => technology === 'xcode') ?? group[0];
            const host = owner.host ?? group.find((part) => part.host !== undefined)?.host;
            const release = owner.release ?? group.find((part) => part.release !== undefined)?.release;
            const cleans = group.flatMap(({ clean }) => Array.fromNullishOr(clean));
            const buildFiles = Array.dedupe(group.flatMap((part) => part.buildFiles ?? []));
            const targets = group.flatMap(Struct.get('targets')).map(({ target, ...row }) => ({
                ...row,
                platforms: SwiftPackage.platforms,
                target: row.verb !== undefined && target.inputs !== undefined ? { ...target, inputs: [...target.inputs, ...SwiftPackage.toolchainInputs] } : target,
            }));
            return [
                root,
                {
                    name: owner.name,
                    metadata: { technologies: Array.dedupe(group.map(Struct.get('technology'))), platforms: SwiftPackage.platforms, ...(buildFiles.length > 0 && { buildFiles }), ...(host !== undefined && { host }) },
                    ...(release !== undefined && { release: { version: { versionActionsOptions: { ...release } } } }),
                    targets,
                    clean: cleans,
                },
            ] as const;
        });
        const implicit = [
            ...links.map(({ from, to }) => ({ source: rootOf(from), target: rootOf(to) })),
            ...locals.flatMap((local) => local.targets.map((target) => ({ source: local.root, target: rootOf(target) }))),
            ...parts.flatMap(({ root, dependencies = [] }) => dependencies.map((target) => ({ source: root, target }))),
            ...containers.flatMap(({ root, referencedContainers, packageProducts }) =>
                referencedContainers
                    .flatMap((containerPath) => packageAt(containerPath).map((local) => [local, packageProducts[containerPath]] as const))
                    .filter(([local]) => local.root !== root)
                    .flatMap(([local, names]) => (names === undefined ? local.targets : productTargets(local, names)).map((target) => ({ source: root, target: rootOf(target) }))),
            ),
        ].filter(({ source, target }) => source !== target);
        const edges = Array.dedupe(implicit).map((edge): RawProjectGraphDependency => ({ ...edge, type: DependencyType.implicit }));
        const targetFolders = Map.groupBy(graph.rows, ({ target }) => target.path);
        const nestedManifests = manifests.flatMap((inner) => NxWorkspace.ancestors(inner).flatMap((path) => (targetFolders.get(path) ?? []).flatMap(({ local }) => local.file === inner ? [] : [`${inner}: compiled into a target of ${local.file}, exclude or move it`])));
        const missing = SwiftPackage.isSupported && !reader.available;
        const inference = { projects, edges, externalNodes: attachments.externalNodes, warnings: [...(missing && manifests.length > 0 ? [`no project from ${manifests.join(', ')}: no Swift toolchain`] : []), ...reader.warnings, ...nestedManifests] };
        const trackedPaths = {
            sources: [PROJECT_MARKERS, '**/xcshareddata/xcschemes/*.xcscheme', ...reader.sources, ...attachments.sources, ...containers.flatMap(({ inputs, codegen }) => [...inputs.filter(NxWorkspace.isWorkspacePath).map(escapeGlob), ...codegen.flatMap(Struct.get('sources'))]), ...locals.flatMap(Struct.get('sources'))],
            listings: [PROJECT_MARKERS, ...sourceGlobs, ...attachments.listings, ...locals.flatMap(Struct.get('listings'))],
            installed: [...reader.installed, ...(missing ? ['/Applications/Xcode.app', '/Library/Developer/CommandLineTools'] : []), ...xcconfigInstalled, ...attachments.installed, ...modules.flatMap(Struct.get('installed')), ...containers.flatMap(({ codegen }) => codegen.flatMap(Struct.get('installed')))],
            environment: Array.dedupe([...reader.environment, ...attachments.environment, 'XCODE_XCCONFIG_FILE']),
            executables: Array.dedupe([...reader.executables, ...attachments.executables]),
        };
        const reportingFile = configFiles.find((file) => !failures.has(file));
        return (file: string) => UndefinedOr.match(failures.get(file), { onDefined: Effect.fail, onUndefined: () => Effect.succeed({ ...trackedPaths, ...(file === reportingFile && inference) }) });
    }),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default plugin;
