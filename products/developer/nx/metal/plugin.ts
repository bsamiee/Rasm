import { posix } from 'node:path';
import { escapeGlob } from '@nx/devkit';
import { quoteShellArg } from '@nx/devkit/internal';
import { Includes } from '@rasm/compilation/includes';
import { MetalCompiler } from '@rasm/compilation/metal/compiler';
import { SwiftPackage } from '@rasm/nx-swift/swift-package';
import { Plugin } from '@rasm/nx/plugin';
import { NxWorkspace } from '@rasm/nx/workspace';
import { Array, Effect, Record, Schema, Struct } from 'effect';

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
    glob: posix.join('**', posix.basename(SwiftPackage.paths.policy)),
    options: Options,
    technology: 'metal',
    nodes: Effect.fnUntraced(function* (_missed, context) {
        const { options, glob, executor, targetName } = context;
        const { includes } = options;
        const [manifestGlobs, shaderGlobs] = yield* Effect.all([glob(options.manifests), glob(options.checks)], { concurrency: 'unbounded' });
        const reader = yield* SwiftPackage.open(context, manifestGlobs.flat());
        const packages = yield* Effect.forEach(reader.manifests, reader.read, { concurrency: 'unbounded' });
        const graph = reader.link(packages);
        const { native } = graph;
        const policies = [SwiftPackage.paths.policy, posix.basename(SwiftPackage.paths.policy)];
        const workspacePolicy = policies.find((file) => context.configFiles.includes(file));
        const libraries = graph.libraries
            .filter(({ units }) => units.length > 0)
            .map((library) => {
                const { target, textures } = library;
                return {
                    group: Struct.pick(library, ['units', 'includes', 'options', 'pkgConfig']),
                    policy: library.policy,
                    name: target.name,
                    root: target.path,
                    textures: native.directory(textures) ? textures : undefined,
                    manifests: [...new Set([target, library.plugin, ...library.recursive].map(graph.owner))].flatMap(Struct.get('inputs')),
                    tracked: native.physical([...library.files, ...native.files(textures)]),
                };
            });
        const listed = workspacePolicy === undefined ? [] : native.translationUnits(shaderGlobs.flat());
        const compiled = new Set(libraries.flatMap(({ group }) => group.units).map(native.real));
        const attached = new Set(graph.libraries.flatMap(Struct.get('localUnits')).map(native.real));
        const unowned = listed.filter((file) => !compiled.has(native.real(file)));
        const nativeUnits = listed.filter((file) => !attached.has(native.real(file)));
        const preset = nativeUnits.length > 0 ? options.cmakePreset : undefined;
        const roots = Array.dedupe([...includes, ...options.headerRoots]);
        const workspaceUnits = preset === undefined ? unowned : nativeUnits;
        const local = Array.dedupe(workspaceUnits.map(posix.dirname)).filter((folder) => !roots.some((root) => native.contains(root, folder)));
        const trace = native.trace(workspaceUnits, includes);
        const modules = workspaceUnits.length === 0 ? [] : Array.fromNullishOr(options.textures);
        const loose = {
            name: undefined,
            root: '.',
            group: { units: unowned, includes, pkgConfig: [], options: [] },
            policy: workspacePolicy,
            textures: options.textures,
            manifests: [],
            tracked: native.physical([...trace.files, ...trace.assets, ...trace.spellings, ...Array.fromNullishOr(workspacePolicy), ...modules.flatMap(native.files)]),
        };
        const byPolicy = Map.groupBy([...libraries, ...(workspaceUnits.length > 0 ? [loose] : [])], Struct.get('policy'));

        // --- [DISCOVERY]

        const discovery = [...graph.libraries.flatMap(Struct.get('discovery')), ...trace.files, ...trace.files.map(native.real)];
        const sources = Array.dedupe([...reader.sources, ...packages.flatMap(Struct.get('sources')), ...discovery.filter(NxWorkspace.isWorkspacePath).map(escapeGlob)]);
        const textureListings = [...modules, ...modules.map(native.real)].filter(NxWorkspace.isWorkspacePath).map((folder) => posix.join(escapeGlob(folder), '**/*'));
        const listings = Array.dedupe([...options.manifests, ...options.checks, ...policies.map(escapeGlob), ...textureListings, ...packages.flatMap(Struct.get('listings')), ...graph.libraries.flatMap(Struct.get('listings')), ...native.missing(trace.lookups).map(escapeGlob)]);
        const links = [...modules, ...trace.links, ...[...trace.lookups].filter((file) => !NxWorkspace.isWorkspacePath(file))];
        const installed = Array.dedupe([...reader.installed, ...graph.rows.flatMap(({ target }) => target.installed), ...graph.libraries.flatMap(Struct.get('installed')), ...libraries.flatMap(({ tracked }) => tracked.installed), ...loose.tracked.installed, ...links.map(native.absolute)]);
        return (configFile: string) => {
            const selected = byPolicy.get(configFile) ?? [];
            const projects = Record.map(Array.groupBy(selected, Struct.get('root')), (members, root) => {
                const name = members.find((group) => group.name !== undefined)?.name;
                const workspace = members.includes(loose);
                const cmake = workspace && preset !== undefined ? { tree: root, preset, units: nativeUnits } : undefined;
                const [{ textures }] = members;
                const groups = members.map(Struct.get('group')).filter(({ units }) => units.length > 0);
                const identities = members.flatMap(({ tracked }) => tracked.nodes.map(Struct.get('name')));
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
                                    ...Array.fromNullishOr(textures)
                                        .filter(NxWorkspace.isWorkspacePath)
                                        .map((source) => NxWorkspace.fileset(source, '**/*')),
                                    ...Array.dedupe(groups.flatMap(Struct.get('pkgConfig')))
                                        .map(quoteShellArg)
                                        .map((library) => ({ runtime: `pkg-config --modversion ${library} && pkg-config --cflags ${library}` })),
                                    ...members.flatMap(({ tracked }) => tracked.inputs),
                                    ...(identities.length === 0 ? [] : [{ externalDependencies: identities }]),
                                    ...(cmake === undefined ? [] : [NxWorkspace.fileset(root, '**/{CMakeLists.txt,*.cmake,CMake*Presets.json,vcpkg*.json}')]),
                                    ...members.flatMap(Struct.get('manifests')),
                                    ...(workspace ? [...roots, ...local].filter(NxWorkspace.isWorkspacePath).map((folder) => NxWorkspace.fileset(folder, '**', `*{.metal,${[...Includes.headers].join(',')}}`)) : []),
                                ],
                                options: { config: configFile, groups, ...(textures !== undefined && { textures }), ...(cmake !== undefined && { cmake }) },
                                metadata: { description: 'Runs Metal static analysis and checks LLVM AIR for recursion and oversized values passed to or returned from out-of-line calls' },
                            },
                        },
                    ],
                };
            });
            return {
                projects,
                warnings: reader.warnings,
                externalNodes: Record.fromIterableWith(
                    selected.flatMap(({ tracked }) => tracked.nodes),
                    (node) => [node.name, node],
                ),
                sources: [escapeGlob(configFile), ...sources],
                listings,
                installed,
                environment: [...Includes.environment, ...reader.environment],
                executables: reader.executables,
            };
        };
    }),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default plugin;
