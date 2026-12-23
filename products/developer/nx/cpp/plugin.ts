import { basename, dirname, join, posix } from 'node:path';
import { platform } from 'node:process';
import { DependencyType, escapeGlob, type RawProjectGraphDependency, type TargetConfiguration } from '@nx/devkit';
import { findProjectForPath, getNamedInputs, globWithWorkspaceContext, quoteShellArg } from '@nx/devkit/internal';
import { Plugin } from '@rasm/nx/plugin';
import { Reach } from '@rasm/nx/reach';
import { NxWorkspace } from '@rasm/nx/workspace';
import { Array, Effect, Equal, FileSystem, Match, Option, type PlatformError, Predicate, Record, Schema, Struct } from 'effect';
import { CMakeLists } from '#/cmake-lists';
import type { CMakeTree } from '#/cmake-tree';

// --- [VALUES] --------------------------------------------------------------------------

const SOURCES = ['default', '^default'] as const;
const HEADERS = ['**', '*.{h,hh,hpp,hxx,inc,inl,ipp,tpp,modulemap}'] as const;
const DEFAULT_HOST_PACKAGES: Record.ReadonlyRecord<string, string> = { Vulkan: 'metal', CUDA: 'metal', OpenCL: 'metal', OpenGL: 'metal' };
const DEFAULT_HOST_LINKS: Record.ReadonlyRecord<string, string> = { '-framework\\s+(?:Metal(?:FX)?|AppKit|UIKit)\\b|\\.app/Contents/+(?:Frameworks|MacOS)(?:[/;"]|$)': 'metal' };
const UNBOUNDED = { concurrency: 'unbounded' } as const;

// --- [TYPES] ---------------------------------------------------------------------------

const Options = Schema.Struct({
    outputPath: Schema.optionalKey(Schema.NonEmptyString),
    artifactSuffixes: Schema.optionalKey(Schema.Record(Schema.NonEmptyString, Schema.NonEmptyArray(Schema.NonEmptyString))),
    hostPackages: Schema.optionalKey(Schema.Record(Schema.NonEmptyString, Schema.NonEmptyString)),
    hostLinks: Schema.Record(Schema.NonEmptyString, Schema.NonEmptyString).pipe(Schema.withDecodingDefaultKey(Effect.succeed(DEFAULT_HOST_LINKS))),
});

// --- [OPERATIONS] ----------------------------------------------------------------------

const locate = (base: string, at: string) => posix.relative(base, at) || '.';
const when = <A, B>(selected: readonly A[], make: (held: Array.NonEmptyReadonlyArray<A>) => B) => Array.match(selected, { onEmpty: Array.empty<B>, onNonEmpty: (held) => [make(held)] });
const describe = (description: string, command: string, ...args: string[]) => ({ description, help: Plugin.help(command, ...args) });
const configured = <R extends { readonly configuration: { readonly name: string } }>(held: Array.NonEmptyReadonlyArray<R>, optionsOf: (row: R) => Record.ReadonlyRecord<string, unknown>) => ({
    options: optionsOf(held[0]),
    configurations: Record.fromIterableWith(held, (row) => [row.configuration.name, optionsOf(row)] as const),
    defaultConfiguration: held[0].configuration.name,
});

const declareMembers = (workspaceRoot: string, lists: CMakeLists, binary = '.', ancestors: readonly string[] = []): Effect.Effect<readonly { readonly root: string; readonly binary: string; readonly lists: CMakeLists }[], PlatformError.PlatformError, FileSystem.FileSystem> => {
    const root = posix.dirname(lists.file);
    const path = [...ancestors, root];
    const children = lists.arguments('add_subdirectory').flatMap(([source, destination]) => {
        const directory = destination === undefined || ['EXCLUDE_FROM_ALL', 'SYSTEM'].includes(destination.value) ? source : destination;
        return Option.all([Option.fromUndefinedOr(source), Option.fromUndefinedOr(directory)]).pipe(
            Option.filter((named) => !named.some(({ value }) => value.includes('$') || posix.isAbsolute(value))),
            Option.map(([from, into]) => ({ child: posix.join(root, from.value), build: posix.join(binary, into.value) })),
            Option.filter(({ child, build }) => NxWorkspace.isWorkspacePath(child) && NxWorkspace.isContained(build) && !path.includes(child)),
            Option.map(({ child, build }) => ({ file: posix.join(child, CMakeLists.filename), build })),
            Option.toArray,
        );
    });
    return Effect.forEach(children, ({ file, build }) => NxWorkspace.read(join(workspaceRoot, file)).pipe(Effect.flatMap(Option.match({ onNone: () => Effect.succeed([]), onSome: (text) => declareMembers(workspaceRoot, new CMakeLists({ text, file }), build, path) }))), UNBOUNDED).pipe(
        Effect.map((nested) => [{ root, binary, lists }, ...Array.flatten(nested)]),
    );
};

const readPreset = Effect.fnUntraced(function* (
    preset: string,
    binaryDir: string,
    environment: (key: string) => string | undefined,
    source: CMakeTree,
    testable: ReadonlySet<string>,
    hostPackages: Record.ReadonlyRecord<string, string>,
    hostLinks: Record.ReadonlyRecord<string, string>,
    context: Plugin<typeof Options.Type>['Context'],
) {
    const fs = yield* FileSystem.FileSystem;
    const { workspaceRoot } = context;
    const reply = yield* source.reply(binaryDir);
    const [tested, vcpkg] = yield* Effect.all([reply.failed === undefined && testable.has(preset) ? reply.tested : Effect.succeed(new Map<string, boolean>()), reply.vcpkg(environment)], UNBOUNDED);
    const { ports, triplets, tripletRoots } = Option.getOrElse(vcpkg, () => ({ ports: [], triplets: Array.empty<string>(), tripletRoots: Array.empty<string>() }));
    const recorded = Array.dedupe([...reply.recorded, ...triplets]);
    const rooted = [
        ...reply.projects.map(({ directories, ...p }) => ({ ...p, manifest: posix.join(p.root, CMakeLists.filename), artifacts: Array.empty<string>(), tested: directories.some(({ directory }) => tested.has(directory)), appRuntimeTests: directories.some(({ directory }) => tested.get(directory) === true) })),
        ...ports.map((port) => ({ ...port, install: false, tested: false, appRuntimeTests: false })),
    ];
    const folder = reply.built('.');
    const targets = [...reply.targets, ...reply.imported];
    const sourcePath = (at: string) => {
        const ancestors = NxWorkspace.ancestorsOrSelf(at);
        return NxWorkspace.isWorkspacePath(at) && (folder === '.' || !ancestors.includes(folder)) && !Option.exists(reply.manifest, ({ installed }) => ancestors.includes(installed));
    };
    const allObserved = Array.dedupe([...rooted.map(Struct.get('manifest')), ...recorded, ...targets.flatMap(({ files, linkFiles, backtraceGraph }) => [...files, ...linkFiles, ...backtraceGraph.files.map(reply.source)])]);
    const observed = allObserved.filter(sourcePath).map(escapeGlob);
    const held = new Set(observed.length === 0 ? [] : yield* Effect.promise(() => globWithWorkspaceContext(workspaceRoot, [...observed])));
    const kept = rooted.filter((m) => held.has(m.manifest));
    const roots = new Set(kept.map(Struct.get('root')));
    const enclosing = new Set(kept.flatMap(({ root }) => NxWorkspace.ancestors(root)));
    const portOf = new Map(ports.flatMap(({ root, artifacts }) => artifacts.map((a) => [a, root] as const)));
    const found = (stated: readonly { readonly id?: string }[]) => stated.flatMap(({ id = '' }) => Array.fromNullishOr(reply.byId.get(id)));
    const compileEdges = targets.flatMap((t) => found(t.interfaceCompileDependencies ?? []).map((d) => [t, d] as const));
    const compiled = Reach(targets, compileEdges);
    const executablesByRoot = reply.executables(hostPackages, hostLinks);
    const portById = new Map(reply.imported.flatMap((t) => Option.toArray(Array.findFirst([...(t.artifacts ?? []).map(({ path }) => reply.built(path)), ...t.backtraceGraph.files.map(reply.source)], (p) => Option.fromUndefinedOr(portOf.get(p)))).map((r) => [t.id, r] as const)));
    const edges = reply.targets.flatMap(({ root, calledFrom, linkLibraries = [], interfaceLinkLibraries = [], compileDependencies = [], interfaceCompileDependencies = [], objectDependencies = [], orderDependencies = [], dependencies = [] }): readonly RawProjectGraphDependency[] => {
        const transitive = new Set(dependencies.flatMap(({ id = '' }) => reply.byId.get(id)?.dependencies ?? []).map(Struct.get('id')));
        return [...linkLibraries, ...interfaceLinkLibraries, ...compileDependencies, ...interfaceCompileDependencies, ...objectDependencies, ...orderDependencies, ...dependencies.filter(({ id }) => !transitive.has(id))].flatMap(({ id, backtrace }) => {
            const t = reply.byId.get(id ?? '');
            const target = (t?.imported === true ? portById.get(t.id) : t?.root) ?? root;
            const sourceFile = calledFrom(backtrace).find((each) => held.has(each));
            return root === target || !roots.has(root) || !roots.has(target) ? [] : [sourceFile === undefined ? { source: root, target, type: DependencyType.implicit } : { source: root, target, type: DependencyType.static, sourceFile }];
        });
    });
    const inputs = recorded.filter((at) => held.has(at));
    const manifest = Option.filter(reply.manifest, (s) => inputs.includes(s.manifest));
    const members = yield* Effect.forEach(
        kept,
        Effect.fnUntraced(function* (member) {
            const own = reply.targets.filter((t) => t.root === member.root);
            const buildable = own.filter(({ abstract }) => abstract !== true);
            const programs = executablesByRoot[member.root] ?? [];
            const benchmarks = programs.filter(Struct.get('benchmark'));
            const lists = member.manifest.endsWith(CMakeLists.filename) ? new CMakeLists({ file: member.manifest, text: yield* fs.readFileString(join(workspaceRoot, member.manifest)) }) : undefined;
            const packed = member.manifest.endsWith(CMakeLists.filename) && (yield* fs.exists(join(workspaceRoot, member.directory, 'CPackConfig.cmake')));
            const usage = compiled.reach(found(own.flatMap(({ compileDependencies = [], interfaceCompileDependencies = [] }) => [...compileDependencies, ...interfaceCompileDependencies])));
            const rawIncludes = Array.dedupe([...own.flatMap(({ includePaths, interfacePaths }) => [...includePaths, ...interfacePaths]), ...usage.flatMap(Struct.get('interfacePaths'))]);
            const includeInputs = rawIncludes.flatMap((at) => (sourcePath(at) && !enclosing.has(at) && !NxWorkspace.ancestorsOrSelf(at).includes(member.root) ? [NxWorkspace.fileset(at, '**/*'), `!${NxWorkspace.fileset(at, '**/*.md')}`] : []));
            const ifaceLinks = found(own.flatMap(({ interfaceLinkLibraries = [] }) => interfaceLinkLibraries));
            return {
                ...member,
                install: member.install && (packed || own.length + member.artifacts.length > 0),
                interfaceRoots: new Set(ifaceLinks.filter(({ imported, root }) => imported !== true && root !== member.root).map(Struct.get('root'))),
                appRuntimeTests: member.appRuntimeTests || buildable.some(({ type, appRuntime }) => type === 'EXECUTABLE' && appRuntime),
                runnable: buildable.some(({ type }) => type === 'EXECUTABLE'),
                testHost: Option.getOrUndefined(Array.findFirst(programs, (p) => Option.fromUndefinedOr(p.host))),
                packed,
                catch2: lists?.calls('catch2_suite', 'catch_discover_tests') === true,
                versioned: packed && lists !== undefined && (yield* Effect.isSuccess(lists.version)),
                targets: Array.dedupe(buildable.map(Struct.get('name'))),
                executables: Array.dedupe(benchmarks.flatMap(Struct.get('artifacts')).map(({ path }) => reply.built(path))),
                benchmarkHost: Option.getOrUndefined(Array.findFirst(benchmarks, (b) => Option.fromUndefinedOr(b.host))),
                languages: Array.dedupe(own.flatMap(({ compileGroups = [] }) => compileGroups.map(Struct.get('language')))),
                hasAbstractTargets: own.length > buildable.length,
                artifacts: Array.dedupe([
                    ...member.artifacts,
                    ...buildable.flatMap(({ type, artifacts = [], generatedArtifacts }) => [
                        ...(type === 'OBJECT_LIBRARY' ? [] : artifacts).map(({ path }) => reply.built(path)).flatMap((file) => [file, ...(context.options.artifactSuffixes?.[posix.extname(file)] ?? []).map((suffix) => file + suffix)]),
                        ...generatedArtifacts,
                    ]),
                ]),
                inputs: Array.dedupe([...own.flatMap(({ files, linkFiles, backtraceGraph }) => [...files, ...linkFiles, ...backtraceGraph.files.map(reply.source)]), ...usage.flatMap(Struct.get('interfaceFiles'))]).filter((at) => held.has(at)),
                includeInputs,
                headerRoots: Array.dedupe(usage.map(Struct.get('root'))).filter((root) => root !== member.root && roots.has(root)),
            };
        }),
        UNBOUNDED,
    );
    return {
        preset,
        folder,
        buildType: reply.buildType,
        compileJobs: reply.compileJobs,
        inputs,
        memberInputs: inputs.filter((at) => triplets.includes(at) || !tripletRoots.includes(posix.dirname(at))),
        failed: reply.failed,
        recorded,
        listed: reply.globbed.map(Struct.get('glob')).filter(NxWorkspace.isContained),
        staleInputs: reply.failed === undefined ? yield* reply.staleInputs(context.glob) : [],
        tidy: reply.tidy,
        cachePatterns: reply.cachePatterns,
        vcpkg: manifest,
        stamps: [join(reply.reply, reply.index), join(reply.folder, 'CMakeCache.txt'), ...Array.fromNullishOr(reply.failed), ...Option.match(manifest, { onNone: Array.empty<string>, onSome: ({ configuration, status }) => [configuration, status] })],
        globs: Array.dedupe(reply.globbed.filter(({ matched }) => Array.isReadonlyArrayEmpty(matched) || matched.some((at) => inputs.includes(at))).map(Struct.get('glob'))).filter((at) => NxWorkspace.isContained(at) && !NxWorkspace.ancestors(at).includes(folder)),
        edges,
        members,
    };
}, Effect.catchNoSuchElement);

const analyzeTree = Effect.fnUntraced(function* (file: string, listFile: string, cmakeLists: CMakeLists, context: Plugin<typeof Options.Type>['Context']) {
    const { workspaceRoot, options } = context;
    const { CMakeTree: CMakeTreeCtor } = yield* Effect.promise(() => import('#/cmake-tree'));
    const tree = posix.dirname(file);
    const source = new CMakeTreeCtor({ workspaceRoot, tree });
    const configureTarget = context.targetName('configure');
    const buildTarget = context.targetName('build');
    const installTarget = context.targetName('install');
    const host = [...CMakeTreeCtor.identity.map((env) => ({ env })), { runtime: 'cmake --version' }, context.platformInput];
    const presets = yield* source.presets;
    const presetFiles = Record.keys(presets.read);
    const trackedPresets = new Set(presets.tracked);
    const presetInputs = presetFiles.filter(NxWorkspace.isContained).map((at) => {
        const fileset = NxWorkspace.fileset(at);
        return trackedPresets.has(at) ? fileset : { fileset, includeIgnored: true };
    });
    const orphans = yield* source.prune(presets.declared);
    const { configures, planned } = presets;
    const ports = new Map(yield* Effect.forEach(configures, (configure) => Effect.map(presets.ports(configure), (layout) => [configure, layout] as const), UNBOUNDED));
    const toolchainInputs = (tidy: boolean) =>
        Array.dedupe(configures.filter((name) => presets.tidy(name) === tidy).flatMap((name) => ports.get(name)?.sources ?? []))
            .filter(NxWorkspace.isContained)
            .toSorted()
            .map((at) => NxWorkspace.fileset(at));
    const testable = new Set(planned.filter(({ test }) => test !== undefined).map(Struct.get('configure')));
    const hostPackages: Record.ReadonlyRecord<string, string> = { ...DEFAULT_HOST_PACKAGES, ...options.hostPackages };
    const readings = Array.getSomes(yield* Effect.forEach(configures, (preset) => readPreset(preset, presets.binaryDir(preset), (key) => presets.environmentValue(preset, key), source, testable, hostPackages, options.hostLinks, context), UNBOUNDED));
    const byPreset = new Map(readings.map((r) => [r.preset, r] as const));
    const caches = readings.flatMap(({ folder, cachePatterns }) => [folder, ...cachePatterns]);
    const claimed = new Set([...caches, ...configures.map((name) => NxWorkspace.relativize(workspaceRoot, presets.binaryDir(name)))].flatMap(NxWorkspace.ancestorsOrSelf));
    const sourceRoots = new Set(NxWorkspace.ancestorsOrSelf(tree));
    const disposable = (at: string) => NxWorkspace.isContained(at) && !sourceRoots.has(at);
    const dropped = new Set(orphans.map(Struct.get('folder')).filter((at) => disposable(at) && !claimed.has(at)));
    const cached = new Set([...caches, ...orphans.flatMap(Struct.get('cachePatterns'))].filter(disposable));
    const outermost = (paths: ReadonlySet<string>, covering = paths) => [...paths].filter((at) => NxWorkspace.ancestors(at).every((parent) => !covering.has(parent))).map(escapeGlob);
    const patterns = outermost(dropped);
    const cachePatterns = outermost(cached.difference(dropped), cached.union(dropped));
    const slots = (jobs: number | '' | undefined) => (jobs === undefined || jobs === '' || jobs === 0 ? context.cores : jobs);
    const buildJobs = (preset: string | undefined) => slots(preset === undefined ? undefined : presets.buildJobs(preset));
    const sanitized = new Set(configures.filter(presets.sanitized));
    const compareSanitizers = (left: string, right: string) => Number(sanitized.has(left)) - Number(sanitized.has(right));
    const portable = new Set(configures.filter((name) => Option.isNone(presets.platforms(name))));
    const comparePortable = (left: string, right: string) => Number(portable.has(left)) - Number(portable.has(right));
    const cold = planned
        .flatMap(({ name, configure, build, package: preset }) =>
            byPreset.has(configure) || presets.tidy(configure)
                ? []
                : [NxWorkspace.relativize(workspaceRoot, presets.binaryDir(configure))].filter(NxWorkspace.isContained).map((folder) => ({ configuration: { name, folder, buildJobs: buildJobs(build) }, preset, step: { configure, build: build === undefined ? [locate(tree, folder)] : ['--preset', build] } })),
        )
        .toSorted((left, right) => compareSanitizers(left.step.configure, right.step.configure) || comparePortable(left.step.configure, right.step.configure) || Number(right.preset !== undefined) - Number(left.preset !== undefined));
    const listed = Array.isReadonlyArrayEmpty(cold) ? [] : yield* declareMembers(workspaceRoot, cmakeLists);
    const declarations = yield* Effect.forEach(
        listed.flatMap(({ root, binary, lists }) =>
            Array.fromNullishOr(lists.project[0]?.value)
                .filter((name) => !name.includes('$'))
                .map((name) => ({ root, binary, lists, name })),
        ),
        Effect.fnUntraced(function* ({ root, binary, lists, name }) {
            return [root, { name, binary, versioned: yield* Effect.isSuccess(lists.version) }] as const;
        }),
        UNBOUNDED,
    );
    const declared = new Map(declarations);
    const rootBuilds = declared.get(tree)?.versioned === true || cmakeLists.calls('add_library', 'add_executable', 'add_custom_target');
    const overlays = new Map([...ports.values()].flatMap(({ members }) => members.map(({ root, name }) => [root, name] as const)));
    const packaging = new Set(planned.flatMap(({ configure, package: preset }) => (preset === undefined ? [] : [configure])));
    const read = new Set(readings.filter(({ tidy }) => tidy.length === 0).map(Struct.get('preset')));
    const toolchains = new Map(configures.map((name) => [name, presets.toolchain(name)] as const));
    const sharesToolchain = (configure: string, others: ReadonlySet<string>) => others.values().some((other) => Equal.equals(toolchains.get(configure), toolchains.get(other)));

    const [top] = cmakeLists.project;
    const named = top === undefined || /\$(?:CACHE|ENV)?\{/v.test(top.value) ? basename(dirname(join(workspaceRoot, file))).toLowerCase() : top.value;
    const roots = new Map([tree, ...declared.keys(), ...overlays.keys(), ...readings.flatMap(({ members }) => members.map(Struct.get('root')))].map((r) => [r, r] as const));
    const configurations = planned.flatMap((plan) =>
        Array.fromNullishOr(byPreset.get(plan.configure)).map((reading) => {
            const ifaceEdges = reading.members.flatMap(({ root, interfaceRoots }) => [...interfaceRoots].map((to) => [root, to] as const));
            const installRoots = new Set(Reach(Array.dedupe(reading.members.map(Struct.get('root'))), ifaceEdges).reach(reading.members.filter(({ install, runnable }) => install && runnable).map(Struct.get('root'))));
            return {
                ...reading,
                ...plan,
                outside: reading.memberInputs.filter((input) => (findProjectForPath(input, roots) ?? tree) === tree),
                buildJobs: Math.min(reading.compileJobs ?? context.cores, buildJobs(plan.build)),
                testEnvironment: plan.test === undefined ? [] : presets.testEnvironment(plan.test, plan.configure),
                step: { configure: plan.configure, build: plan.build === undefined ? [locate(tree, reading.folder)] : ['--preset', plan.build] },
                installRoots,
            };
        }),
    );
    const configurePresets = Record.fromIterableWith(planned, ({ name, configure }) => [name, { presets: [{ configure }] }] as const);
    const buildWeight = (rows: readonly { readonly configuration: { readonly buildJobs: number } }[]) => rows.reduce((peak, { configuration }) => Math.max(peak, configuration.buildJobs), 1);
    const cmake = { executor: context.executor('cmake'), weight: context.cores };
    const equivalentStep = Schema.toEquivalence(CMakeTreeCtor.PresetStep);
    const rowOf = (verb: string, target: TargetConfiguration, extra?: Pick<Plugin['TargetRow'], 'merge' | 'sampling' | 'release'>) => ({ verb, ...extra, target: { ...cmake, ...target } });
    const projects = Record.fromIterableWith(roots.keys(), (root) => {
        const clangTidy = [...NxWorkspace.ancestors(root).map((at) => NxWorkspace.fileset(at, '.clang-tidy')), NxWorkspace.fileset(root, '**', '.clang-tidy')];
        const rows = configurations.flatMap((configuration) =>
            configuration.members
                .filter((m) => m.root === root)
                .map((member) => ({
                    configuration,
                    member,
                    test: member.tested ? configuration.test : undefined,
                    builtStep: { configure: configuration.configure, ...(member.targets.length > 0 && { build: configuration.step.build }) },
                    inputs: [...configuration.outside, ...configuration.memberInputs.filter((at) => findProjectForPath(at, roots) === member.root), ...member.inputs],
                })),
        );
        const declaration = declared.get(root);
        const name = rows[0]?.member.name ?? declaration?.name ?? overlays.get(root) ?? named;
        const contained = rows.filter(({ configuration }) => NxWorkspace.isContained(configuration.folder));
        const benched = ({ member, configuration }: (typeof rows)[number]) => member.executables.length > 0 && configuration.buildType === 'Release';
        const runnable = contained.filter(({ configuration }) => configuration.tidy.length === 0).toSorted((l, r) => compareSanitizers(l.configuration.configure, r.configuration.configure) || Number(r.test !== undefined) - Number(l.test !== undefined) || Number(benched(r)) - Number(benched(l)));
        const building = runnable.filter(({ member }) => member.targets.length + member.artifacts.length > 0);
        const linted = contained.filter(({ member, configuration }) => configuration.tidy.length > 0 && configuration.tidy.every(({ fixesDir }) => fixesDir === undefined) && configuration.tidy.some(({ language }) => member.languages.includes(language)));
        const fixing = contained.filter(({ member, configuration }) => configuration.tidy.some(({ fixesDir, language }) => fixesDir !== undefined && member.languages.includes(language)));
        const tested = runnable.flatMap((row) => Array.fromNullishOr(row.test).map((preset) => ({ ...row, preset })));
        const testHost = Option.getOrUndefined(Array.findFirst(tested, ({ member }) => Option.fromUndefinedOr(member.testHost)));
        const benchmarking = building.filter(benched);
        const installing = runnable.filter(({ member, configuration }) => member.install && configuration.installRoots.has(member.root));
        const covered = Array.dedupe(tested.flatMap(({ configuration, member }) => configuration.members.filter((o) => o.tested && o.targets.length > 0 && o.directory !== member.directory && NxWorkspace.ancestors(o.directory).includes(member.directory)).map(Struct.get('name'))));
        const runner = testHost ?? Option.getOrUndefined(Array.findFirst(benchmarking, ({ member }) => Option.fromUndefinedOr(member.benchmarkHost)));
        const cachedTests = testHost === undefined && !tested.some(({ member, configuration }) => member.appRuntimeTests || configuration.members.some((o) => covered.includes(o.name) && o.appRuntimeTests));
        const packing = runnable.flatMap((row) => Array.fromNullishOr(row.member.packed ? row.configuration.package : undefined).map((preset) => ({ ...row, preset }))).toSorted((l, r) => comparePortable(l.configuration.configure, r.configuration.configure));
        const manifests = Array.dedupeWith(
            configurations.flatMap(({ vcpkg }) => Option.toArray(vcpkg)).filter(({ manifest }) => findProjectForPath(manifest, roots) === root),
            (l, r) => l.manifest === r.manifest,
        );
        const outputAt = (dir: string, fallback: string, namedSub: string) => (options.outputPath === undefined ? posix.join(dir, fallback) : posix.join(context.resolveOutput(options.outputPath, root, name), namedSub));
        const own = getNamedInputs(join(workspaceRoot, root), context)['default'] ?? ['{projectRoot}/**/*', '!{projectRoot}/**/*.md'];
        const ownedInputs = (selected: readonly (typeof rows)[number][], ...filesets: NonNullable<TargetConfiguration['inputs']>) => [
            ...presetInputs,
            ...Array.dedupe(selected.flatMap(({ inputs, member }) => [...inputs.map((at) => NxWorkspace.fileset(at)), ...member.includeInputs])).toSorted(),
            ...filesets,
            ...host,
            ...(platform === 'darwin' && selected.some(({ inputs }) => inputs.some((input) => input.endsWith('.metal'))) ? [{ runtime: 'xcrun --sdk macosx --show-sdk-build-version && xcrun --sdk macosx metal --version | head -n 1' }] : []),
        ];
        const taskInputs = (selected: readonly (typeof rows)[number][], ...filesets: NonNullable<TargetConfiguration['inputs']>) => [...SOURCES, ...ownedInputs(selected, ...toolchainInputs(false), ...filesets)];
        const tidy = (selected: readonly (typeof rows)[number][], verb: string, target: Pick<TargetConfiguration, 'cache' | 'metadata' | 'parallelism'>) =>
            when(selected, (held) => {
                const checks = held.flatMap(({ configuration, member }) => configuration.tidy.filter(({ language }) => member.languages.includes(language)));
                const launchers = Array.dedupe(checks.flatMap(({ launcher }) => launcher.split(';', 1))).filter((p) => !posix.isAbsolute(p));
                const configs = checks.map(Struct.get('config'));
                const tidyFiles = [
                    ...Array.dedupe(Array.getSomes(configs))
                        .filter(NxWorkspace.isContained)
                        .map((at) => ({ fileset: NxWorkspace.fileset(at), includeIgnored: true })),
                    ...(configs.some(Option.isNone) ? clangTidy : ['!{projectRoot}/**/.clang-tidy', '!{workspaceRoot}/**/.clang-tidy']),
                ];
                const steps = Array.dedupeWith(
                    held.map(({ configuration }) => configuration.step),
                    equivalentStep,
                );
                return rowOf(
                    verb,
                    {
                        ...target,
                        weight: buildWeight(held),
                        options: { tree, presets: steps },
                        configurations: Record.fromIterableWith(held, ({ configuration }) => [configuration.name, { presets: [configuration.step] }] as const),
                        inputs: [
                            ...own,
                            ...ownedInputs(
                                held,
                                ...toolchainInputs(true),
                                ...Array.dedupe(held.flatMap(({ member }) => member.headerRoots))
                                    .toSorted()
                                    .map((at) => NxWorkspace.fileset(at, ...HEADERS)),
                                ...tidyFiles,
                            ),
                            ...launchers.map((p) => ({ runtime: `${quoteShellArg(p)} --version` })),
                        ],
                    },
                    { merge: configuring },
                );
            });
        const configuring = root === tree && configures.length > 0;
        const configuredInputs = [
            ...Array.dedupe([
                ...presetInputs,
                ...configurations.flatMap(({ inputs, globs }) => [
                    ...inputs.filter((at) => !at.endsWith('.md')).map((at) => NxWorkspace.fileset(at)),
                    ...globs.flatMap((glob) => [
                        NxWorkspace.fileset(glob),
                        ...Match.value(glob).pipe(
                            Match.when(
                                (g) => g.endsWith('/*'),
                                (g) => [`!${NxWorkspace.fileset(g)}.md`],
                            ),
                            Match.when(
                                (g) => g.endsWith('/**'),
                                (g) => [`!${NxWorkspace.fileset(g, '*.md')}`],
                            ),
                            Match.orElse(Array.empty<string>),
                        ),
                    ]),
                ]),
            ]),
            ...host,
        ];
        const literal = rows.length === 0 && declaration !== undefined && !overlays.has(root) && (root !== tree || rootBuilds);
        const pending = (building.length > 0 ? [] : cold).flatMap((plan) => {
            const { configure } = plan.step;
            const layout = Option.filter(Option.fromUndefinedOr(ports.get(configure)), ({ members }) => members.some((member) => member.root === root));
            const evident = literal && ![read, portable].some((held) => sharesToolchain(configure, held)) && (!declaration.versioned || packaging.size === 0 || sharesToolchain(configure, packaging));
            return Option.isSome(layout) || evident ? [{ ...plan, step: Option.isSome(layout) ? { configure } : plan.step, sources: Option.map(layout, Struct.get('sources')) }] : [];
        });
        const coldPacks = Array.fromNullishOr(declaration?.versioned === true ? declaration.binary : undefined).flatMap((binary) => pending.flatMap(({ configuration, preset, step }) => (preset === undefined ? [] : [{ configuration, preset, step, directory: posix.join(configuration.folder, binary) }])));
        const packs = [...packing.map(({ preset, builtStep, member, configuration }) => ({ configuration, preset, step: builtStep, directory: member.directory })), ...coldPacks];
        const versioned = packs.length > 0 && (declaration?.versioned === true || packing.some(({ member }) => member.versioned));
        const builds = [...building.map(({ configuration, builtStep, member }) => ({ configuration, step: builtStep, artifacts: member.artifacts })), ...pending.map(({ configuration, step }) => ({ configuration, step, artifacts: Array.empty<string>() }))].toSorted((left, right) =>
            compareSanitizers(left.step.configure, right.step.configure),
        );
        const pendingInputs = Array.dedupe(pending.flatMap(({ sources }) => Option.match(sources, { onNone: () => [NxWorkspace.fileset('.', '**/*'), `!${NxWorkspace.fileset('.', '**/*.md')}`], onSome: (files) => files.filter(NxWorkspace.isContained).map((at) => NxWorkspace.fileset(at)) })));
        const targets = [
            ...when(builds, (held) =>
                rowOf('build', {
                    weight: buildWeight(held),
                    cache: pending.length === 0,
                    ...configured(held, ({ step, artifacts }) => ({ tree, presets: [step], outputs: artifacts.map((at) => NxWorkspace.fileset(at)) })),
                    inputs: taskInputs(building, ...pendingInputs),
                    metadata: held.some(({ step }) => 'build' in step) ? describe(`Builds ${name} targets with CMake`, 'cmake --build', '--verbose') : describe(`Installs vcpkg port ${name} by configuring a CMake tree with cmake --preset`, 'cmake --help'),
                }),
            ),
            ...Array.match(configuring ? configures : [], {
                onEmpty: () => [],
                onNonEmpty: (held) => [
                    rowOf('configure', {
                        inputs: configuredInputs,
                        options: { tree, presets: held.map((configure) => ({ configure })) },
                        configurations: configurePresets,
                        metadata: { ...describe(`Configures CMake preset trees of ${name} and records File API replies`, 'cmake --help'), lineage: Record.fromIterableWith(held, (preset) => [preset, presets.lineage(preset)] as const) },
                    }),
                ],
            }),
            ...tidy(linted, 'check', { cache: true, metadata: describe(`Checks ${name} with clang-tidy through CMake lint presets`, 'cmake --build', '--verbose') }),
            ...tidy(fixing, 'fix', { parallelism: false, metadata: describe(`Applies clang-tidy fixes exported by CMake fix presets to ${name}`, 'clang-apply-replacements --help', '--ignore-insert-conflict') }),
            ...when(tested, (held) =>
                rowOf(
                    testHost === undefined ? 'test' : 'test-host',
                    {
                        weight: held.reduce((peak, { preset }) => Math.max(peak, slots(presets.testJobs(preset) ?? 1)), 1),
                        cache: cachedTests,
                        ...configured(held, ({ preset, member, configuration }) => ({ tree, presets: [{ configure: configuration.configure }], commands: [['ctest', '--preset', preset, '--test-dir', locate(tree, member.directory)]] })),
                        dependsOn: [...(building.length > 0 ? [buildTarget] : []), ...(covered.length > 0 ? [{ projects: covered, target: buildTarget }] : [])],
                        inputs: [...taskInputs(held), ...Array.dedupe(held.flatMap(({ configuration }) => configuration.testEnvironment)).map((variable) => ({ env: variable })), ...(covered.length > 0 ? [{ input: 'default', projects: covered }] : [])],
                        metadata: describe(`Runs ${testHost === undefined ? '' : `${testHost} host `}CTest suites of ${name}`, 'ctest --help', '--output-on-failure'),
                    },
                    held.some(({ member, configuration }) => member.catch2 || configuration.members.some((other) => covered.includes(other.name) && other.catch2)) ? { sampling: { environment: 'TEST_RANDOM_SEED' } } : undefined,
                ),
            ),
            ...when(benchmarking, (held) => {
                const base = configured(held, ({ configuration, member }) => ({ tree, preset: configuration.configure, executables: member.executables, outputDir: outputAt(member.directory, 'bench', 'bench') }));
                const row = Plugin.bench(context, {
                    weight: buildWeight(held),
                    options: base.options,
                    configurations: base.configurations,
                    dependsOn: [buildTarget],
                    inputs: taskInputs(held),
                    description: `Runs Release Google Benchmark executables of ${name} and of its merge base in interleaved rounds and compares them`,
                    help: 'cmake --build',
                });
                return { ...row, target: { ...row.target, defaultConfiguration: base.defaultConfiguration } };
            }),
            ...when(installing, (held) => {
                const separateBuild = building[0]?.configuration.name === held[0].configuration.name && held.every(({ builtStep }) => builtStep.build !== undefined);
                const prerequisites = Array.dedupe(held.flatMap(({ member, configuration }) => configuration.members.filter((o) => o.install && member.interfaceRoots.has(o.root)).map(Struct.get('name'))));
                const dependsOn = [...(separateBuild ? [buildTarget] : []), ...(prerequisites.length > 0 ? [{ projects: [...prerequisites], target: installTarget, params: 'forward' as const }] : [])];
                return rowOf('install', {
                    executor: context.executor('install'),
                    weight: separateBuild ? 1 : buildWeight(held),
                    cache: false,
                    ...configured(held, ({ member, builtStep }) => ({ tree, preset: separateBuild ? { configure: builtStep.configure } : builtStep, directory: locate(tree, member.directory) })),
                    ...(dependsOn.length > 0 && { dependsOn }),
                    inputs: taskInputs(held),
                    metadata: describe(`Installs ${name} under the install prefix of its configure preset or a --prefix argument`, 'cmake --install', '--prefix', 'stage'),
                });
            }),
            ...when(packs, (held) =>
                rowOf(
                    'pack',
                    {
                        weight: buildWeight(held),
                        cache: coldPacks.length === 0,
                        ...configured(held, ({ preset, step, directory, configuration }) => {
                            const archives = outputAt(directory, 'packages', 'cpack');
                            return {
                                tree,
                                presets: [step],
                                commands: [
                                    ['cmake', '-E', 'rm', '-rf', locate(tree, archives)],
                                    ['cpack', '--preset', preset, '--config', locate(configuration.folder, posix.join(directory, 'CPackConfig.cmake')), '-B', locate(configuration.folder, directory), '-D', `CPACK_OUTPUT_FILE_PREFIX=${locate(configuration.folder, archives)}`],
                                ],
                                outputs: [NxWorkspace.fileset(archives)],
                            };
                        }),
                        inputs: taskInputs(packing, ...pendingInputs),
                        metadata: describe(`Packages ${name} with CPack`, 'cpack --help', '--verbose'),
                    },
                    versioned ? { release: true } : undefined,
                ),
            ),
            ...when(manifests, (held) =>
                context.upgrade({
                    options: {
                        cwd: root,
                        commands: Array.map(held, ({ manifest, installed }) => {
                            const apply = Array.make('vcpkg', 'x-update-baseline', `--x-manifest-root=${locate(root, posix.dirname(manifest))}`, `--x-install-root=${locate(root, installed)}`, '--x-wait-for-lock');
                            return { apply, preview: [...apply, '--dry-run'] };
                        }),
                    },
                    inputs: held.map(({ manifest }) => NxWorkspace.fileset(posix.dirname(manifest), '{vcpkg,vcpkg-configuration}.json')),
                    description: `Moves the baselines of ${held.map(Struct.get('manifest')).join(', ')} to the newest commit of each registry`,
                    help: 'vcpkg help x-update-baseline',
                }),
            ),
        ];
        const active = [...building, ...linted, ...fixing, ...tested, ...installing, ...packing];
        const governing = configuring ? configures : Array.match(rows, { onEmpty: () => builds.map(({ step }) => step.configure), onNonEmpty: (present) => (Array.isReadonlyArrayNonEmpty(active) ? active : present).map(({ configuration }) => configuration.configure) });
        const platforms = Option.all(governing.map((preset) => presets.platforms(preset))).pipe(Option.map(Array.flatten), Option.filter(Array.isReadonlyArrayNonEmpty<typeof NxWorkspace.Platform.Type>), Option.getOrUndefined);
        const project = {
            name,
            ...((platforms !== undefined || runner !== undefined) && { metadata: { ...(platforms !== undefined && { platforms }), ...(runner !== undefined && { host: runner }) } }),
            ...(versioned && { release: {} }),
            ...(builds.length > 0 && { namedInputs: { default: [...own, ...ownedInputs(building, ...toolchainInputs(false), ...pendingInputs)] } }),
            ...((root === tree || manifests.length > 0) && {
                clean: {
                    ...(root === tree && patterns.length > 0 && { patterns }),
                    ...(root === tree && cachePatterns.length > 0 && { cachePatterns }),
                    ...(manifests.length > 0 && { cacheFolders: [{ variable: 'VCPKG_DEFAULT_BINARY_CACHE' }, { variable: 'VCPKG_DOWNLOADS' }, { variable: 'X_VCPKG_REGISTRIES_CACHE' }] }),
                },
            }),
            targets,
        };
        return [root, rows.some(({ member }) => member.hasAbstractTargets) || targets.length > 0 ? Option.some(project) : Option.none()] as const;
    });
    const graphed = Record.getSomes(projects);
    const refresh = `nx ${configureTarget} ${graphed[tree]?.name ?? named}`;
    const recorded = Array.dedupe(readings.flatMap(Struct.get('recorded')));
    const staleReadings = readings.filter(({ staleInputs }) => Array.isReadonlyArrayNonEmpty(staleInputs));
    const allEdges = readings.flatMap(Struct.get('edges')).toSorted((l, r) => Number(l.type !== DependencyType.static) - Number(r.type !== DependencyType.static));
    return {
        projects: graphed,
        warnings: [
            ...readings.flatMap(({ preset, failed }) => Array.fromNullishOr(failed).map((error) => `${file}: configure preset ${preset} failed at ${error} and keeps its earlier projects, ${refresh} prints the failure`)),
            ...when(staleReadings, (held) => {
                const stale = Array.dedupeWith(held.flatMap(Struct.get('staleInputs')), (l, r) => l.change === r.change && l.at === r.at);
                const drifted = Array.groupBy(stale, ({ change }): string => change);
                return `${file}: File API replies of configure presets ${held.map(Struct.get('preset')).join(', ')} predate their CMake inputs (${Record.collect(drifted, (c, rows) => `${c} ${rows.map(Struct.get('at')).join(', ')}`).join('; ')}), so the graph holds the projects and edges of an earlier configure, ${refresh} refreshes them`;
            }),
        ],
        sources: Array.dedupe([
            ...presets.tracked,
            listFile,
            '.gitignore',
            ...listed.map(({ lists }) => lists.file),
            ...[...ports.values()].flatMap(Struct.get('sources')).filter(NxWorkspace.isContained),
            ...[...ports.values()].flatMap(({ members }) => members.map(Struct.get('manifest'))),
            ...readings.flatMap(({ members }) => members.map(Struct.get('manifest'))),
            ...recorded.filter(NxWorkspace.isContained),
        ]),
        listings: Array.dedupe(readings.flatMap(Struct.get('listed'))),
        installed: Array.dedupe([
            ...Array.difference(Array.dedupe([presets.user, ...presetFiles]), presets.tracked).map((at) => join(workspaceRoot, at)),
            ...configures.map(presets.binaryDir).flatMap((folder) => [presets.record(folder), join(folder, 'CMakeCache.txt')]),
            ...readings.flatMap(Struct.get('stamps')),
            ...orphans.map(({ folder }) => join(workspaceRoot, folder, 'CMakeCache.txt')),
            ...recorded.filter(Predicate.not(NxWorkspace.isContained)).map((at) => join(workspaceRoot, at)),
        ]),
        environment: presets.environment,
        edges: Array.dedupeWith(allEdges, (l, r) => l.source === r.source && l.target === r.target),
    };
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const plugin = Plugin({
    module: import.meta.url,
    glob: '**/CMakePresets.json',
    options: Options,
    technology: 'cpp',
    versionActions: true,
    dependencies: true,
    nodes: (_missed, context) =>
        Effect.fnUntraced(function* (file) {
            const listFile = posix.join(posix.dirname(file), CMakeLists.filename);
            const text = yield* NxWorkspace.read(join(context.workspaceRoot, listFile));
            return yield* Option.match(text, { onNone: () => Effect.succeed({ sources: [file], installed: [join(context.workspaceRoot, listFile)] }), onSome: (content) => analyzeTree(file, listFile, new CMakeLists({ text: content, file: listFile }), context) });
        }),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default plugin;
