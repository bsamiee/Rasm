import { realpathSync } from 'node:fs';
import { homedir, tmpdir } from 'node:os';
import { posix, relative, resolve } from 'node:path';
import { createConformanceRule } from '@nx/conformance';
import { escapeGlob, getOutputsForTargetAndConfiguration, readNxJson } from '@nx/devkit';
import { createProjectRootMappings, createTaskId, findProjectForPath, getExecutorNameForTask, getTargetInputs, getWorkspacePackagesFromGraph, isCacheableTask, parseExecutor, resolveNxTokensInOptions } from '@nx/devkit/internal';
import { execute } from '@rasm/nx/executors/clean';
import nx from '@rasm/nx/package.json' with { type: 'json' };
import { Array, Config, ConfigProvider, Effect, Function, Graph, Match, Option, Predicate, pipe, Record, Result, Schema, Struct } from 'effect';
import { HashPlanInspector, HashPlanner } from 'nx/src/native';
import { transformProjectGraphForRust } from 'nx/src/native/transform-objects';
import { createTaskGraph } from 'nx/src/tasks-runner/create-task-graph';
import { createAncestorAwareIgnoreChecker, createIgnoreChainResolver } from 'nx/src/utils/ignore';
import { isContainedRelativePath } from 'nx/src/utils/path';
import { ancestorDirectories } from 'nx/src/utils/registry-config/utils';
import { getNxWorkspaceFilesFromContext } from 'nx/src/utils/workspace-context';

// --- [MODELS] --------------------------------------------------------------------------

const RunOptions = Schema.Struct({ cwd: Schema.String });
const CleanOptions = execute.options.mapFields(Struct.pick(['targets']));
const cleaner = `${nx.name}:clean`;

// --- [OPERATIONS] ----------------------------------------------------------------------

const strings = (value: unknown, at: string): readonly (readonly [at: string, text: string])[] =>
    Match.value(value).pipe(
        Match.when(Predicate.isObjectOrArray, (held) => Object.entries(held).flatMap(([key, inner]) => strings(inner, `${at}.${key}`))),
        Match.when(Predicate.isString, (text) => [[at, text] as const]),
        Match.orElse(() => []),
    );

const findFolder = (output: string) =>
    Array.take(
        ancestorDirectories(posix.join(output, '*')).filter((at) => escapeGlob(at) === at),
        1,
    );

// --- [COMPOSITION] ---------------------------------------------------------------------

export default createConformanceRule({
    name: 'tasks',
    category: 'reliability',
    description: `Keeps each output of a cached target, under each configuration, in a folder the .gitignore files ignore and apart from the outputs of every other cached target, as a replay deletes and restores it; names every cached target declaring outputs in the targets of a ${cleaner} target of its project, as a clean run removes those alone, and keeps every cached task from running or depending on a ${cleaner} task, as a replay skips or undoes its deletion; has every cached task running an executor of a workspace project hash a file of that project, as Nx hashes no file of a workspace executor; and keeps a path under the checkout, home, or temporary folder, spelled as Node names it or as its symlinks resolve, out of the inputs of every cached target, the configuration of every project a cached task hashes, and every variable a cached task hashes, and a path outside the workspace out of the input filesets, outputs, working folder, and hashed variables of every cached target, as one remote cache serves every runner`,
    implementation: ({ tree, projectGraph }) =>
        Effect.gen(function* () {
            const { root } = tree;
            const spelled = Array.dedupe([root, homedir(), tmpdir()].flatMap((folder) => [folder, realpathSync(folder)]));
            const machine = new RegExp(`(?<![\\w.~{}$/-])(?:${spelled.map(RegExp.escape).join('|')})(?![\\w.-])`, 'u');
            const outside = (path: string) => !isContainedRelativePath(relative(root, resolve(root, path)));
            const ignored = createAncestorAwareIgnoreChecker(createIgnoreChainResolver((path) => tree.read(path, 'utf-8'), ['.gitignore'], true));
            const nxJson = readNxJson(tree) ?? {};
            const nodes = Object.values(projectGraph.nodes);
            const declared = nodes.flatMap((node) => Record.collect(node.data.targets ?? {}, (target, configuration) => ({ node, target, configuration, id: createTaskId(node.name, target, undefined) })));
            const cached = declared.filter(({ configuration }) => configuration.cache === true);
            const configured = cached.flatMap(({ node, target, configuration, id }) => Record.collect({ '': {}, ...configuration.configurations }, (named, options) => ({ node, target, configuration, id, label: createTaskId(node.name, target, named), options })));
            const bases = configured.flatMap(({ node, target, id, label, options }) =>
                getOutputsForTargetAndConfiguration({ project: node.name, target }, options, node)
                    .filter((output) => !output.startsWith('!'))
                    .flatMap(findFolder)
                    .map((base) => ({ owner: id, project: node.name, label, base })),
            );
            const writers = Array.groupBy(bases, Struct.get('base'));
            const removed = new Set(
                declared
                    .filter(({ configuration }) => configuration.executor === cleaner)
                    .flatMap(({ node, configuration }) =>
                        Option.toArray(Schema.decodeUnknownOption(CleanOptions)(configuration.options))
                            .flatMap(({ targets }) => targets)
                            .map((target) => createTaskId(node.name, target, undefined)),
                    ),
            );
            const graph = createTaskGraph(projectGraph, {}, Array.dedupe(declared.map(({ node }) => node.name)), Array.dedupe(declared.map(({ target }) => target)), undefined, {});
            const tasks = Object.values(graph.tasks);
            const cacheable = tasks.filter(isCacheableTask);
            const roots = createProjectRootMappings(projectGraph.nodes);
            const { externalReferences } = yield* Effect.promise(() => getNxWorkspaceFilesFromContext(root, Object.fromEntries(roots), false));
            const { allWorkspaceFiles, projectFiles } = yield* Effect.fromNullishOr(externalReferences);
            const plans = new HashPlanInspector(allWorkspaceFiles, projectFiles, root).inspectInputs(new HashPlanner(nxJson, transformProjectGraphForRust(projectGraph)).getPlansReference(cacheable.map(Struct.get('id')), graph));
            const inspected = yield* Effect.forEach(cacheable, (task) => Effect.map(Effect.fromNullishOr(plans[task.id]), ({ files, environment }) => ({ task, files, environment })));
            const owners = new Map(new Set(inspected.flatMap(({ files }) => files)).values().map((file) => [file, findProjectForPath(file, roots)] as const));
            const hashed = new Set<string | null>([...cacheable.map(({ target }) => target.project), ...owners.values()]);
            const packages = getWorkspacePackagesFromGraph(projectGraph);
            const texts = nodes
                .filter(({ name }) => hashed.has(name))
                .flatMap(({ name, data }) =>
                    [
                        ...strings(Struct.pick(data, ['tags', 'namedInputs']), name),
                        ...Record.collect(data.targets ?? {}, (target, configuration) => strings({ ...Struct.pick(configuration, ['executor', 'outputs', 'options', 'configurations']), ...(configuration.cache === true && Struct.pick(configuration, ['inputs'])) }, createTaskId(name, target, undefined))).flat(),
                    ].map(([at, text]) => ({ project: name, at, text })),
                );
            const indexes = new Map(tasks.map(({ id }, index) => [id, index]));
            const cleaning = tasks.flatMap((task, index) => (getExecutorNameForTask(task, projectGraph) === cleaner ? [index] : []));
            const dependencies = Graph.fromSnapshot({
                type: 'directed',
                nodes: tasks.map((data, index) => ({ index, data })),
                edges: tasks.flatMap(({ id }, source) => [...(graph.dependencies[id] ?? []), ...(graph.continuousDependencies[id] ?? [])].flatMap((edge) => Array.fromNullishOr(indexes.get(edge.id))).map((target) => ({ source, target, data: undefined }))).map((edge, index) => ({ ...edge, index })),
            });
            const found = [
                ...Array.filterMap(Graph.values(Graph.dfs(dependencies, { start: cleaning, direction: 'incoming' })), ({ id, cache, target }) =>
                    cache ? Result.succeed({ sourceProject: target.project, message: `${id} is cached and runs or depends on a ${cleaner} task, so a replay skips or undoes its deletion, drop the cache or that dependsOn entry` }) : Result.failVoid,
                ),
                ...bases
                    .filter(({ base }) => isContainedRelativePath(base) && (base === '.' || !(ignored.isIgnoredDirectory(base) || ignored.isIgnoredFile(base))))
                    .map(({ project, label, base }) => ({ sourceProject: project, message: `${label} writes ${base}, which git does not ignore, so a replay deletes workspace files there, write it under an ignored folder` })),
                ...bases.flatMap((inner) =>
                    ancestorDirectories(posix.join(inner.base, '*'))
                        .filter((folder) => isContainedRelativePath(posix.relative(folder, inner.base)))
                        .flatMap((folder) => writers[folder] ?? [])
                        .filter((outer) => outer.owner !== inner.owner)
                        .map((outer) => ({ sourceProject: outer.project, message: `${outer.label} writes ${outer.base}, which holds ${inner.base} of ${inner.label}` })),
                ),
                ...Record.collect(
                    Array.groupBy(
                        bases.filter(({ owner }) => !removed.has(owner)),
                        Struct.get('owner'),
                    ),
                    (owner, [{ project }]) => ({
                        sourceProject: project,
                        message: `${owner} is cached and declares outputs no ${cleaner} target of ${project} names in its targets, so no clean run removes them, name it in one`,
                    }),
                ),
                ...inspected
                    .map(({ task, files }) => ({ task, reached: new Set(files.map((file) => owners.get(file))) }))
                    .flatMap(({ task, reached }) =>
                        pipe(
                            getExecutorNameForTask(task, projectGraph),
                            parseExecutor,
                            ([provider]) => Option.fromUndefinedOr(packages.get(provider)),
                            Option.filter(({ name }) => !reached.has(name)),
                            Option.toArray,
                        ).map(({ name }) => ({ sourceProject: task.target.project, message: `${task.id} runs an executor of ${name} and hashes no file of ${name}, so its cached result outlives every change to that executor, state the modules it loads in its inputs` })),
                    ),
                ...texts.filter(({ text }) => machine.test(text)).map(({ project, at, text }) => ({ sourceProject: project, message: `${at} holds ${text}, which names a folder of this machine, state it relative to {workspaceRoot} or {projectRoot}` })),
                ...bases.filter(({ base }) => outside(base)).map(({ project, label, base }) => ({ sourceProject: project, message: `${label} writes ${base} outside the workspace, which no other runner holds, write it under an ignored folder inside` })),
                ...cached.flatMap(({ node, target, id }) =>
                    resolveNxTokensInOptions(
                        getTargetInputs(nxJson, node, target).selfInputs.filter((fileset) => !fileset.startsWith('!')),
                        node.data,
                        `${id}.inputs`,
                    )
                        .filter(outside)
                        .map((fileset) => ({ sourceProject: node.name, message: `${id} hashes ${fileset} outside the workspace, which matches no file Nx hashes, move it inside` })),
                ),
                ...configured.flatMap(({ node, configuration, label, options }) =>
                    Option.toArray(Schema.decodeUnknownOption(RunOptions)({ ...configuration.options, ...options }))
                        .map((located) => resolveNxTokensInOptions(located, node.data, `${label}.cwd`).cwd)
                        .filter(outside)
                        .map((cwd) => ({ sourceProject: node.name, message: `${label} runs in ${cwd} outside the workspace, which no other runner holds, run it inside` })),
                ),
            ];
            const named = yield* Effect.filterMapEffect(
                inspected.flatMap(({ task: { id, target }, environment }) => environment.map((variable) => ({ id, project: target.project, variable }))),
                ({ id, project, variable }) =>
                    Config.option(Config.String(variable)).pipe(
                        Config.map(Option.filter((held) => machine.test(held) || outside(held))),
                        Config.map(Result.fromOption(Function.constVoid)),
                        Config.map(Result.map((held) => ({ sourceProject: project, message: `${id} hashes ${variable}=${held}, which names a folder of this machine or a path outside the workspace, so no other runner shares its cache entry, drop it from the inputs` }))),
                    ),
            ).pipe(Effect.provideService(ConfigProvider.ConfigProvider, ConfigProvider.fromEnv()));
            return { severity: 'high' as const, details: { violations: [...found, ...named] } };
        }).pipe(Effect.runPromise),
});
