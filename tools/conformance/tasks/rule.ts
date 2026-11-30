import { homedir, hostname, tmpdir, userInfo } from 'node:os';
import { isAbsolute, posix, resolve } from 'node:path';
import { createConformanceRule } from '@nx/conformance';
import { getOutputsForTargetAndConfiguration, readNxJson } from '@nx/devkit';
import { createTaskId, getExecutorNameForTask, getTargetInputs, resolveNxTokensInOptions } from '@nx/devkit/internal';
import { Clean } from '@rasm/nx/executors/clean';
import { above, below, EXECUTORS, inside } from '@rasm/nx/inference';
import { Array, Config, ConfigProvider, DateTime, Effect, Function, Match, Option, Predicate, pipe, Record, Result, Schema, Struct } from 'effect';
import { getInputs } from 'nx/src/hasher/task-hasher';
import { createTaskGraph } from 'nx/src/tasks-runner/create-task-graph';
import { createGitIgnoreChecker } from 'nx/src/utils/ignore';

// --- [CONSTANTS] -----------------------------------------------------------------------

const STAMP = /\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(?:\.\d+)?(?:Z|[+-]\d{2}:\d{2})?/gu;
const GLOBBED = /\/[^/]*[*?[{].*$/u;
const FOLDERS = [homedir(), tmpdir()];
const NAMES = new Set([userInfo().username, hostname()]);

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

const machined = (root: string, text: string) => [root, ...FOLDERS].some((folder) => text.includes(folder)) || text.split('/').some((segment) => NAMES.has(segment)) || text.matchAll(STAMP).some(([stamp]) => Option.exists(DateTime.make(stamp), DateTime.isPastUnsafe));

const reaching = (edges: Record.ReadonlyRecord<string, readonly string[]>, held: ReadonlySet<string>): ReadonlySet<string> => {
    const next = held.union(new Set(Record.keys(Record.filter(edges, (targets) => targets.some((target) => held.has(target))))));
    return next.size === held.size ? held : reaching(edges, next);
};

// --- [COMPOSITION] ---------------------------------------------------------------------

export default createConformanceRule({
    name: 'tasks',
    category: 'reliability',
    description:
        'Keeps each output of a cached target, under each configuration, in a folder git ignores and apart from the outputs of every other cached target, as a replay deletes and restores it; names every cached target declaring outputs in the targets of a @rasm/nx:clean target of its project, as a clean run removes those alone, and keeps every cached task from depending on a @rasm/nx:clean task; and keeps the checkout, home, or temporary folder, a user or host name segment, and a past timestamp out of every project caching a target and out of every variable a cached task hashes, and a path outside the workspace out of the input filesets, outputs, working folder, and hashed variables of every cached target, as one remote cache serves every runner',
    implementation: ({ tree, projectGraph }) => {
        const { root } = tree;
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
        const caching = new Set(cached.map(({ node }) => node.name));
        const texts = declared.filter(({ node }) => caching.has(node.name)).flatMap(({ node, target, configuration }) => strings(Struct.pick(configuration, ['inputs', 'outputs', 'options', 'configurations']), `${node.name}:${target}`).map(([at, text]) => ({ node, at, text })));
        const graph = createTaskGraph(projectGraph, {}, Array.dedupe(declared.map(({ node }) => node.name)), Array.dedupe(declared.map(({ target }) => target)), undefined, {});
        const edges = Record.map(graph.tasks, (_, id) => [...(graph.dependencies[id] ?? []), ...(graph.continuousDependencies[id] ?? [])].map(Struct.get('id')));
        const cleaning = new Set(
            Object.values(graph.tasks)
                .filter((task) => getExecutorNameForTask(task, projectGraph) === EXECUTORS.clean)
                .map(Struct.get('id')),
        );
        const reached = reaching(edges, cleaning);
        const found = [
            ...Object.values(graph.tasks)
                .filter(({ id, cache }) => cache && !cleaning.has(id) && reached.has(id))
                .map(({ id, target }) => ({ sourceProject: target.project, message: `${id} is cached and depends on a ${EXECUTORS.clean} task, which deletes outputs before every replay, drop that dependsOn entry` })),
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
            ...texts.filter(({ text }) => machined(root, text)).map(({ node, at, text }) => ({ sourceProject: node.name, message: `${at} holds ${text}, which names this machine or this run, state it relative to {workspaceRoot} or {projectRoot}` })),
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
        const variables = Object.values(graph.tasks)
            .filter(({ cache }) => cache)
            .flatMap((task) => Array.filterMap(getInputs(task, projectGraph, nxJson).selfInputs, (input) => ('env' in input ? Result.succeed({ id: task.id, project: task.target.project, variable: input.env }) : Result.failVoid)));
        return Effect.filterMapEffect(variables, ({ id, project, variable }) =>
            Config.option(Config.String(variable)).pipe(
                Config.map(Option.filter((held) => machined(root, held) || outside(held))),
                Config.map(Result.fromOption(Function.constVoid)),
                Config.map(Result.map((held) => ({ sourceProject: project, message: `${id} hashes ${variable}=${held}, which names this machine or a path outside the workspace, so no other runner shares its cache entry, drop it from the inputs` }))),
            ),
        ).pipe(
            Effect.map((named) => ({ severity: 'high' as const, details: { violations: [...found, ...named] } })),
            Effect.provideService(ConfigProvider.ConfigProvider, ConfigProvider.fromEnv()),
            Effect.runPromise,
        );
    },
});
