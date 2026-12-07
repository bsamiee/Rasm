import { realpathSync } from 'node:fs';
import { homedir, tmpdir } from 'node:os';
import { posix, relative, resolve } from 'node:path';
import { createConformanceRule } from '@nx/conformance';
import { escapeGlob, getOutputsForTargetAndConfiguration, normalizePath, type NxJsonConfiguration, type ProjectGraph, readNxJson, type Task, type TaskGraph } from '@nx/devkit';
import { createProjectRootMappings, createTaskId, expandDependencyConfigSyntaxSugar, findMatchingTargetNames, findProjectForPath, getExecutorNameForTask, getTargetInputs, getWorkspacePackagesFromGraph, isCacheableTask, parseExecutor, type ProjectRootMappings, resolveNxTokensInOptions } from '@nx/devkit/internal';
import { paths } from '@rasm/nx/paths';
import { Array, Cause, Config, ConfigProvider, Effect, Function, Graph, Match, Option, Order, Predicate, pipe, Record, Result, Schema, Struct, UndefinedOr } from 'effect';
import { HashPlanInspector, HashPlanner } from 'nx/src/native';
import { transformProjectGraphForRust } from 'nx/src/native/transform-objects';
import { createTaskGraph } from 'nx/src/tasks-runner/create-task-graph';
import { createAncestorAwareIgnoreChecker, createIgnoreChainResolver } from 'nx/src/utils/ignore';
import { getNxWorkspaceFilesFromContext } from 'nx/src/utils/workspace-context';

// --- [CONSTANTS] -----------------------------------------------------------------------

const DRIVE_ROOT = /^[A-Za-z]:$/u;
const WINDOWS_EXTERNAL = /^(?:[A-Za-z]:[/\\]|\\\\)/u;
const CLEANER = `${paths.library.name}:clean`;

// --- [MODELS] --------------------------------------------------------------------------

const RunOptions = Schema.Struct({
    cwd: Schema.optionalKey(Schema.String),
    commands: Schema.Union([Schema.String, Schema.Struct({ cwd: Schema.optionalKey(Schema.String) })]).pipe(Schema.Array, Schema.optionalKey),
});

// --- [OPERATIONS] ----------------------------------------------------------------------

const machinePathMatcher = (root: string): ((text: string) => boolean) => {
    const safeRealpath = UndefinedOr.liftThrowable((folder: string) => realpathSync(folder));
    const folders = pipe(
        [root, homedir(), tmpdir()],
        Array.flatMap((folder) => [folder, safeRealpath(folder) ?? folder]),
        Array.map((folder) => folder.replace(/[/\\]+$/u, '')),
        Array.filter((folder) => folder.length > 1 && !DRIVE_ROOT.test(folder)),
        Array.dedupe,
        Array.sort(Order.flip(Order.mapInput(Order.Number, (folder: string) => folder.length))),
    );
    const pattern = folders.length === 0 ? undefined : new RegExp(`(?<![\\w.~{}$/-])(?:${folders.map(RegExp.escape).join('|')})(?![\\w.-])`, 'u');
    return pattern === undefined ? Function.constFalse : (text) => pattern.test(text);
};

const isUnknownArray = (value: unknown): value is readonly unknown[] => Array.isArray(value);

const collectStrings = (value: unknown, at: string): readonly (readonly [at: string, text: string])[] =>
    Match.value(value).pipe(
        Match.when(isUnknownArray, (held) => held.flatMap((inner, index) => collectStrings(inner, `${at}.${index}`))),
        Match.when(Predicate.isReadonlyObject, (held) => Record.toEntries(held).flatMap(([key, inner]) => collectStrings(inner, `${at}.${key}`))),
        Match.when(Predicate.isString, (text) => [[at, text] as const]),
        Match.orElse(() => []),
    );

const literalFolder = (pattern: string) => posix.normalize(Array.takeWhile(posix.normalize(normalizePath(pattern)).split('/'), (segment) => escapeGlob(segment) === segment).join('/'));

const extractCwds = (merged: unknown): readonly string[] =>
    Schema.decodeUnknownOption(RunOptions)(merged).pipe(
        Option.map(({ cwd, commands = [] }) => [...Array.fromNullishOr(cwd), ...commands.flatMap((entry) => (Predicate.isObject(entry) ? Array.fromNullishOr(entry.cwd) : []))]),
        Option.getOrElse(Array.empty<string>),
    );

const selfContaminationViolations = (
    cached: readonly { readonly node: ProjectGraph['nodes'][string]; readonly id: string; readonly selfInputs: readonly string[] }[],
    inspected: readonly { readonly task: Task; readonly files: readonly string[] }[],
    outputsByTask: Record.ReadonlyRecord<string, readonly { readonly base: string }[]>,
    isGitIgnored: (base: string) => boolean,
) => {
    const ownedBases = (id: string) => (outputsByTask[id] ?? []).map(Struct.get('base')).filter((base) => base !== '.' && paths.isContained(base));
    const candidates = [
        ...inspected.flatMap(({ task, files }) => {
            const own = ownedBases(task.id).filter(isGitIgnored);
            return own.length === 0 ? [] : files.map((file) => ({ project: task.target.project, id: task.id, own, item: file, folder: file }));
        }),
        ...cached.flatMap(({ node, id, selfInputs }) => {
            const own = ownedBases(id);
            return own.length === 0 ? [] : selfInputs.map((fileset) => ({ project: node.name, id, own, item: fileset, folder: literalFolder(fileset) }));
        }),
    ];
    return Array.dedupeWith(
        candidates.flatMap(({ project, id, own, item, folder }) =>
            own
                .filter((base) => paths.isContained(posix.relative(base, folder)))
                .map((base) => ({
                    sourceProject: project,
                    message: `${id} hashes ${item} inside its own output ${base}, exclude outputs from its inputs`,
                })),
        ),
        (left, right) => left.sourceProject === right.sourceProject && left.message === right.message,
    );
};

const cachedCleanDependents = (tasks: readonly Task[], dependencies: Record.ReadonlyRecord<string, readonly string[]>, projectGraph: ProjectGraph) => {
    const indexes = new Map(tasks.map(({ id }, index) => [id, index]));
    return Graph.fromSnapshot({
        type: 'directed',
        nodes: tasks.map((data, index) => ({ index, data })),
        edges: tasks.flatMap(({ id }, source) => (dependencies[id] ?? []).flatMap((depended) => Array.fromNullishOr(indexes.get(depended))).map((target) => ({ source, target, data: undefined }))).map((edge, index) => ({ ...edge, index })),
    }).pipe(
        Graph.dfs({ start: tasks.flatMap((task, index) => (getExecutorNameForTask(task, projectGraph) === CLEANER ? [index] : [])), direction: 'incoming' }),
        Graph.values,
        Array.filterMap(({ id, cache, target }) => (cache ? Result.succeed({ sourceProject: target.project, message: `${id} is cached and runs or depends on a ${CLEANER} task, drop the cache or that dependsOn entry` }) : Result.failVoid)),
    );
};

const aggregateDependents = (tasks: readonly Task[], dependencies: Record.ReadonlyRecord<string, readonly string[]>, projectGraph: ProjectGraph) => {
    const forwarding = Record.map(projectGraph.nodes, ({ name, data: { targets = {} } }) => {
        const patterns = Record.map(targets, ({ dependsOn = [] }) =>
            dependsOn
                .map((entry) => expandDependencyConfigSyntaxSugar(entry, projectGraph, name))
                .filter(({ target, projects, dependencies: transitive, params }) => params === 'forward' && projects === undefined && transitive !== true && escapeGlob(target) !== target)
                .map(Struct.get('target')),
        );
        const covered = new Set(Record.collect(patterns, (aggregate, held) => held.flatMap((pattern) => findMatchingTargetNames(pattern, Record.keys(targets))).filter((tool) => tool !== aggregate)).flat());
        return Record.map(patterns, (held, aggregate) => (covered.has(aggregate) ? [] : held));
    });
    const forwardedBy = new Map(tasks.map(({ id, target }) => [id, forwarding[target.project]?.[target.target] ?? []] as const));
    return tasks.flatMap(({ id, target }) => (dependencies[id] ?? []).flatMap((depended) => (forwardedBy.get(depended) ?? []).map((pattern) => ({ sourceProject: target.project, message: `${id} depends on ${depended}, which forwards run parameters to its tool targets, depend on ${pattern}` }))));
};

const inspectCacheable = (root: string, nxJson: NxJsonConfiguration, projectGraph: ProjectGraph, graph: TaskGraph, roots: ProjectRootMappings, cacheable: readonly Task[]) =>
    cacheable.length === 0
        ? Effect.succeed<readonly { readonly task: Task; readonly files: readonly string[]; readonly environment: readonly string[] }[]>([])
        : Effect.gen(function* () {
              const { externalReferences } = yield* Effect.tryPromise({
                  try: () => getNxWorkspaceFilesFromContext(root, Record.fromEntries(roots), false),
                  catch: (cause) => new Cause.UnknownError(cause, `Failed to query workspace files for ${root}`),
              });
              const { allWorkspaceFiles, projectFiles } = yield* Effect.fromNullishOr(externalReferences);
              const plans = new HashPlanInspector(allWorkspaceFiles, projectFiles, root).inspectInputs(new HashPlanner(nxJson, transformProjectGraphForRust(projectGraph)).getPlansReference(cacheable.map(Struct.get('id')), graph));
              return yield* Effect.forEach(cacheable, (task) => Effect.map(Effect.fromNullishOr(plans[task.id]), ({ files, environment }) => ({ task, files, environment })));
          });

// --- [COMPOSITION] ---------------------------------------------------------------------

const rule = createConformanceRule({
    name: 'tasks',
    category: 'reliability',
    description: 'Checks tasks for dependencies on parameter-forwarding aggregates, and cacheable tasks for clean dependencies, untracked or overlapping outputs, workspace containment, executor input hashing, self-output contamination, and machine-specific paths.',
    implementation: ({ tree, projectGraph }) =>
        Effect.gen(function* () {
            const { root } = tree;
            const matchesMachinePath = machinePathMatcher(root);
            const outside = (path: string) => WINDOWS_EXTERNAL.test(path) || !paths.isContained(relative(root, resolve(root, path)));
            const ignored = createAncestorAwareIgnoreChecker(createIgnoreChainResolver((path) => tree.read(path, 'utf-8'), ['.gitignore'], true));
            const isGitIgnored = (base: string) => ignored.isIgnoredDirectory(base) || ignored.isIgnoredFile(base);
            const nxJson = readNxJson(tree) ?? {};
            const nodes = Record.values(projectGraph.nodes);
            const declared = nodes.flatMap((node) => Record.collect(node.data.targets ?? {}, (target, configuration) => ({ node, target, configuration, id: createTaskId(node.name, target, undefined) })));
            const cached = declared
                .filter(({ configuration }) => configuration.cache === true)
                .map((entry) => ({
                    ...entry,
                    selfInputs: resolveNxTokensInOptions(
                        getTargetInputs(nxJson, entry.node, entry.target).selfInputs.filter((fileset) => !fileset.startsWith('!')),
                        entry.node.data,
                        `${entry.id}.inputs`,
                    ),
                }));
            const configured = cached.flatMap(({ node, target, configuration, id }) => Record.collect({ '': {}, ...configuration.configurations }, (named, options) => ({ node, target, configuration, id, label: createTaskId(node.name, target, named), options })));
            const outputFolders = Array.dedupeWith(
                configured.flatMap(({ node, target, id, label, options }) =>
                    getOutputsForTargetAndConfiguration({ project: node.name, target }, options, node)
                        .filter((output) => !output.startsWith('!'))
                        .map(literalFolder)
                        .map((base) => ({ owner: id, project: node.name, label, base })),
                ),
                (left, right) => left.owner === right.owner && left.label === right.label && left.base === right.base,
            );
            const writersByFolder = Array.groupBy(outputFolders, Struct.get('base'));
            const outputsByTask = Array.groupBy(outputFolders, Struct.get('label'));
            const graph = createTaskGraph(projectGraph, {}, Array.dedupe(declared.map(({ node }) => node.name)), Array.dedupe(declared.map(({ target }) => target)), undefined, {});
            const tasks = Record.values(graph.tasks);
            const dependencies = Record.map(graph.tasks, ({ id }) => [...(graph.dependencies[id] ?? []), ...(graph.continuousDependencies[id] ?? [])].map(Struct.get('id')));
            const cacheable = tasks.filter(isCacheableTask);
            const roots = createProjectRootMappings(projectGraph.nodes);
            const inspected = yield* inspectCacheable(root, nxJson, projectGraph, graph, roots, cacheable);
            const owners = new Map(new Set(inspected.flatMap(({ files }) => files)).values().map((file) => [file, findProjectForPath(file, roots)] as const));
            const hashedProjects = new Set([...cacheable.map(({ target }) => target.project), ...owners.values()]);
            const packages = getWorkspacePackagesFromGraph(projectGraph);
            const configStrings = nodes
                .filter(({ name }) => hashedProjects.has(name))
                .flatMap(({ name, data }) =>
                    [
                        ...collectStrings(Struct.pick(data, ['tags', 'namedInputs']), name),
                        ...Record.collect(data.targets ?? {}, (target, configuration) =>
                            collectStrings({ ...Struct.pick(configuration, ['executor', 'command', 'outputs', 'options', 'configurations']), ...(configuration.cache === true && Struct.pick(configuration, ['inputs'])) }, createTaskId(name, target, undefined)),
                        ).flat(),
                    ].map(([at, text]) => ({ project: name, at, text })),
                );
            const taskViolations = [
                ...cachedCleanDependents(tasks, dependencies, projectGraph),
                ...aggregateDependents(tasks, dependencies, projectGraph),
                ...outputFolders
                    .filter(({ base }) => paths.isContained(base) && (base === '.' || !isGitIgnored(base)))
                    .map(({ project, label, base }) => ({ sourceProject: project, message: `${label} writes ${base}, which git does not ignore, so a replay deletes workspace files there, write it under an ignored folder` })),
                ...outputFolders
                    .filter(({ base }) => paths.isContained(base))
                    .flatMap((inner) =>
                        [inner.base, ...paths.ancestors(inner.base)]
                            .flatMap((folder) => writersByFolder[folder] ?? [])
                            .filter((outer) => outer.owner !== inner.owner)
                            .map((outer) => ({ sourceProject: outer.project, message: `${outer.label} writes ${outer.base}, which holds ${inner.base} of ${inner.label}` })),
                    ),
                ...inspected.flatMap(({ task, files }) => {
                    const reached = new Set(files.map((file) => owners.get(file)));
                    return pipe(
                        Option.fromUndefinedOr(getExecutorNameForTask(task, projectGraph)),
                        Option.map(parseExecutor),
                        Option.flatMap(([provider]) => Option.fromUndefinedOr(packages.get(provider))),
                        Option.filter(({ name }) => !reached.has(name)),
                        Option.toArray,
                    ).map(({ name }) => ({ sourceProject: task.target.project, message: `${task.id} runs an executor of ${name} and hashes no file of ${name}, state the modules it loads in its inputs` }));
                }),
                ...configStrings.filter(({ text }) => matchesMachinePath(text)).map(({ project, at, text }) => ({ sourceProject: project, message: `${at} holds ${text}, which names a folder of this machine, state it relative to {workspaceRoot} or {projectRoot}` })),
                ...outputFolders.filter(({ base }) => outside(base)).map(({ project, label, base }) => ({ sourceProject: project, message: `${label} writes ${base} outside the workspace, write it under an ignored folder inside` })),
                ...cached.flatMap(({ node, id, selfInputs }) => selfInputs.filter(outside).map((fileset) => ({ sourceProject: node.name, message: `${id} hashes ${fileset} outside the workspace, move it inside` }))),
                ...configured.flatMap(({ node, configuration, label, options }) =>
                    extractCwds({ ...configuration.options, ...options })
                        .map((cwd) => resolveNxTokensInOptions({ cwd }, node.data, `${label}.cwd`).cwd)
                        .filter(outside)
                        .map((cwd) => ({ sourceProject: node.name, message: `${label} runs in ${cwd} outside the workspace, run it inside` })),
                ),
                ...selfContaminationViolations(cached, inspected, outputsByTask, isGitIgnored),
            ];
            const envViolations = yield* Effect.filterMapEffect(
                inspected.flatMap(({ task: { id, target }, environment }) => Array.dedupe(environment).map((variable) => ({ id, project: target.project, variable }))),
                ({ id, project, variable }) =>
                    Config.option(Config.String(variable)).pipe(
                        Config.map(Option.filter((held) => matchesMachinePath(held) || outside(held))),
                        Config.map(Result.fromOption(Function.constVoid)),
                        Config.map(Result.map((held) => ({ sourceProject: project, message: `${id} hashes ${variable}=${held}, which names a folder of this machine or a path outside the workspace, drop it from the inputs` }))),
                    ),
            ).pipe(Effect.provideService(ConfigProvider.ConfigProvider, ConfigProvider.fromEnv()));
            return { severity: 'high' as const, details: { violations: [...taskViolations, ...envViolations] } };
        }).pipe(Effect.runPromise),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default rule;
