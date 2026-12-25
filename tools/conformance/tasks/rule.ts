import { existsSync, realpathSync } from 'node:fs';
import { homedir, hostname, tmpdir, userInfo } from 'node:os';
import { dirname, join, posix, relative, resolve, win32 } from 'node:path';
import { type ConformanceViolation, createConformanceRule } from '@nx/conformance';
import { escapeGlob, getOutputsForTargetAndConfiguration, readNxJson, type Task } from '@nx/devkit';
import { createProjectRootMappings, createTaskId, findProjectForPath, getExecutorNameForTask, isCacheableTask, resolveNxTokensInOptions } from '@nx/devkit/internal';
import { Plugin } from '@rasm/nx/plugin';
import { Traversal } from '@rasm/nx/traversal';
import { NxWorkspace } from '@rasm/nx/workspace';
import { Array, Config, ConfigProvider, Effect, Filter, Function, Match, Option, Predicate, Record, Result, Schema, Struct, UndefinedOr } from 'effect';
import { getNamedInputs, splitInputsIntoSelfAndDependencies } from 'nx/src/hasher/task-hasher';
import { HashPlanInspector, HashPlanner, matchOutputPaths, taskGraphReference } from 'nx/src/native';
import { transformProjectGraphForRust } from 'nx/src/native/transform-objects';
import { createTaskGraph } from 'nx/src/tasks-runner/create-task-graph';
import { createAncestorAwareIgnoreChecker, createIgnoreChainResolver } from 'nx/src/utils/ignore';
import { getNxWorkspaceFilesFromContext } from 'nx/src/utils/workspace-context';
import { DFA, JS, NFA } from 'refa';

// --- [VALUES] --------------------------------------------------------------------------

const CLEAN_EXECUTOR = `${NxWorkspace.ownManifest.name}:clean`;
const GLOB_TOKEN = /\\.|\*\*\/|\*\*|\[!|./gsv;
const GLOB_SOURCES: Record.ReadonlyRecord<string, string> = { '**/': '(?:.*/)?', '**': '.*', '*': '[^/]*', '?': '[^/]', '{': '(?:', ',': '|', '}': ')', '[!': '[^', '[': '[', ']': ']', '-': '-' };
const GLOB_SYNTAX = /(?<!\\)[!\(\)*?\[\]\{\}]/v;
const SCRIPT = /\.[cm]?[jt]sx?$/v;

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodePolicy = Schema.decodeUnknownOption(Schema.Struct({ module: Schema.NonEmptyString }));
const decodeCwd = Schema.decodeUnknownOption(Schema.Struct({ cwd: Schema.String }));

const collectStrings = (value: unknown, path: string): readonly (readonly [path: string, text: string])[] =>
    Match.value(value).pipe(
        Match.when(
            (entries: unknown): entries is readonly unknown[] => Array.isArray(entries),
            (entries) => entries.flatMap((inner, index) => collectStrings(inner, `${path}.${index}`)),
        ),
        Match.when(Predicate.isReadonlyObject, (fields) => Record.toEntries(fields).flatMap(([key, inner]) => collectStrings(inner, `${path}.${key}`))),
        Match.when(Predicate.isString, (text) => [[path, text] as const]),
        Match.orElse(Array.empty<readonly [path: string, text: string]>),
    );

const unescapeGlob = (pattern: string) => pattern.replaceAll(/\\(?<kept>.)/gsv, '$<kept>');

const literalFolder = (pattern: string) => {
    const normalized = posix.normalize(pattern);
    const segments = Array.takeWhile(normalized.split('/'), (segment) => !GLOB_SYNTAX.test(segment));
    return posix.normalize(unescapeGlob(segments.join('/')) || posix.parse(normalized).root).replace(/(?<=.)\/$/v, '');
};

const globAutomaton = (pattern: string) => {
    const [, sources] = Array.mapAccum(pattern.match(GLOB_TOKEN) ?? [], 0, (depth, token) => [depth + Number(token === '{') - Number(token === '}'), depth === 0 && token === ',' ? token : (GLOB_SOURCES[token] ?? RegExp.escape(unescapeGlob(token)))]);
    const { expression, maxCharacter } = JS.Parser.fromLiteral({ source: `${sources.join('')}(?:/.*)?`, flags: 's' }).parse();
    return NFA.fromRegex(expression, { maxCharacter });
};

const isExclusion = (pattern: string) => pattern.startsWith('!');

const sharesPath = (left: readonly string[], right: readonly string[]): boolean => {
    const allowedPaths = [...left, ...right].filter(isExclusion).map((pattern) => {
        const paths = DFA.fromFA(globAutomaton(pattern.slice(1)));
        paths.complement();
        return paths;
    });
    return Array.cartesian(Array.filter(left, Predicate.not(isExclusion)), Array.filter(right, Predicate.not(isExclusion))).some(([first, second]) => !allowedPaths.reduce((shared, paths) => NFA.fromIntersection(shared, paths), NFA.fromIntersection(globAutomaton(first), globAutomaton(second))).isEmpty);
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const rule = createConformanceRule({
    name: 'tasks',
    category: 'reliability',
    description:
        'Checks cacheable tasks in every configuration for clean dependencies, untracked or overlapping outputs, workspace containment, hashing of every module and package an executor or its steps load, inputs an exclusion drops, generated files read without their producer, self-output contamination, and machine-specific paths and environment values.',
    implementation: ({ tree, projectGraph }) =>
        Effect.gen(function* () {
            const { root } = tree;
            const machineFolders = Array.dedupe([root, homedir(), tmpdir()].flatMap((folder) => [resolve(folder), ...Array.fromNullishOr(UndefinedOr.liftThrowable((path: string) => realpathSync(path))(folder))])).filter((folder) => dirname(folder) !== folder);
            const machinePattern = new RegExp(`(?<![\\w.~{}$/-])(?:${machineFolders.map(RegExp.escape).join('|')})(?![\\w.-])`, 'u');
            const matchesMachinePath = (text: string) => machinePattern.test(text);
            const isOutside = (path: string) => (win32.isAbsolute(path) && !posix.isAbsolute(path)) || !NxWorkspace.isContained(relative(root, resolve(root, path)));
            const gitIgnored = createAncestorAwareIgnoreChecker(createIgnoreChainResolver((path) => (tree.isFile(path) ? tree.read(path, 'utf-8') : null), ['.gitignore'], true));
            const isGitIgnored = (base: string) => NxWorkspace.isContained(base) && (gitIgnored.isIgnoredDirectory(base) || gitIgnored.isIgnoredFile(base));
            const nxJson = readNxJson(tree) ?? {};
            const nodes = Record.values(projectGraph.nodes);
            const realRoot = realpathSync(root);
            const resolveLinks = (pattern: string): string => {
                const plain = posix.normalize(pattern.replace(/^!/v, '')).replace(isExclusion(pattern) ? /(?<=.)\/(?:\*\*)?$/v : /(?<=.)\/$/v, '');
                const existing = NxWorkspace.ancestorsOrSelf(literalFolder(plain)).find((path) => path !== '.' && NxWorkspace.isContained(path) && existsSync(join(root, path)));
                const real = UndefinedOr.map(existing, (path) => NxWorkspace.relativize(realRoot, realpathSync(join(root, path))));
                const below = existing === undefined || real === undefined || real === existing ? plain : posix.join(escapeGlob(real), ...plain.split('/').slice(existing.split('/').length));
                return isExclusion(pattern) ? `!${below}` : below;
            };
            const targets = nodes.flatMap((node) => Record.collect(node.data.targets ?? {}, (target, configuration) => ({ node, target, configuration, id: createTaskId(node.name, target, undefined) })));
            const cachedTargets = targets
                .filter(({ configuration }) => configuration.cache === true)
                .map((entry) => {
                    const { selfInputs, depsInputs, projectInputs, depsFilesets } = splitInputsIntoSelfAndDependencies(entry.configuration.inputs ?? ['default', '^default'], getNamedInputs(nxJson, entry.node));
                    const [excluded, read] = Array.partition(
                        selfInputs.flatMap((input) => ('fileset' in input ? [{ ...resolveNxTokensInOptions({ fileset: input.fileset.replace(/^!/v, '') }, entry.node.data, `${entry.id}.inputs`), excludes: isExclusion(input.fileset), ignored: 'includeIgnored' in input && input.includeIgnored === true }] : [])),
                        (input) => (input.excludes ? Result.succeed(resolveLinks(`!${input.fileset}`)) : Result.fail(input)),
                    );
                    return { ...entry, read, excluded, loads: [...depsInputs, ...projectInputs, ...depsFilesets].length > 0 };
                });
            const configurations = targets.flatMap(({ node, target, configuration, id }) =>
                Record.collect({ '': {}, ...configuration.configurations }, (configurationName, options) => ({
                    node,
                    configuration,
                    id,
                    label: createTaskId(node.name, target, configurationName),
                    options,
                    outputs: getOutputsForTargetAndConfiguration({ project: node.name, target, configuration: configurationName }, {}, node).map(resolveLinks),
                })),
            );
            const writers = configurations
                .filter(({ configuration }) => configuration.cache === true || configuration.outputs !== undefined)
                .flatMap(({ node, configuration, id, label, outputs }) => {
                    const [exclusions, included] = Array.partition(outputs, Filter.fromPredicate(isExclusion));
                    return (included.length === 0 && outputs.length > 0 ? ['.'] : included).map((output) => ({ owner: id, project: node.name, label, cache: configuration.cache === true, base: literalFolder(output), patterns: [output === '.' ? '**' : output, ...exclusions] }));
                });
            const writersByFolder = Array.groupBy(writers, Struct.get('base'));
            const writersByLabel = Array.groupBy(writers, Struct.get('label'));
            const outputFolders = Array.dedupeWith(
                writers.filter(({ cache }) => cache),
                (first, next) => first.owner === next.owner && first.base === next.base,
            );
            const [insideFolders, outsideFolders] = Array.partition(outputFolders, (folder) => (isOutside(folder.base) ? Result.fail(folder) : Result.succeed(folder)));
            const labelsByTask = Array.groupBy(configurations, Struct.get('id'));
            const cwds = configurations.flatMap(({ node, configuration, label, options }) =>
                configuration.cache === true ? Option.toArray(decodeCwd({ ...configuration.options, ...options })).map((decoded) => ({ project: node.name, label, cwd: resolveNxTokensInOptions(decoded, node.data, `${label}.cwd`).cwd })) : [],
            );
            const defaultGraph = createTaskGraph(projectGraph, {}, Array.dedupe(targets.map(({ node }) => node.name)), Array.dedupe(targets.map(Struct.get('target'))), undefined, {});
            const taskGraphs = [
                defaultGraph,
                ...Array.dedupe(cachedTargets.flatMap(({ configuration }) => Record.keys(configuration.configurations ?? {}))).map((configurationName) => {
                    const configured = cachedTargets.filter(({ configuration }) => Object.hasOwn(configuration.configurations ?? {}, configurationName));
                    return createTaskGraph(projectGraph, {}, Array.dedupe(configured.map(({ node }) => node.name)), Array.dedupe(configured.map(Struct.get('target'))), configurationName, {});
                }),
            ];
            const tasks = new Map(taskGraphs.flatMap((graph) => Record.toEntries(graph.tasks)));
            const dependencies = Map.groupBy(
                taskGraphs.flatMap((graph) => Record.keys(graph.tasks).flatMap((id) => [...(graph.dependencies[id] ?? []), ...(graph.continuousDependencies[id] ?? [])].map((depended) => ({ id, depended: depended.id })))),
                Struct.get('id'),
            );
            const ownerOf = ({ project, target }: Task['target']) => createTaskId(project, target, undefined);
            const upstreamByTask = new Map<string, ReadonlySet<string>>();
            const upstream = (id: string) => upstreamByTask.getOrInsertComputed(id, () => new Set(Traversal.from([id], (depending) => (dependencies.get(depending) ?? []).map(Struct.get('depended'))).flatMap((depending) => Array.fromNullishOr(tasks.get(depending)).map(({ target }) => ownerOf(target)))));
            const cacheable = [...tasks.values()].filter(isCacheableTask);
            const cleaners = [...tasks.values()].filter((task) => getExecutorNameForTask(task, projectGraph) === CLEAN_EXECUTOR).map(({ target }) => ownerOf(target));
            const roots = createProjectRootMappings(projectGraph.nodes);
            const { allWorkspaceFiles, projectFiles, ignoredIndex } = yield* Effect.promise(() => getNxWorkspaceFilesFromContext(root, Object.fromEntries(roots), false)).pipe(Effect.flatMap(({ externalReferences }) => Effect.fromNullishOr(externalReferences)));
            const planner = new HashPlanner(nxJson, transformProjectGraphForRust(projectGraph));
            const inspector = new HashPlanInspector(allWorkspaceFiles, projectFiles, ignoredIndex, root);
            const hashPlans = new Map(taskGraphs.flatMap((graph) => Record.toEntries(inspector.inspectInputs(planner.getPlansReference(Record.values(graph.tasks).filter(isCacheableTask).map(Struct.get('id')), taskGraphReference(graph))))));
            const defaultTaskIds = new Map(Record.values(defaultGraph.tasks).map(({ id, target }) => [ownerOf(target), id]));
            const hashedTasks = cacheable.flatMap((task) => Array.fromNullishOr(hashPlans.get(task.id)).map((plan) => ({ ...plan, task, owner: ownerOf(task.target) })));
            const owners = new Map(new Set(hashPlans.values().flatMap(Struct.get('files'))).values().map((file) => [file, findProjectForPath(file, roots)] as const));
            const overlaps = Array.dedupeWith(
                insideFolders
                    .flatMap(({ owner, base }) => (writersByFolder[base] ?? []).filter((inner) => inner.owner === owner))
                    .flatMap((inner) =>
                        NxWorkspace.ancestorsOrSelf(inner.base)
                            .flatMap((folder) => writersByFolder[folder] ?? [])
                            .filter((outer) => outer.cache && outer.owner !== inner.owner && (outer.base !== inner.base || outer.owner < inner.owner) && sharesPath(outer.patterns, inner.patterns))
                            .map((outer) => ({ inner, outer })),
                    ),
                (first, next) => first.inner.owner === next.inner.owner && first.outer.owner === next.outer.owner && first.inner.base === next.inner.base && first.outer.base === next.outer.base,
            );
            const implementations = new Map<string, ReturnType<typeof Plugin.implementation>>();
            const installedPackages = new Set(Record.values(projectGraph.externalNodes ?? {}).map(({ data }) => data.packageName));
            const unhashed = hashedTasks.flatMap(({ task, files, external }) => {
                const target = projectGraph.nodes[task.target.project]?.data.targets?.[task.target.target];
                const configuredOptions: unknown = task.target.configuration === undefined ? undefined : target?.configurations?.[task.target.configuration];
                const hashed = new Set(files);
                const versions = new Set(external.map((name) => name.replace(/(?<=.)@[^\/@]+$/v, '')));
                return Array.dedupe([...Plugin.executors({ executor: target?.executor, options: { ...target?.options, ...(Predicate.isObject(configuredOptions) && configuredOptions) } }), ...Option.toArray(decodePolicy(target?.metadata?.['launch'])).map(Struct.get('module'))]).flatMap((name) => {
                    const { files: modules, packages } = implementations.getOrInsertComputed(name, () => Plugin.implementation({ workspaceRoot: root, specifier: name, isProject: (path) => roots.has(path) }));
                    const missing = [...modules.filter((file) => !hashed.has(file)).toSorted(), ...packages.filter((each) => installedPackages.has(each) && !versions.has('AllExternalDependencies') && !versions.has(`npm:${each}`))];
                    return missing.length === 0 ? [] : [{ sourceProject: task.target.project, message: `${task.id} runs ${name} and hashes no ${missing.join(', ')}, state every module and package it loads in its inputs` }];
                });
            });
            const { edges } = Plugin.imports({ workspaceRoot: root, files: [...owners.keys()].filter((file) => SCRIPT.test(file)), follow: true });
            const importers = Map.groupBy(
                edges.map(([from, to]) => ({ from: NxWorkspace.relativize(realRoot, realpathSync(from)), to: NxWorkspace.relativize(realRoot, to) })),
                Struct.get('to'),
            );
            const generated = Map.groupBy(
                [...importers.keys()].filter((path) => NxWorkspace.isWorkspacePath(path) && isGitIgnored(path)).flatMap((to) => Traversal.from([to], (path) => (importers.get(path) ?? []).map(Struct.get('from')), true).map((from) => ({ from, to }))),
                Struct.get('from'),
            );
            const producersByInput = new Map<string, readonly string[]>();
            const inputsByTask = new Map(cachedTargets.map((entry) => [entry.id, entry]));
            const unproduced = Array.dedupeWith(
                hashedTasks.flatMap(({ task, owner, files }) => {
                    const hashed = new Set(files);
                    const { read: declaredReads = [], loads = false } = inputsByTask.get(owner) ?? {};
                    const imported = files
                        .filter((file) => owners.get(file) === task.target.project)
                        .flatMap((file) => (generated.get(file) ?? []).filter(({ to }) => importers.get(to)?.some(({ from }) => hashed.has(from) && (loads || owners.get(from) === task.target.project)) === true).map(({ to }) => ({ read: escapeGlob(to), label: `${to} through ${file}` })));
                    const ignoredReads = declaredReads.filter(Struct.get('ignored')).map(({ fileset }) => ({ read: resolveLinks(fileset), label: fileset }));
                    return [...ignoredReads, ...imported].flatMap(({ read, label }) =>
                        producersByInput
                            .getOrInsertComputed(read, () => {
                                const folder = literalFolder(read);
                                return Array.dedupe(writers.filter(({ base, patterns }) => (NxWorkspace.isContained(posix.relative(base, folder)) || NxWorkspace.isContained(posix.relative(folder, base))) && sharesPath(patterns, [read])).map(Struct.get('owner')));
                            })
                            .filter((producer) => producer !== owner && !upstream(task.id).has(producer))
                            .map((producer) => ({ owner, producer, sourceProject: task.target.project, message: `${owner} reads ${label}, which ${producer} writes and no dependency of ${owner} runs, depend on ${producer}` })),
                    );
                }),
                (first, next) => first.owner === next.owner && first.producer === next.producer,
            ).map(Struct.pick(['sourceProject', 'message']));
            const hashedProjects = new Set([...hashedTasks.map(({ task }) => task.target.project), ...owners.values()]);
            const configStrings = [
                ...collectStrings(nxJson.namedInputs, 'nx.json.namedInputs').map(([path, text]) => ({ owner: { file: 'nx.json' }, path, text })),
                ...nodes
                    .filter(({ name }) => hashedProjects.has(name))
                    .flatMap(({ name, data }) =>
                        [
                            ...collectStrings(Struct.pick(data, ['tags', 'namedInputs']), name),
                            ...Record.collect(data.targets ?? {}, (target, configuration) =>
                                collectStrings({ ...Struct.pick(configuration, ['executor', 'command', 'outputs', 'options', 'configurations']), ...(configuration.cache === true && Struct.pick(configuration, ['inputs'])) }, createTaskId(name, target, undefined)),
                            ).flat(),
                        ].map(([path, text]) => ({ owner: { sourceProject: name }, path, text })),
                    ),
            ];
            const machineNames = new Set([hostname(), userInfo().username]);
            const variables = Array.dedupe(hashedTasks.flatMap(({ environment }) => environment));
            const values = yield* Config.all(Record.fromIterableWith(variables, (variable) => [variable, Config.option(Config.String(variable))])).pipe(Effect.provideService(ConfigProvider.ConfigProvider, ConfigProvider.fromEnv()));
            const machineValues = Record.filter(Record.getSomes(values), (value) => machineNames.has(value) || matchesMachinePath(value));
            const violations: ConformanceViolation[] = [
                ...cacheable.filter(({ id }) => cleaners.some((cleaner) => upstream(id).has(cleaner))).map(({ id, target }) => ({ sourceProject: target.project, message: `${id} is cached and runs or depends on a ${CLEAN_EXECUTOR} task, drop the cache or that dependsOn entry` })),
                ...insideFolders.filter(({ base }) => base === '.' || !isGitIgnored(base)).map(({ project, label, base }) => ({ sourceProject: project, message: `${label} writes ${base}, which git does not ignore, so a replay deletes workspace files there, write it under an ignored folder` })),
                ...overlaps.map(({ inner, outer }) => ({ sourceProject: outer.project, message: `${outer.label} writes ${outer.base}, which holds ${inner.base} of ${inner.label}` })),
                ...unhashed,
                ...unproduced,
                ...cachedTargets.flatMap(({ node, id, read }) => {
                    const hashed = new Set(hashPlans.get(defaultTaskIds.get(id) ?? id)?.files);
                    return read
                        .filter(({ fileset }) => !GLOB_SYNTAX.test(fileset))
                        .map(({ fileset, ignored }) => ({ fileset, ignored, file: posix.normalize(unescapeGlob(fileset)) }))
                        .filter(({ fileset, ignored, file }) => !hashed.has(file) && !isOutside(fileset) && tree.isFile(file) && (ignored || !isGitIgnored(file)))
                        .map(({ file }) => ({ sourceProject: node.name, message: `${id} states ${file} and an exclusion among its inputs drops it, scope that exclusion to the files it belongs to` }));
                }),
                ...configStrings.filter(({ text }) => matchesMachinePath(text)).map(({ owner, path, text }) => ({ ...owner, message: `${path} holds ${text}, which names a folder of this machine, state it relative to {workspaceRoot} or {projectRoot}` })),
                ...outsideFolders.map(({ project, label, base }) => ({ sourceProject: project, message: `${label} writes ${base} outside the workspace, write it under an ignored folder inside` })),
                ...cachedTargets.flatMap(({ node, id, read }) =>
                    read
                        .map(Struct.get('fileset'))
                        .filter(isOutside)
                        .map((fileset) => ({ sourceProject: node.name, message: `${id} hashes ${fileset} outside the workspace, move it inside` })),
                ),
                ...cwds.filter(({ cwd }) => isOutside(cwd)).map(({ project, label, cwd }) => ({ sourceProject: project, message: `${label} runs in ${cwd} outside the workspace, run it inside` })),
                ...cachedTargets.flatMap(({ node, id, read, excluded }) =>
                    (labelsByTask[id] ?? []).flatMap(({ label, outputs }) => {
                        const files = hashPlans.get(label)?.files ?? hashPlans.get(defaultTaskIds.get(id) ?? id)?.files ?? [];
                        const captured = matchOutputPaths(outputs, files);
                        const outputFiles = files.filter((file, index) => captured[index] === true && isGitIgnored(file));
                        return Array.dedupeWith(writersByLabel[label] ?? [], (first, next) => first.base === next.base)
                            .filter(({ base }) => base !== '.' && isGitIgnored(base))
                            .flatMap(({ base, patterns }) =>
                                Array.match(
                                    outputFiles.filter((file) => NxWorkspace.isContained(posix.relative(base, file))),
                                    {
                                        onEmpty: () => read.filter(({ fileset, ignored }) => (ignored || NxWorkspace.isContained(posix.relative(base, literalFolder(fileset)))) && sharesPath(patterns, [resolveLinks(fileset), ...(ignored ? [] : excluded)])).map(Struct.get('fileset')),
                                        onNonEmpty: Function.identity<readonly string[]>,
                                    },
                                ).map((input) => ({ sourceProject: node.name, message: `${label} hashes ${input} inside its own output ${base}, exclude outputs from its inputs` })),
                            );
                    }),
                ),
                ...hashedTasks.flatMap(({ task: { id, target }, environment }) =>
                    Record.toEntries(Struct.pick(machineValues, Array.dedupe(environment))).map(([variable, value]) => ({ sourceProject: target.project, message: `${id} hashes ${variable}=${value}, which names this machine or one of its folders, drop it from the inputs` })),
                ),
            ];
            return { severity: 'high' as const, details: { violations } };
        }).pipe(Effect.runPromise),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default rule;
