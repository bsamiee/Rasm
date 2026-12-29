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
        Match.when(Predicate.isObjectOrArray, (entries) => Object.entries(entries).flatMap(([key, inner]) => collectStrings(inner, `${path}.${key}`))),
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

// --- [COMPOSITION] ---------------------------------------------------------------------

const rule = createConformanceRule({
    name: 'tasks',
    category: 'reliability',
    description:
        'Checks cacheable tasks in every configuration for clean dependencies, untracked or overlapping outputs, workspace containment, hashing of every module and package an executor or its steps load, inputs an exclusion drops, generated files read without their producer, self-output contamination, and machine-specific paths and environment values.',
    implementation: ({ tree, projectGraph }) =>
        Effect.gen(function* () {
            const { root } = tree;
            const includedPaths = new Map<string, NFA>();
            const complements = new Map<string, DFA>();
            const paths = (pattern: string) => includedPaths.getOrInsertComputed(pattern, globAutomaton);
            const sharesPath = (left: readonly string[], right: readonly string[]) => {
                const excluded = [...left, ...right].filter(isExclusion).map((pattern) =>
                    complements.getOrInsertComputed(pattern, (key) => {
                        const allowed = DFA.fromFA(paths(key.slice(1)));
                        allowed.complement();
                        return allowed;
                    }),
                );
                const includes = right.filter(Predicate.not(isExclusion));
                return left.some((first) => !isExclusion(first) && includes.some((second) => !excluded.reduce((shared, allowed) => NFA.fromIntersection(shared, allowed), NFA.fromIntersection(paths(first), paths(second))).isEmpty));
            };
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
            const targets = nodes.flatMap(NxWorkspace.targets);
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
            const configurations = targets
                .filter(({ configuration }) => configuration.cache === true || configuration.outputs !== undefined)
                .flatMap(({ node, configuration, id, variants }) =>
                    variants.map((variant) => {
                        const name = variant.configuration ?? '';
                        const label = createTaskId(node.name, variant.target, name);
                        const outputs = getOutputsForTargetAndConfiguration({ ...variant, configuration: name }, {}, node).map(resolveLinks);
                        const [exclusions, included] = Array.partition(outputs, Filter.fromPredicate(isExclusion));
                        const folders = Array.groupBy(included.length === 0 && exclusions.length > 0 ? ['.'] : included, literalFolder);
                        const cache = configuration.cache === true;
                        const writes = Record.collect(folders, (base, patterns) => ({ owner: id, project: node.name, label, cache, base, patterns: [...patterns.map((output) => (output === '.' ? '**' : output)), ...exclusions] }));
                        const cwd = cache ? Option.map(decodeCwd({ ...configuration.options, ...configuration.configurations?.[name] }), (decoded) => resolveNxTokensInOptions(decoded, node.data, `${label}.cwd`).cwd) : Option.none();
                        return { id, label, project: node.name, outputs, writes, cwd };
                    }),
                );
            const writers = configurations.flatMap(Struct.get('writes'));
            const writersByFolder = Array.groupBy(writers, Struct.get('base'));
            const outputFolders = Array.dedupeWith(
                writers.filter(({ cache }) => cache),
                (first, next) => first.owner === next.owner && first.base === next.base,
            );
            const [outsideFolders, insideFolders] = Array.partition(
                outputFolders,
                Filter.fromPredicate(({ base }) => isOutside(base)),
            );
            const labelsByTask = Array.groupBy(configurations, Struct.get('id'));
            const graphFor = (entries: typeof targets, configuration?: string) => createTaskGraph(projectGraph, {}, Array.dedupe(entries.map(({ node }) => node.name)), Array.dedupe(entries.map(Struct.get('target'))), configuration, {});
            const defaultGraph = graphFor(targets);
            const configured = Array.groupBy(
                cachedTargets.flatMap((entry) => entry.variants.flatMap(({ configuration }) => (configuration === undefined ? [] : [{ entry, configuration }]))),
                Struct.get('configuration'),
            );
            const taskGraphs = [defaultGraph, ...Record.collect(configured, (name, group) => graphFor(group.map(Struct.get('entry')), name))];
            const tasks = new Map(taskGraphs.flatMap((graph) => Record.toEntries(graph.tasks)));
            const taskLinks = Traversal(
                [...tasks.keys()],
                taskGraphs.flatMap(({ dependencies, continuousDependencies }) => [dependencies, continuousDependencies].flatMap((edges) => Record.toEntries(edges).flatMap(([from, links]) => links.map(({ id }) => [from, id] as const)))),
            );
            const ownerOf = ({ project, target }: Task['target']) => createTaskId(project, target, undefined);
            const upstream = Function.memoize(({ id }: Task) => new Set(Array.flatMapNullishOr(taskLinks.reachable([id]), (key) => tasks.get(key)).map(({ target }) => ownerOf(target))));
            const cacheable = [...tasks.values()].filter(isCacheableTask);
            const cleaners = new Set(
                tasks
                    .values()
                    .filter((task) => getExecutorNameForTask(task, projectGraph) === CLEAN_EXECUTOR)
                    .map(({ target }) => ownerOf(target)),
            );
            const roots = createProjectRootMappings(projectGraph.nodes);
            const { allWorkspaceFiles, projectFiles, ignoredIndex } = yield* Effect.promise(() => getNxWorkspaceFilesFromContext(root, Object.fromEntries(roots), false)).pipe(Effect.flatMap(({ externalReferences }) => Effect.fromNullishOr(externalReferences)));
            const planner = new HashPlanner(nxJson, transformProjectGraphForRust(projectGraph));
            const inspector = new HashPlanInspector(allWorkspaceFiles, projectFiles, ignoredIndex, root);
            const hashPlans = new Map(taskGraphs.flatMap((graph) => Record.toEntries(inspector.inspectInputs(planner.getPlansReference(Record.values(graph.tasks).filter(isCacheableTask).map(Struct.get('id')), taskGraphReference(graph))))));
            const membership = Function.memoize((files: readonly string[]) => new Set(files));
            const defaultTaskIds = new Map(Record.values(defaultGraph.tasks).map(({ id, target }) => [ownerOf(target), id]));
            const defaultPlan = (id: string) => hashPlans.get(defaultTaskIds.get(id) ?? id);
            const hashedTasks = cacheable.flatMap((task) => Array.fromNullishOr(hashPlans.get(task.id)).map((plan) => ({ ...plan, task, owner: ownerOf(task.target), hashed: membership(plan.files) })));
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
            const unhashed = hashedTasks.flatMap(({ task, hashed, external }) => {
                const target = projectGraph.nodes[task.target.project]?.data.targets?.[task.target.target];
                const configuredOptions: unknown = task.target.configuration === undefined ? undefined : target?.configurations?.[task.target.configuration];
                const versions = new Set(external.map((name) => name.replace(/(?<=.)@[^\/@]+$/v, '')));
                return Array.dedupe([...Plugin.executors({ executor: target?.executor, options: { ...target?.options, ...(Predicate.isObject(configuredOptions) && configuredOptions) } }), ...Option.toArray(decodePolicy(target?.metadata?.['launch'])).map(Struct.get('module'))]).flatMap((name) => {
                    const { files, packages } = implementations.getOrInsertComputed(name, () => Plugin.implementation({ workspaceRoot: root, specifier: name, isProject: (path) => roots.has(path) }));
                    const missing = [...files.filter((file) => !hashed.has(file)).toSorted(), ...packages.filter((each) => installedPackages.has(each) && !versions.has('AllExternalDependencies') && !versions.has(`npm:${each}`))];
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
                hashedTasks.flatMap(({ task, owner, files, hashed }) => {
                    const { read = [], loads = false } = inputsByTask.get(owner) ?? {};
                    const imported = files
                        .filter((file) => owners.get(file) === task.target.project)
                        .flatMap((file) => (generated.get(file) ?? []).filter(({ to }) => importers.get(to)?.some(({ from }) => hashed.has(from) && (loads || owners.get(from) === task.target.project)) === true).map(({ to }) => ({ pattern: escapeGlob(to), label: `${to} through ${file}` })));
                    const ignoredReads = read.filter(Struct.get('ignored')).map(({ fileset }) => ({ pattern: resolveLinks(fileset), label: fileset }));
                    return [...ignoredReads, ...imported].flatMap(({ pattern, label }) =>
                        producersByInput
                            .getOrInsertComputed(pattern, () => {
                                const folder = literalFolder(pattern);
                                return Array.dedupe(writers.filter(({ base, patterns }) => (NxWorkspace.isContained(posix.relative(base, folder)) || NxWorkspace.isContained(posix.relative(folder, base))) && sharesPath(patterns, [pattern])).map(Struct.get('owner')));
                            })
                            .filter((producer) => producer !== owner && !upstream(task).has(producer))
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
                ...cacheable.filter((task) => !cleaners.isDisjointFrom(upstream(task))).map(({ id, target }) => ({ sourceProject: target.project, message: `${id} is cached and runs or depends on a ${CLEAN_EXECUTOR} task, drop the cache or that dependsOn entry` })),
                ...insideFolders.filter(({ base }) => base === '.' || !isGitIgnored(base)).map(({ project, label, base }) => ({ sourceProject: project, message: `${label} writes ${base}, which git does not ignore, so a replay deletes workspace files there, write it under an ignored folder` })),
                ...overlaps.map(({ inner, outer }) => ({ sourceProject: outer.project, message: `${outer.label} writes ${outer.base}, which holds ${inner.base} of ${inner.label}` })),
                ...unhashed,
                ...unproduced,
                ...cachedTargets.flatMap(({ node, id, read }) => {
                    const hashed = UndefinedOr.map(defaultPlan(id), ({ files }) => membership(files));
                    return read
                        .filter(({ fileset }) => !GLOB_SYNTAX.test(fileset))
                        .map(({ fileset, ignored }) => ({ fileset, ignored, file: posix.normalize(unescapeGlob(fileset)) }))
                        .filter(({ fileset, ignored, file }) => hashed?.has(file) !== true && !isOutside(fileset) && tree.isFile(file) && (ignored || !isGitIgnored(file)))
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
                ...configurations.flatMap(({ project, label, cwd }) =>
                    Option.toArray(cwd)
                        .filter(isOutside)
                        .map((path) => ({ sourceProject: project, message: `${label} runs in ${path} outside the workspace, run it inside` })),
                ),
                ...cachedTargets.flatMap(({ node, id, read, excluded }) =>
                    (labelsByTask[id] ?? []).flatMap(({ label, outputs, writes }) => {
                        const files = (hashPlans.get(label) ?? defaultPlan(id))?.files ?? [];
                        const captured = matchOutputPaths(outputs, files);
                        const outputFiles = files.filter((file, index) => captured[index] === true && isGitIgnored(file));
                        return writes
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
