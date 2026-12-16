import { realpathSync } from 'node:fs';
import { homedir, tmpdir } from 'node:os';
import { dirname, posix, relative, resolve } from 'node:path';
import { type ConformanceViolation, createConformanceRule } from '@nx/conformance';
import { escapeGlob, getOutputsForTargetAndConfiguration, normalizePath, readNxJson } from '@nx/devkit';
import { createProjectRootMappings, createTaskId, expandDependencyConfigSyntaxSugar, findMatchingTargetNames, findProjectForPath, getExecutorNameForTask, getTargetInputs, getWorkspacePackagesFromGraph, isCacheableTask, parseExecutor, resolveNxTokensInOptions } from '@nx/devkit/internal';
import { NxWorkspace } from '@rasm/nx/workspace';
import { Array, Config, ConfigProvider, Effect, Filter, Formatter, Function, Graph, Match, Option, Order, Predicate, pipe, Record, Result, Schema, Struct, UndefinedOr } from 'effect';
import { HashPlanInspector, HashPlanner, matchOutputPaths } from 'nx/src/native';
import { transformProjectGraphForRust } from 'nx/src/native/transform-objects';
import { createTaskGraph } from 'nx/src/tasks-runner/create-task-graph';
import { createAncestorAwareIgnoreChecker, createIgnoreChainResolver } from 'nx/src/utils/ignore';
import { getNxWorkspaceFilesFromContext } from 'nx/src/utils/workspace-context';
import { Machine } from '#/machine';

// --- [CONSTANTS] -----------------------------------------------------------------------

const WINDOWS_EXTERNAL = /^(?:[A-Za-z]:[\/\\]|\\\\)/v;
const CLEANER = `${NxWorkspace.library.name}:clean`;

// --- [MODELS] --------------------------------------------------------------------------

const decodeCwd = Schema.decodeUnknownOption(Schema.Struct({ cwd: Schema.String }));

// --- [OPERATIONS] ----------------------------------------------------------------------

const collectStrings = (value: unknown, at: string): readonly (readonly [at: string, text: string])[] =>
    Match.value(value).pipe(
        Match.when(
            (held: unknown): held is readonly unknown[] => Array.isArray(held),
            (held) => held.flatMap((inner, index) => collectStrings(inner, `${at}.${index}`)),
        ),
        Match.when(Predicate.isReadonlyObject, (held) => Record.toEntries(held).flatMap(([key, inner]) => collectStrings(inner, `${at}.${key}`))),
        Match.when(Predicate.isString, (text) => [[at, text] as const]),
        Match.orElse(Array.empty<readonly [at: string, text: string]>),
    );

const literalFolder = (pattern: string) => {
    const normalized = posix.normalize(normalizePath(pattern));
    const segments = Array.takeWhile(normalized.split('/'), (segment) => escapeGlob(segment) === segment);
    return posix.normalize(segments.join('/') || posix.parse(normalized).root).replace(/(?<=.)\/$/v, '');
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const rule = createConformanceRule({
    name: 'tasks',
    category: 'reliability',
    description:
        'Checks tasks for dependencies on parameter-forwarding aggregates, and cacheable tasks for clean dependencies, untracked or overlapping outputs, .gitignore/.nxignore output consistency, workspace containment, executor input hashing, self-output contamination, and machine-specific paths, runtime commands, or environment variables.',
    implementation: ({ tree, projectGraph }) =>
        Effect.gen(function* () {
            const { root } = tree;
            const machinePattern = pipe(
                [root, homedir(), tmpdir()],
                Array.flatMap((folder) => [resolve(folder), ...Array.fromNullishOr(UndefinedOr.liftThrowable((held: string) => realpathSync(held))(folder))]),
                Array.filter((folder) => dirname(folder) !== folder),
                Array.dedupe,
                Array.sort(Order.flip(Order.mapInput(Order.Number, (folder: string) => folder.length))),
                Option.liftPredicate(Array.isReadonlyArrayNonEmpty),
                Option.map((folders) => new RegExp(`(?<![\\w.~{}$/-])(?:${folders.map(RegExp.escape).join('|')})(?![\\w.-])`, 'u')),
            );
            const matchesMachinePath = (text: string) => Option.exists(machinePattern, (pattern) => pattern.test(text));
            const outside = (path: string) => WINDOWS_EXTERNAL.test(path) || !NxWorkspace.isContained(relative(root, resolve(root, path)));
            const readIgnoreFile = (path: string) => (tree.isFile(path) ? tree.read(path, 'utf-8') : null);
            const gitIgnored = createAncestorAwareIgnoreChecker(createIgnoreChainResolver(readIgnoreFile, ['.gitignore'], true));
            const nxCombinedIgnored = createAncestorAwareIgnoreChecker(createIgnoreChainResolver(readIgnoreFile, ['.gitignore', '.nxignore'], true));
            const isGitIgnored = (base: string) => gitIgnored.isIgnoredDirectory(base) || gitIgnored.isIgnoredFile(base);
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
            const configured = cached.flatMap(({ node, target, configuration, id }) =>
                Record.collect({ '': {}, ...configuration.configurations }, (named, options) => ({ node, configuration, id, label: createTaskId(node.name, target, named), options, outputs: getOutputsForTargetAndConfiguration({ project: node.name, target, configuration: named }, {}, node) })),
            );
            const configuredOutputFolders = configured.flatMap(({ node, id, label, outputs }) => {
                const included = outputs.filter((output) => !output.startsWith('!'));
                const bases = included.length === 0 && outputs.length > 0 ? ['.'] : included.map(literalFolder);
                return bases.map((base) => ({ owner: id, project: node.name, label, base }));
            });
            const outputFolders = Array.dedupeWith(configuredOutputFolders, (first, next) => first.owner === next.owner && first.base === next.base);
            const writersByFolder = Array.groupBy(outputFolders, Struct.get('base'));
            const outputsByLabel = new Map(configured.map(({ label, outputs }) => [label, outputs]));
            const configurationsByTask = Array.groupBy(configured, Struct.get('id'));
            const outputFoldersByConfiguration = Array.groupBy(
                Array.dedupeWith(
                    configuredOutputFolders.filter(({ base }) => base !== '.' && NxWorkspace.isContained(base)),
                    (first, next) => first.label === next.label && first.base === next.base,
                ),
                Struct.get('label'),
            );
            const cwds = configured.flatMap(({ node, configuration, label, options }) => Option.toArray(decodeCwd({ ...configuration.options, ...options })).map((stated) => ({ project: node.name, label, cwd: resolveNxTokensInOptions(stated, node.data, `${label}.cwd`).cwd })));
            const graph = createTaskGraph(projectGraph, {}, Array.dedupe(declared.map(({ node }) => node.name)), Array.dedupe(declared.map(({ target }) => target)), undefined, {});
            const tasks = Record.values(graph.tasks);
            const dependencies = Record.map(graph.tasks, ({ id }) => [...(graph.dependencies[id] ?? []), ...(graph.continuousDependencies[id] ?? [])].map(Struct.get('id')));
            const indexes = new Map(tasks.map(({ id }, index) => [id, index]));
            const cleaning = Graph.fromSnapshot({
                type: 'directed',
                nodes: tasks.map((data, index) => ({ index, data })),
                edges: tasks.flatMap(({ id }, source) => (dependencies[id] ?? []).flatMap((depended) => Array.fromNullishOr(indexes.get(depended))).map((target) => ({ source, target, data: undefined }))).map((edge, index) => ({ ...edge, index })),
            }).pipe(Graph.dfs({ start: tasks.flatMap((task, index) => (getExecutorNameForTask(task, projectGraph) === CLEANER ? [index] : [])), direction: 'incoming' }), Graph.values);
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
            const cacheable = tasks.filter(isCacheableTask);
            const roots = createProjectRootMappings(projectGraph.nodes);
            const { allWorkspaceFiles, projectFiles, ignoredIndex } = yield* Effect.promise(() => getNxWorkspaceFilesFromContext(root, Object.fromEntries(roots), false)).pipe(Effect.flatMap(({ externalReferences }) => Effect.fromNullishOr(externalReferences)));
            const plans = new HashPlanInspector(allWorkspaceFiles, projectFiles, ignoredIndex, root).inspectInputs(new HashPlanner(nxJson, transformProjectGraphForRust(projectGraph)).getPlansReference(cacheable.map(Struct.get('id')), graph));
            const inspected = yield* Effect.forEach(cacheable, (task) => Effect.map(Effect.fromNullishOr(plans[task.id]), ({ files, environment, runtime }) => ({ task, files, environment, runtime })));
            const owners = new Map(new Set(inspected.flatMap(({ files }) => files)).values().map((file) => [file, findProjectForPath(file, roots)] as const));
            const filesByDir = Array.groupBy(
                [...owners.keys()].flatMap((file) => NxWorkspace.ancestors(file).map((dir) => ({ dir, file }))),
                Struct.get('dir'),
            );
            const overlaps = Array.dedupeWith(
                outputFolders
                    .filter(({ base }) => NxWorkspace.isContained(base))
                    .flatMap((inner) =>
                        NxWorkspace.ancestorsOrSelf(inner.base)
                            .flatMap((folder) => writersByFolder[folder] ?? [])
                            .filter((outer) => outer.owner !== inner.owner && (outer.base !== inner.base || outer.owner < inner.owner))
                            .filter((outer) => {
                                const left = (outputsByLabel.get(outer.label) ?? []).map((path) => (path === '.' ? '**' : path));
                                const right = outputsByLabel.get(inner.label) ?? [];
                                const candidates = [inner.base, ...(filesByDir[inner.base] ?? []).map(Struct.get('file'))];
                                const captured = matchOutputPaths(left, candidates);
                                return matchOutputPaths(right, candidates).some((matches, index) => matches && captured[index] === true);
                            })
                            .map((outer) => ({ inner, outer })),
                    ),
                (first, next) => first.inner.owner === next.inner.owner && first.outer.owner === next.outer.owner && first.inner.base === next.inner.base && first.outer.base === next.outer.base,
            );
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
            const hashedEnv = inspected.flatMap(({ task: { id, target }, environment }) => Array.dedupe(environment).map((variable) => ({ id, project: target.project, variable })));
            const [staticEnv, dynamicEnv] = Array.partition(
                hashedEnv,
                Filter.fromPredicate(({ variable }) => Machine.isLocalEnv(variable)),
            );
            const taskViolations: ConformanceViolation[] = [
                ...Array.filter(cleaning, ({ cache }) => cache).map(({ id, target }) => ({ sourceProject: target.project, message: `${id} is cached and runs or depends on a ${CLEANER} task, drop the cache or that dependsOn entry` })),
                ...tasks.flatMap(({ id, target }) =>
                    (dependencies[id] ?? []).flatMap((depended) =>
                        Array.fromNullishOr(graph.tasks[depended]?.target)
                            .flatMap((held) => forwarding[held.project]?.[held.target] ?? [])
                            .map((pattern) => ({ sourceProject: target.project, message: `${id} depends on ${depended}, which forwards run parameters to its tool targets, depend on ${pattern}` })),
                    ),
                ),
                ...outputFolders
                    .filter(({ base }) => NxWorkspace.isContained(base) && (base === '.' || !isGitIgnored(base)))
                    .map(({ project, label, base }) => ({ sourceProject: project, message: `${label} writes ${base}, which git does not ignore, so a replay deletes workspace files there, write it under an ignored folder` })),
                ...outputFolders
                    .filter(({ base }) => base !== '.' && NxWorkspace.isContained(base) && isGitIgnored(base) && !nxCombinedIgnored.isIgnoredDirectory(base) && !nxCombinedIgnored.isIgnoredFile(base))
                    .map(({ project, label, base }) => ({ sourceProject: project, message: `${label} writes ${base}, which .gitignore ignores but .nxignore re-includes, align .nxignore with .gitignore` })),
                ...overlaps.map(({ inner, outer }) => ({ sourceProject: outer.project, message: `${outer.label} writes ${outer.base}, which holds ${inner.base} of ${inner.label}` })),
                ...inspected.flatMap(({ task, files }) =>
                    pipe(
                        Option.fromUndefinedOr(getExecutorNameForTask(task, projectGraph)),
                        Option.map(parseExecutor),
                        Option.flatMapNullishOr(([provider]) => packages.get(provider)),
                        Option.filter(({ name }) => !files.some((file) => owners.get(file) === name)),
                        Option.map(({ name }) => ({ sourceProject: task.target.project, message: `${task.id} runs an executor of ${name} and hashes no file of ${name}, state the modules it loads in its inputs` })),
                        Option.toArray,
                    ),
                ),
                ...configStrings.filter(({ text }) => matchesMachinePath(text)).map(({ project, at, text }) => ({ sourceProject: project, message: `${at} holds ${text}, which names a folder of this machine, state it relative to {workspaceRoot} or {projectRoot}` })),
                ...outputFolders.filter(({ base }) => outside(base)).map(({ project, label, base }) => ({ sourceProject: project, message: `${label} writes ${base} outside the workspace, write it under an ignored folder inside` })),
                ...cached.flatMap(({ node, id, selfInputs }) => selfInputs.filter(outside).map((fileset) => ({ sourceProject: node.name, message: `${id} hashes ${fileset} outside the workspace, move it inside` }))),
                ...cwds.filter(({ cwd }) => outside(cwd)).map(({ project, label, cwd }) => ({ sourceProject: project, message: `${label} runs in ${cwd} outside the workspace, run it inside` })),
                ...Array.dedupeWith(
                    [
                        ...inspected.flatMap(({ task, files }) =>
                            (configurationsByTask[createTaskId(task.target.project, task.target.target, undefined)] ?? []).flatMap(({ label, outputs }) => {
                                const captured = matchOutputPaths(outputs, files);
                                return (outputFoldersByConfiguration[label] ?? [])
                                    .filter(({ base }) => isGitIgnored(base))
                                    .flatMap(({ base }) =>
                                        files.filter((file, index) => captured[index] === true && NxWorkspace.isContained(posix.relative(base, file))).map((file) => ({ sourceProject: task.target.project, message: `${label} hashes ${file} inside its own output ${base}, exclude outputs from its inputs` })),
                                    );
                            }),
                        ),
                        ...cached.flatMap(({ node, id, selfInputs }) =>
                            (configurationsByTask[id] ?? []).flatMap(({ label, outputs }) =>
                                (outputFoldersByConfiguration[label] ?? []).flatMap(({ base }) =>
                                    selfInputs
                                        .filter((fileset) => NxWorkspace.isContained(posix.relative(base, literalFolder(fileset))) && matchOutputPaths(outputs, [literalFolder(fileset)])[0] === true)
                                        .map((fileset) => ({ sourceProject: node.name, message: `${label} hashes ${fileset} inside its own output ${base}, exclude outputs from its inputs` })),
                                ),
                            ),
                        ),
                    ],
                    (first, next) => first.sourceProject === next.sourceProject && first.message === next.message,
                ),
                ...staticEnv.map(({ id, project, variable }) => ({ sourceProject: project, message: `${id} hashes ${variable}, which is a machine-local environment variable, drop it from the inputs` })),
                ...inspected.flatMap(({ task: { id, target }, runtime }) =>
                    Array.dedupe(runtime)
                        .filter(Machine.isLocalRuntime)
                        .map((command) => ({ sourceProject: target.project, message: `${id} hashes machine-specific runtime input ${Formatter.formatJson(command)}, drop machine-local commands or paths` })),
                ),
            ];
            const envViolations = yield* Effect.filterMapEffect(dynamicEnv, ({ id, project, variable }) =>
                Config.option(Config.String(variable)).pipe(
                    Config.map((found) =>
                        found.pipe(
                            Option.filter((held) => matchesMachinePath(held) || (outside(held) && !Machine.isStorePath(held))),
                            Option.map((held) => ({ sourceProject: project, message: `${id} hashes ${variable}=${held}, which names a folder of this machine or a path outside the workspace, drop it from the inputs` })),
                            Result.fromOption(Function.constVoid),
                        ),
                    ),
                ),
            ).pipe(Effect.provideService(ConfigProvider.ConfigProvider, ConfigProvider.fromEnv()));
            return { severity: 'high' as const, details: { violations: [...taskViolations, ...envViolations] } };
        }).pipe(Effect.runPromise),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export default rule;
