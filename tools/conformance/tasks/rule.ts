import { realpathSync } from 'node:fs';
import { homedir, tmpdir } from 'node:os';
import { isAbsolute, posix, resolve } from 'node:path';
import { createConformanceRule } from '@nx/conformance';
import { getOutputsForTargetAndConfiguration, readNxJson } from '@nx/devkit';
import { createTaskId, getExecutorNameForTask, getTargetInputs, getWorkspacePackagesFromGraph, isCacheableTask, parseExecutor, resolveNxTokensInOptions } from '@nx/devkit/internal';
import { Clean } from '@rasm/nx/executors/clean';
import { above, below, EXECUTORS, inside } from '@rasm/nx/inference';
import { Array, Config, ConfigProvider, Effect, Function, Graph, Match, Option, Predicate, pipe, Record, Result, Schema, Struct } from 'effect';
import { getInputs } from 'nx/src/hasher/task-hasher';
import { HashPlanner } from 'nx/src/native';
import { transformProjectGraphForRust } from 'nx/src/native/transform-objects';
import { createTaskGraph } from 'nx/src/tasks-runner/create-task-graph';
import { createGitIgnoreChecker } from 'nx/src/utils/ignore';

// --- [CONSTANTS] -----------------------------------------------------------------------

const GLOBBED = /\/[^/]*[*?[{].*$/u;
const CONFIGURATION = /^(?<project>.+):ProjectConfiguration$/u;

// --- [MODELS] --------------------------------------------------------------------------

const Located = Schema.Struct({ cwd: Schema.String });
const Cleaned = Clean.mapFields(Struct.pick(['targets']));

// --- [OPERATIONS] ----------------------------------------------------------------------

const strings = (value: unknown, at: string): readonly (readonly [at: string, text: string])[] =>
    Match.value(value).pipe(
        Match.when(Predicate.isObjectOrArray, (held) => Object.entries(held).flatMap(([key, inner]) => strings(inner, `${at}.${key}`))),
        Match.when(Predicate.isString, (text) => [[at, text] as const]),
        Match.orElse(() => []),
    );

// --- [COMPOSITION] ---------------------------------------------------------------------

export default createConformanceRule({
    name: 'tasks',
    category: 'reliability',
    description: `Keeps each output of a cached target, under each configuration, in a folder git ignores and apart from the outputs of every other cached target, as a replay deletes and restores it; names every cached target declaring outputs in the targets of a ${EXECUTORS.clean} target of its project, as a clean run removes those alone, and keeps every cached task from depending on a ${EXECUTORS.clean} task; has every cached task running an executor of a workspace project hash an input of that project, as Nx hashes executor files for @nx and @nrwl executors alone; and keeps a path under the checkout, home, or temporary folder, spelled as Node names it or as its symlinks resolve, out of the inputs of every cached target, the configuration of every project a cached task hashes, and every variable a cached task hashes, and a path outside the workspace out of the input filesets, outputs, working folder, and hashed variables of every cached target, as one remote cache serves every runner`,
    implementation: ({ tree, projectGraph }) => {
        const { root } = tree;
        const spelled = Array.dedupe([root, homedir(), tmpdir()].flatMap((folder) => [folder, realpathSync(folder)]));
        const machine = new RegExp(`(?<![\\w.~{}$/-])(?:${spelled.map(RegExp.escape).join('|')})(?![\\w.-])`, 'u');
        const outside = (path: string) => !inside(root)(resolve(root, path));
        const ignored = createGitIgnoreChecker(tree);
        const nxJson = readNxJson(tree) ?? {};
        const nodes = Object.values(projectGraph.nodes);
        const declared = nodes.flatMap((node) => Record.collect(node.data.targets ?? {}, (target, configuration) => ({ node, target, configuration })));
        const cached = declared.filter(({ configuration }) => configuration.cache === true);
        const configured = cached.flatMap(({ node, target, configuration }) => Record.collect({ '': {}, ...configuration.configurations }, (named, options) => ({ node, target, configuration, label: createTaskId(node.name, target, named), options })));
        const bases = pipe(
            configured,
            Array.flatMap(({ node, target, label, options }) => getOutputsForTargetAndConfiguration({ project: node.name, target }, options, node).map((output) => ({ owner: `${node.name}:${target}`, project: node.name, label, base: posix.normalize(output.replace(GLOBBED, '')).replace(/\/$/u, '') }))),
            Array.filter(({ base }) => !base.startsWith('!')),
        );
        const writers = Array.groupBy(bases, Struct.get('base'));
        const removed = new Set(
            declared.filter(({ configuration }) => configuration.executor === EXECUTORS.clean).flatMap(({ node, configuration }) => Option.toArray(Schema.decodeUnknownOption(Cleaned)(configuration.options)).flatMap(({ targets }) => targets.map((target) => createTaskId(node.name, target, undefined)))),
        );
        const graph = createTaskGraph(projectGraph, {}, Array.dedupe(declared.map(({ node }) => node.name)), Array.dedupe(declared.map(({ target }) => target)), undefined, {});
        const tasks = Object.values(graph.tasks);
        const cacheable = tasks.filter(isCacheableTask);
        const plans = new HashPlanner(nxJson, transformProjectGraphForRust(projectGraph)).getPlans(cacheable.map(Struct.get('id')), graph);
        const configurations = Record.map(plans, (instructions) => new Set(Array.filterMap(instructions, (instruction) => Result.fromNullishOr(CONFIGURATION.exec(instruction)?.groups?.['project'], Function.constVoid))));
        const hashed = Object.values(configurations).reduce((all, held) => all.union(held), new Set<string>());
        const packages = getWorkspacePackagesFromGraph(projectGraph);
        const texts = nodes
            .filter(({ name }) => hashed.has(name))
            .flatMap(({ name, data }) =>
                [
                    ...strings(Struct.pick(data, ['tags', 'namedInputs']), name),
                    ...Record.collect(data.targets ?? {}, (target, configuration) => strings({ ...Struct.pick(configuration, ['executor', 'outputs', 'options', 'configurations']), ...(configuration.cache === true && Struct.pick(configuration, ['inputs'])) }, `${name}:${target}`)).flat(),
                ].map(([at, text]) => ({ project: name, at, text })),
            );
        const indexes = new Map(tasks.map(({ id }, index) => [id, index]));
        const cleaning = new Set(tasks.flatMap((task, index) => (getExecutorNameForTask(task, projectGraph) === EXECUTORS.clean ? [index] : [])));
        const dependencies = Graph.fromSnapshot({
            type: 'directed',
            nodes: tasks.map((data, index) => ({ index, data })),
            edges: tasks.flatMap(({ id }, source) => [...(graph.dependencies[id] ?? []), ...(graph.continuousDependencies[id] ?? [])].flatMap((edge) => Array.fromNullishOr(indexes.get(edge.id)).map((target) => ({ source, target, data: undefined })))).map((edge, index) => ({ ...edge, index })),
        });
        const found = [
            ...Array.filterMap(Graph.entries(Graph.dfs(dependencies, { start: [...cleaning], direction: 'incoming' })), ([index, { id, cache, target }]) =>
                cache && !cleaning.has(index) ? Result.succeed({ sourceProject: target.project, message: `${id} is cached and depends on a ${EXECUTORS.clean} task, which deletes outputs before every replay, drop that dependsOn entry` }) : Result.failVoid,
            ),
            ...bases
                .filter(({ base }) => !isAbsolute(base) && inside('.')(base) && !(below('.')(base) && (ignored.isIgnoredDirectory(base) || ignored.isIgnoredFile(base))))
                .map(({ project, label, base }) => ({ sourceProject: project, message: `${label} writes ${base}, which git does not ignore, so a replay deletes workspace files there, write it under an ignored folder` })),
            ...bases.flatMap((inner) =>
                above(inner.base)
                    .filter((folder) => inside(folder)(inner.base))
                    .flatMap((folder) => writers[folder] ?? [])
                    .filter((outer) => outer.owner !== inner.owner)
                    .map((outer) => ({ sourceProject: outer.project, message: `${outer.label} writes ${outer.base}, which holds ${inner.base} of ${inner.label}` })),
            ),
            ...cached
                .filter(({ node, target, configuration: { outputs = [] } }) => Array.isReadonlyArrayNonEmpty(outputs) && !removed.has(createTaskId(node.name, target, undefined)))
                .map(({ node, target }) => ({ sourceProject: node.name, message: `${node.name}:${target} is cached and declares outputs no ${EXECUTORS.clean} target of ${node.name} names in its targets, so no clean run removes them, name it in one` })),
            ...cacheable.flatMap((task) =>
                pipe(
                    getExecutorNameForTask(task, projectGraph),
                    parseExecutor,
                    ([provider]) => Option.fromUndefinedOr(packages.get(provider)),
                    Option.filter(({ name }) => configurations[task.id]?.has(name) !== true),
                    Option.toArray,
                ).map(({ name }) => ({ sourceProject: task.target.project, message: `${task.id} runs an executor of ${name} and hashes no input of ${name}, so its cached result outlives every change to that executor, name ${name} in the projects of one of its inputs` })),
            ),
            ...texts.filter(({ text }) => machine.test(text)).map(({ project, at, text }) => ({ sourceProject: project, message: `${at} holds ${text}, which names a folder of this machine, state it relative to {workspaceRoot} or {projectRoot}` })),
            ...bases.filter(({ base }) => outside(base)).map(({ project, label, base }) => ({ sourceProject: project, message: `${label} writes ${base} outside the workspace, which no other runner holds, write it under an ignored folder inside` })),
            ...cached.flatMap(({ node, target }) =>
                resolveNxTokensInOptions(
                    getTargetInputs(nxJson, node, target).selfInputs.filter((fileset) => !fileset.startsWith('!')),
                    node.data,
                    `${node.name}:${target}.inputs`,
                )
                    .filter(outside)
                    .map((fileset) => ({ sourceProject: node.name, message: `${node.name}:${target} hashes ${fileset} outside the workspace, which matches no file Nx hashes, move it inside` })),
            ),
            ...configured.flatMap(({ node, configuration, label, options }) =>
                Option.toArray(Schema.decodeUnknownOption(Located)({ ...configuration.options, ...options }))
                    .map((located) => resolveNxTokensInOptions(located, node.data, `${label}.cwd`).cwd)
                    .filter(outside)
                    .map((cwd) => ({ sourceProject: node.name, message: `${label} runs in ${cwd} outside the workspace, which no other runner holds, run it inside` })),
            ),
        ];
        const variables = cacheable.flatMap((task) => Array.filterMap(getInputs(task, projectGraph, nxJson).selfInputs, (input) => ('env' in input ? Result.succeed({ id: task.id, project: task.target.project, variable: input.env }) : Result.failVoid)));
        return Effect.filterMapEffect(variables, ({ id, project, variable }) =>
            Config.option(Config.String(variable)).pipe(
                Config.map(Option.filter((held) => machine.test(held) || outside(held))),
                Config.map(Result.fromOption(Function.constVoid)),
                Config.map(Result.map((held) => ({ sourceProject: project, message: `${id} hashes ${variable}=${held}, which names a folder of this machine or a path outside the workspace, so no other runner shares its cache entry, drop it from the inputs` }))),
            ),
        ).pipe(
            Effect.map((named) => ({ severity: 'high' as const, details: { violations: [...found, ...named] } })),
            Effect.provideService(ConfigProvider.ConfigProvider, ConfigProvider.fromEnv()),
            Effect.runPromise,
        );
    },
});
