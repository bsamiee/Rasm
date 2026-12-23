import { existsSync, realpathSync } from 'node:fs';
import { homedir, tmpdir } from 'node:os';
import { basename, dirname, join, posix, relative, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';
import { type ConformanceViolation, createConformanceRule } from '@nx/conformance';
import { escapeGlob, getOutputsForTargetAndConfiguration, readNxJson, type Task } from '@nx/devkit';
import { createProjectRootMappings, createTaskId, findProjectForPath, getExecutorNameForTask, isCacheableTask, resolveNxTokensInOptions } from '@nx/devkit/internal';
import { Plugin } from '@rasm/nx/plugin';
import { Reach } from '@rasm/nx/reach';
import { NxWorkspace } from '@rasm/nx/workspace';
import { Array, Config, ConfigProvider, Effect, Filter, Formatter, Function, Match, Option, Order, Predicate, pipe, Record, Result, Schema, Struct, UndefinedOr } from 'effect';
import { getNamedInputs, splitInputsIntoSelfAndDependencies } from 'nx/src/hasher/task-hasher';
import { HashPlanInspector, HashPlanner, matchOutputPaths, taskGraphReference } from 'nx/src/native';
import { transformProjectGraphForRust } from 'nx/src/native/transform-objects';
import { createTaskGraph } from 'nx/src/tasks-runner/create-task-graph';
import { createAncestorAwareIgnoreChecker, createIgnoreChainResolver } from 'nx/src/utils/ignore';
import { getNxWorkspaceFilesFromContext } from 'nx/src/utils/workspace-context';

// --- [VALUES] --------------------------------------------------------------------------

const WINDOWS_EXTERNAL = /^(?:[A-Za-z]:[\/\\]|\\\\)/v;
const CLEANER = `${NxWorkspace.library.name}:clean`;
const GLOB_TOKEN = /\*\*|[*?]|\[[^\[\]]+\]|\\?[\s\S]/gv;
const GLOB_SYNTAX = /(?<!\\)[!\(\)*?\[\]\{\}]/v;
const SCRIPT = /\.[cm]?[jt]sx?$/v;
// Character no path or exclusion spells, standing for what a wildcard matches

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeCwd = Schema.decodeUnknownOption(Schema.Struct({ cwd: Schema.String }));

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

const unescaped = (pattern: string) => pattern.replaceAll(/\\(?<kept>.)/gsv, '$<kept>');

const literalFolder = (pattern: string) => {
    const normalized = posix.normalize(pattern);
    const segments = Array.takeWhile(normalized.split('/'), (segment) => !GLOB_SYNTAX.test(segment));
    return posix.normalize(unescaped(segments.join('/')) || posix.parse(normalized).root).replace(/(?<=.)\/$/v, '');
};

const unbraced = (pattern: string): readonly string[] =>
    Option.match(Option.fromNullishOr(/(?<!\\)\{(?<choices>[^\{\}]*)\}/v.exec(pattern)), { onNone: () => [pattern], onSome: ({ 0: held, groups: { choices = '' } = {}, index }) => choices.split(',').flatMap((choice) => unbraced(`${pattern.slice(0, index)}${choice}${pattern.slice(index + held.length)}`)) });

const tokenize = (pattern: string) =>
    unbraced(`${pattern.replaceAll('**/', '{,**/}')}{,/**}`).map((plain) =>
        Array.fromIterable(plain.matchAll(GLOB_TOKEN)).map(([text]) => {
            const literal = unescaped(text);
            return {
                literal,
                run: text.startsWith('*'),
                accepts: Match.value(text).pipe(
                    Match.when('**', () => Function.constTrue),
                    Match.whenOr('*', '?', () => (character: string) => character !== '/'),
                    Match.when(
                        (held) => held.startsWith('[') && held.length > 1,
                        (held) => {
                            const members = new RegExp(held.replace(/^\[!/v, '[^'), 'u');
                            return (character: string) => members.test(character);
                        },
                    ),
                    Match.orElse(() => (character: string) => character === literal),
                ),
            };
        }),
    );

type Tokens = ReturnType<typeof tokenize>[number];

// Path both token lists match, a run taking or skipping one character at a time
const meet = (left: Tokens, right: Tokens, l = 0, r = 0, visited = new Map<number, Option.Option<string>>()): Option.Option<string> =>
    visited.getOrInsertComputed(l * (right.length + 1) + r, () => {
        const first = left[l];
        const second = right[r];
        const taken = first === undefined || second === undefined ? Option.none<string>() : Array.findFirst(['\u{B5}', ...first.literal, ...second.literal], (character) => first.accepts(character) && second.accepts(character));
        const paired = Option.flatMap(taken, (character) => Option.map(meet(left, right, first?.run === true && second?.run !== true ? l : l + 1, second?.run === true ? r : r + 1, visited), (rest) => character + rest));
        return first === undefined && second === undefined ? Option.some('') : Option.firstSomeOf([paired, first?.run === true ? meet(left, right, l + 1, r, visited) : Option.none(), second?.run === true ? meet(left, right, l, r + 1, visited) : Option.none()]);
    });

const isExclusion = (pattern: string) => pattern.startsWith('!');

// Path both pattern lists hold once each applies its exclusions
const shared = (left: readonly string[], right: readonly string[]): Option.Option<string> =>
    Array.findFirst(Array.cartesian(Array.filter(left, Predicate.not(isExclusion)), Array.filter(right, Predicate.not(isExclusion))), ([first, second]) =>
        Array.findFirst(Array.cartesian(tokenize(first), tokenize(second)), ([head, next]) => Option.filter(meet(head, next), (path) => [left, right].every((patterns) => matchOutputPaths([...patterns], [path])[0] === true))),
    );

// --- [COMPOSITION] ---------------------------------------------------------------------

const rule = createConformanceRule({
    name: 'tasks',
    category: 'reliability',
    description:
        'Checks cacheable tasks in every configuration for clean dependencies, untracked or overlapping outputs, .gitignore/.nxignore output consistency, workspace containment, hashing of every module and package an executor or its steps load, inputs an exclusion drops, generated files read without their producer, launch policies an executor never applies, self-output contamination, and machine-specific paths, runtime commands, or environment variables.',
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
            const isGitIgnored = (base: string) => NxWorkspace.isContained(base) && (gitIgnored.isIgnoredDirectory(base) || gitIgnored.isIgnoredFile(base));
            const nxJson = readNxJson(tree) ?? {};
            const nodes = Record.values(projectGraph.nodes);
            const realRoot = realpathSync(root);
            // Pattern below the folder its links lead to, an exclusion of every descendant naming their folder
            const located = (pattern: string): string => {
                const plain = posix.normalize(pattern.replace(/^!/v, '')).replace(isExclusion(pattern) ? /(?<=.)\/(?:\*\*)?$/v : /(?<=.)\/$/v, '');
                const held = NxWorkspace.ancestorsOrSelf(literalFolder(plain)).find((at) => at !== '.' && NxWorkspace.isContained(at) && existsSync(join(root, at)));
                const real = UndefinedOr.map(held, (at) => NxWorkspace.relativize(realRoot, realpathSync(join(root, at))));
                const below = held === undefined || real === undefined || real === held ? plain : posix.join(escapeGlob(real), ...plain.split('/').slice(held.split('/').length));
                return isExclusion(pattern) ? `!${below}` : below;
            };
            const declared = nodes.flatMap((node) => Record.collect(node.data.targets ?? {}, (target, configuration) => ({ node, target, configuration, id: createTaskId(node.name, target, undefined) })));
            const cached = declared
                .filter(({ configuration }) => configuration.cache === true)
                .map((entry) => {
                    const { selfInputs } = splitInputsIntoSelfAndDependencies(entry.configuration.inputs ?? ['default', '^default'], getNamedInputs(nxJson, entry.node));
                    const [excluded, read] = Array.partition(
                        selfInputs.flatMap((held) => ('fileset' in held ? [{ ...resolveNxTokensInOptions({ fileset: held.fileset.replace(/^!/v, '') }, entry.node.data, `${entry.id}.inputs`), excludes: isExclusion(held.fileset), ignored: 'includeIgnored' in held && held.includeIgnored === true }] : [])),
                        (held) => (held.excludes ? Result.succeed(located(`!${held.fileset}`)) : Result.fail(held)),
                    );
                    return { ...entry, read, excluded };
                });
            const configured = declared.flatMap(({ node, target, configuration, id }) =>
                Record.collect({ '': {}, ...configuration.configurations }, (named, options) => ({ node, configuration, id, label: createTaskId(node.name, target, named), options, outputs: getOutputsForTargetAndConfiguration({ project: node.name, target, configuration: named }, {}, node).map(located) })),
            );
            const writers = configured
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
            const labelsByTask = Array.groupBy(configured, Struct.get('id'));
            const cwds = configured.flatMap(({ node, configuration, label, options }) => (configuration.cache === true ? Option.toArray(decodeCwd({ ...configuration.options, ...options })).map((stated) => ({ project: node.name, label, cwd: resolveNxTokensInOptions(stated, node.data, `${label}.cwd`).cwd })) : []));
            const unconfigured = createTaskGraph(projectGraph, {}, Array.dedupe(declared.map(({ node }) => node.name)), Array.dedupe(declared.map(Struct.get('target'))), undefined, {});
            const variants = [
                unconfigured,
                ...Array.dedupe(cached.flatMap(({ configuration }) => Record.keys(configuration.configurations ?? {}))).map((named) => {
                    const held = cached.filter(({ configuration }) => Object.hasOwn(configuration.configurations ?? {}, named));
                    return createTaskGraph(projectGraph, {}, Array.dedupe(held.map(({ node }) => node.name)), Array.dedupe(held.map(Struct.get('target'))), named, {});
                }),
            ];
            const tasks = new Map(variants.flatMap((graph) => Record.toEntries(graph.tasks)));
            const dependencies = Map.groupBy(
                variants.flatMap((graph) => Record.keys(graph.tasks).flatMap((id) => [...(graph.dependencies[id] ?? []), ...(graph.continuousDependencies[id] ?? [])].map((depended) => ({ id, depended: depended.id })))),
                Struct.get('id'),
            );
            const ownerOf = ({ project, target }: Task['target']) => createTaskId(project, target, undefined);
            const reached = new Map<string, ReadonlySet<string>>();
            const upstream = (id: string) => reached.getOrInsertComputed(id, () => new Set(Reach.from([id], (at) => (dependencies.get(at) ?? []).map(Struct.get('depended'))).flatMap((at) => Array.fromNullishOr(tasks.get(at)).map(({ target }) => ownerOf(target)))));
            const cacheable = [...tasks.values()].filter(isCacheableTask);
            const cleaners = [...tasks.values()].filter((task) => getExecutorNameForTask(task, projectGraph) === CLEANER).map(({ target }) => ownerOf(target));
            const roots = createProjectRootMappings(projectGraph.nodes);
            const { allWorkspaceFiles, projectFiles, ignoredIndex } = yield* Effect.promise(() => getNxWorkspaceFilesFromContext(root, Object.fromEntries(roots), false)).pipe(Effect.flatMap(({ externalReferences }) => Effect.fromNullishOr(externalReferences)));
            const planner = new HashPlanner(nxJson, transformProjectGraphForRust(projectGraph));
            const inspector = new HashPlanInspector(allWorkspaceFiles, projectFiles, ignoredIndex, root);
            // Inputs belong to a target, so every configuration of one shares its plan
            const plans = inspector.inspectInputs(planner.getPlansReference(Record.values(unconfigured.tasks).filter(isCacheableTask).map(Struct.get('id')), taskGraphReference(unconfigured)));
            const planned = new Map(Record.toEntries(plans).flatMap(([id, plan]) => Array.fromNullishOr(unconfigured.tasks[id]).map(({ target }) => [ownerOf(target), plan] as const)));
            const inspected = cacheable.flatMap((task) => Array.fromNullishOr(planned.get(ownerOf(task.target))).map((plan) => ({ ...plan, task, owner: ownerOf(task.target) })));
            const owners = new Map(new Set(planned.values().flatMap(Struct.get('files'))).values().map((file) => [file, findProjectForPath(file, roots)] as const));
            const overlaps = Array.dedupeWith(
                outputFolders
                    .filter(({ base }) => NxWorkspace.isContained(base))
                    .flatMap(({ owner, base }) => (writersByFolder[base] ?? []).filter((inner) => inner.owner === owner))
                    .flatMap((inner) =>
                        NxWorkspace.ancestorsOrSelf(inner.base)
                            .flatMap((folder) => writersByFolder[folder] ?? [])
                            .filter((outer) => outer.cache && outer.owner !== inner.owner && (outer.base !== inner.base || outer.owner < inner.owner) && Option.isSome(shared(outer.patterns, inner.patterns)))
                            .map((outer) => ({ inner, outer })),
                    ),
                (first, next) => first.inner.owner === next.inner.owner && first.outer.owner === next.outer.owner && first.inner.base === next.inner.base && first.outer.base === next.outer.base,
            );
            const implementations = new Map<string, ReturnType<typeof Plugin.implementation>>();
            const packaged = new Set(Record.values(projectGraph.externalNodes ?? {}).map(({ data }) => data.packageName));
            const implementationOf = (executor: string) => implementations.getOrInsertComputed(executor, () => Plugin.implementation({ workspaceRoot: root, executor, isProject: (at) => roots.has(at) }));
            const unhashed = inspected.flatMap(({ task, files, external }) => {
                const held = projectGraph.nodes[task.target.project]?.data.targets?.[task.target.target];
                const named: unknown = task.target.configuration === undefined ? undefined : held?.configurations?.[task.target.configuration];
                const hashed = new Set(files);
                const versions = new Set(external.map((name) => name.replace(/(?<=.)@[^\/@]+$/v, '')));
                return Array.dedupe(Plugin.executors({ executor: held?.executor, options: { ...held?.options, ...(Predicate.isObject(named) && named) } })).flatMap((name) => {
                    const { files: modules, packages } = implementationOf(name);
                    const missing = [
                        ...Array.sort(
                            modules.filter((file) => !hashed.has(file)),
                            Order.String,
                        ),
                        ...packages.filter((each) => packaged.has(each) && !versions.has('AllExternalDependencies') && !versions.has(`npm:${each}`)),
                    ];
                    return missing.length === 0 ? [] : [{ sourceProject: task.target.project, message: `${task.id} runs ${name} and hashes no ${missing.join(', ')}, state every module and package it loads in its inputs` }];
                });
            });
            const launch = NxWorkspace.relativize(realRoot, fileURLToPath(import.meta.resolve('@rasm/nx/launch')));
            const unlaunched = declared.flatMap(({ node, configuration: { executor, metadata }, id }) =>
                Array.fromNullishOr(metadata?.['launch'] === undefined ? undefined : executor)
                    .filter((name) => {
                        const { files, packages } = implementationOf(name);
                        return !files.includes(launch) && !packages.includes(NxWorkspace.library.name);
                    })
                    .map((name) => ({ sourceProject: node.name, message: `${id} states a launch policy ${name} never applies, give that executor .with(Launch)` })),
            );
            // Generated files each hashed script imports, whichever task writes them
            const { edges } = Plugin.imports({ workspaceRoot: root, files: [...owners.keys()].filter((file) => SCRIPT.test(file)), follow: (at) => basename(at) === 'package.json' || (NxWorkspace.isWorkspacePath(NxWorkspace.relativize(realRoot, at)) && isGitIgnored(NxWorkspace.relativize(realRoot, at))) });
            const generated = Map.groupBy(
                edges.map(([from, to]) => ({ from: NxWorkspace.relativize(root, from), to: NxWorkspace.relativize(realRoot, to) })),
                Struct.get('from'),
            );
            const producing = new Map<string, readonly string[]>();
            const inputsByTask = new Map(cached.map((entry) => [entry.id, entry]));
            const unproduced = Array.dedupeWith(
                inspected.flatMap(({ task, owner, files }) => {
                    const { root: folder = '.' } = projectGraph.nodes[task.target.project]?.data ?? {};
                    const program = files.includes(posix.join(folder, 'tsconfig.json')) ? new Set(Reach.from([task.target.project], (name) => (projectGraph.dependencies[name] ?? []).map(Struct.get('target')))) : new Set<string>();
                    const imported = files.filter((file) => program.has(owners.get(file) ?? '')).flatMap((file) => (generated.get(file) ?? []).map(({ to }) => ({ read: escapeGlob(to), named: `${to} through ${file}` })));
                    const stated = (inputsByTask.get(owner)?.read ?? []).filter(Struct.get('ignored')).map(({ fileset }) => ({ read: located(fileset), named: fileset }));
                    return [...stated, ...imported].flatMap(({ read, named }) =>
                        producing
                            .getOrInsertComputed(read, () => {
                                const at = literalFolder(read);
                                return Array.dedupe(writers.filter(({ base, patterns }) => (NxWorkspace.isContained(posix.relative(base, at)) || NxWorkspace.isContained(posix.relative(at, base))) && Option.isSome(shared(patterns, [read]))).map(Struct.get('owner')));
                            })
                            .filter((producer) => producer !== owner && !upstream(task.id).has(producer))
                            .map((producer) => ({ sourceProject: task.target.project, message: `${owner} reads ${named}, which ${producer} writes and no dependency of ${owner} runs, depend on ${producer}` })),
                    );
                }),
                (first, next) => first.message === next.message,
            );
            const hashedProjects = new Set([...inspected.map(({ task }) => task.target.project), ...owners.values()]);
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
                Filter.fromPredicate(({ variable }) => NxWorkspace.isMachineVariable(variable)),
            );
            const taskViolations: ConformanceViolation[] = [
                ...cacheable.filter(({ id }) => cleaners.some((cleaner) => upstream(id).has(cleaner))).map(({ id, target }) => ({ sourceProject: target.project, message: `${id} is cached and runs or depends on a ${CLEANER} task, drop the cache or that dependsOn entry` })),
                ...outputFolders
                    .filter(({ base }) => NxWorkspace.isContained(base) && (base === '.' || !isGitIgnored(base)))
                    .map(({ project, label, base }) => ({ sourceProject: project, message: `${label} writes ${base}, which git does not ignore, so a replay deletes workspace files there, write it under an ignored folder` })),
                ...outputFolders
                    .filter(({ base }) => base !== '.' && isGitIgnored(base) && !nxCombinedIgnored.isIgnoredDirectory(base) && !nxCombinedIgnored.isIgnoredFile(base))
                    .map(({ project, label, base }) => ({ sourceProject: project, message: `${label} writes ${base}, which .gitignore ignores but .nxignore re-includes, align .nxignore with .gitignore` })),
                ...overlaps.map(({ inner, outer }) => ({ sourceProject: outer.project, message: `${outer.label} writes ${outer.base}, which holds ${inner.base} of ${inner.label}` })),
                ...unhashed,
                ...unlaunched,
                ...unproduced,
                ...cached.flatMap(({ node, id, read }) =>
                    Array.difference(
                        read.filter(({ fileset, ignored }) => !GLOB_SYNTAX.test(fileset) && !outside(fileset) && tree.isFile(unescaped(fileset)) && (ignored || !isGitIgnored(unescaped(fileset)))).map(({ fileset }) => posix.normalize(unescaped(fileset))),
                        planned.get(id)?.files ?? [],
                    ).map((fileset) => ({ sourceProject: node.name, message: `${id} states ${fileset} and an exclusion among its inputs drops it, scope that exclusion to the files it belongs to` })),
                ),
                ...configStrings.filter(({ text }) => matchesMachinePath(text)).map(({ project, at, text }) => ({ sourceProject: project, message: `${at} holds ${text}, which names a folder of this machine, state it relative to {workspaceRoot} or {projectRoot}` })),
                ...outputFolders.filter(({ base }) => outside(base)).map(({ project, label, base }) => ({ sourceProject: project, message: `${label} writes ${base} outside the workspace, write it under an ignored folder inside` })),
                ...cached.flatMap(({ node, id, read }) =>
                    read
                        .map(Struct.get('fileset'))
                        .filter(outside)
                        .map((fileset) => ({ sourceProject: node.name, message: `${id} hashes ${fileset} outside the workspace, move it inside` })),
                ),
                ...cwds.filter(({ cwd }) => outside(cwd)).map(({ project, label, cwd }) => ({ sourceProject: project, message: `${label} runs in ${cwd} outside the workspace, run it inside` })),
                ...cached.flatMap(({ node, id, read, excluded }) =>
                    (labelsByTask[id] ?? []).flatMap(({ label, outputs }) => {
                        const files = planned.get(id)?.files ?? [];
                        const captured = matchOutputPaths(outputs, files);
                        const own = files.filter((file, index) => captured[index] === true && isGitIgnored(file));
                        return Array.dedupeWith(writersByLabel[label] ?? [], (first, next) => first.base === next.base)
                            .filter(({ base }) => base !== '.' && isGitIgnored(base))
                            .flatMap(({ base, patterns }) =>
                                Array.match(
                                    own.filter((file) => NxWorkspace.isContained(posix.relative(base, file))),
                                    {
                                        onEmpty: () => read.filter(({ fileset, ignored }) => (ignored || NxWorkspace.isContained(posix.relative(base, literalFolder(fileset)))) && Option.isSome(shared(patterns, [located(fileset), ...(ignored ? [] : excluded)]))).map(Struct.get('fileset')),
                                        onNonEmpty: Function.identity<readonly string[]>,
                                    },
                                ).map((held) => ({ sourceProject: node.name, message: `${label} hashes ${held} inside its own output ${base}, exclude outputs from its inputs` })),
                            );
                    }),
                ),
                ...staticEnv.map(({ id, project, variable }) => ({ sourceProject: project, message: `${id} hashes ${variable}, which is a machine-local environment variable, drop it from the inputs` })),
                ...inspected.flatMap(({ task: { id, target }, runtime }) =>
                    Array.dedupe(runtime)
                        .filter(NxWorkspace.isMachineCommand)
                        .map((command) => ({ sourceProject: target.project, message: `${id} hashes machine-specific runtime input ${Formatter.formatJson(command)}, drop machine-local commands or paths` })),
                ),
            ];
            const envViolations = yield* Effect.filterMapEffect(dynamicEnv, ({ id, project, variable }) =>
                Config.option(Config.String(variable)).pipe(
                    Config.map((found) =>
                        found.pipe(
                            Option.filter((held) => matchesMachinePath(held) || (outside(held) && !NxWorkspace.isStorePath(held))),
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
