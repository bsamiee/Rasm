import { posix } from 'node:path';
import { escapeGlob, type NxJsonConfiguration, type ProjectFileMap, type ProjectGraph } from '@nx/devkit';
import { isCacheableTask } from '@nx/devkit/internal';
import { Array, Cause, type Data, Effect, Graph, Match, Number, Option, Order, pipe, Predicate, Record, Struct } from 'effect';
import { expandNamedInput, extractPatternsFromFileSets, filterUsingGlobPatterns, getInputs, getNamedInputs } from 'nx/src/hasher/task-hasher';
import { createTaskPlanningContext } from 'nx/src/hasher/task-planning-context';
import { formatAffectedReason, hydrateExplanation } from 'nx/src/project-graph/affected/affected-reasons';
import { selectAffectedTasks } from 'nx/src/project-graph/affected/affected-tasks';
import { WholeFileChange } from 'nx/src/project-graph/file-utils';
import { findMatchingProjects } from 'nx/src/utils/find-matching-projects';

// --- [TYPES] ---------------------------------------------------------------------------

type Probe = Data.TaggedEnum<
    Record.ReadonlyRecord<'LeafSource' | 'TestFile' | 'SharedLib' | 'BenchOnlyEdit' | 'TestOnlyEdit' | 'SharedColorProbe', { readonly ecosystem: keyof typeof ECOSYSTEMS; readonly project: string; readonly file: string; readonly allowedProjects: readonly string[] }> & {
        readonly Readme: { readonly project: string; readonly file: string };
    }
>;

// --- [CONSTANTS] -----------------------------------------------------------------------

const TARGETS = ['check', 'build', 'test'];
const CATCH_ALL = new Set(['*', '**']);
const COLOR_PROJECT = '@rasm/color';

const ECOSYSTEMS = {
    typescript: { technologies: new Set(['typescript', 'vite', 'vitest', 'playwright', 'chrome', 'uxp', 'cloudflare']), source: /\.[cm]?ts$/u, test: /\.(?:test|spec|bench|media)\.[cm]?ts$/u },
    python: { technologies: new Set(['python', 'uv', 'blender', 'pixi']), source: /\.py$/u, test: /(?:^|\/)(?:(?:test|case|ui|bench)_[^/]+|[^/]+_test|conftest)\.py$/u },
    rust: { technologies: new Set(['rust', 'cargo']), source: /\.rs$/u, test: /(?:^|\/)(?:tests|benches)\//u },
    dotnet: { technologies: new Set(['dotnet', 'csharp']), source: /\.cs$/u, test: /(?:Tests?|Benchmarks?)\.cs$/u },
    cpp: { technologies: new Set(['cpp', 'cmake']), source: /\.(?:cpp|cc|cxx|hpp|h|mm|m)$/u, test: /(?:test|bench)[^/]*\.(?:cpp|cc|cxx|mm)$/iu },
    swift: { technologies: new Set(['swift', 'xcode', 'apple']), source: /\.swift$/u, test: /(?:Tests?|Benchmarks?)\.swift$/u },
};

// --- [OPERATIONS] ----------------------------------------------------------------------

const verb = (target: string, name: string) => target === name || target.startsWith(`${name}--`);
const isTestTree = (path: string) => path.startsWith('tests/');
const normalizePattern = (pattern: string, projectRoot: string) => pattern.replace('{workspaceRoot}/', '').replace('{projectRoot}', escapeGlob(projectRoot)).replace(/^\.\//u, '');

const closure = (graph: ProjectGraph) => {
    const names = Record.keys(graph.nodes);
    const index = new Map(names.map((name, at) => [name, at] as const));
    const indexes = (projects: readonly string[]) => projects.flatMap((project) => Option.toArray(Option.fromUndefinedOr(index.get(project))));
    const built = Graph.fromSnapshot({
        type: 'directed',
        nodes: names.map((data, at) => ({ index: at, data })),
        edges: Record.toEntries(graph.dependencies)
            .flatMap(([project, edges]) => Array.cartesian(indexes([project]), indexes(edges.map(Struct.get('target')))))
            .map(([source, target], at) => ({ index: at, source, target, data: undefined })),
    });
    return (projects: readonly string[], direction: Graph.Direction) => new Set(built.pipe(Graph.dfs({ start: indexes(projects).flatMap((at) => ({ outgoing: Graph.successors, incoming: Graph.predecessors })[direction](built, at)), direction }), Graph.values));
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const Probe = {
    select: (graph: ProjectGraph, files: ProjectFileMap): readonly Probe[] => {
        const within = closure(graph);
        const projects = Record.toEntries(graph.nodes)
            .filter(([, { data }]) => data.root !== '.')
            .toSorted(Order.mapInput(Order.String, ([name]) => name))
            .map(([project, { data }]) => ({
                project,
                data,
                held: (files[project] ?? []).map(Struct.get('file')),
                allowedProjects: within([project], 'incoming').add(project).values().toArray().toSorted(Order.String),
                cacheable: Record.values(data.targets ?? {}).some(({ cache }) => cache === true),
            }));
        const selectFirst = <Tag extends Exclude<Probe['_tag'], 'Readme'>>({ _tag, ecosystem, candidates, accept }: { readonly _tag: Tag; readonly ecosystem: keyof typeof ECOSYSTEMS; readonly candidates: typeof projects; readonly accept: (file: string) => boolean }) =>
            Array.findFirst(candidates.toSorted(Order.mapInput(Order.flip(Order.Boolean), Struct.get('cacheable'))), ({ project, held, allowedProjects }) =>
                Option.liftPredicate(held.filter(accept), Array.isReadonlyArrayNonEmpty<string>).pipe(
                    Option.map(Array.min(Order.String)),
                    Option.map((file) => ({ _tag, ecosystem, project, file, allowedProjects }) satisfies Probe),
                ),
            );
        const belongsTo = (ecosystem: keyof typeof ECOSYSTEMS) => {
            const { technologies, source } = ECOSYSTEMS[ecosystem];
            return projects.filter(({ data, held }) => Array.match(data.metadata?.technologies ?? [], { onEmpty: () => held.some((file) => source.test(file)), onNonEmpty: (named) => !technologies.isDisjointFrom(new Set(named)) }));
        };
        const dependents = Order.mapInput(Order.Number, ({ allowedProjects }: { readonly allowedProjects: readonly string[] }) => allowedProjects.length);
        const tsProjects = belongsTo('typescript');
        const tsTestProjects = tsProjects.filter(({ data }) => isTestTree(data.root));
        return [
            ...Record.toEntries(ECOSYSTEMS).flatMap(([ecosystem, { source, test }]) => {
                const owned = belongsTo(ecosystem);
                return Array.getSomes([
                    selectFirst({
                        _tag: 'LeafSource',
                        ecosystem,
                        candidates: owned.filter(({ allowedProjects, data }) => allowedProjects.length === 1 && !isTestTree(data.root)),
                        accept: (file) => source.test(file) && !test.test(file) && !isTestTree(file) && !/(?:^|\/)fixtures\//u.test(file) && !/\.fuzz\./u.test(file) && !/(?:^|\/)(?:Package\.swift|build\.rs|setup\.py)$|\.config\.[cm]?ts$/u.test(file),
                    }),
                    selectFirst({
                        _tag: 'TestFile',
                        ecosystem,
                        candidates: owned.filter(({ data }) => Record.keys(data.targets ?? {}).some((target) => verb(target, 'test'))).toSorted(dependents),
                        accept: (file) => source.test(file) && test.test(file),
                    }),
                    selectFirst({
                        _tag: 'SharedLib',
                        ecosystem,
                        candidates: owned.filter(({ allowedProjects, data }) => allowedProjects.length > 1 && !isTestTree(data.root)).toSorted(Order.flip(dependents)),
                        accept: (file) => source.test(file) && !test.test(file) && !isTestTree(file),
                    }),
                ]);
            }),
            ...Array.getSomes([
                selectFirst({ _tag: 'BenchOnlyEdit', ecosystem: 'typescript', candidates: tsTestProjects, accept: (file) => isTestTree(file) && file.endsWith('.bench.ts') }),
                selectFirst({ _tag: 'TestOnlyEdit', ecosystem: 'typescript', candidates: tsTestProjects, accept: (file) => isTestTree(file) && file.endsWith('.test.ts') }),
                Option.liftPredicate('libs/typescript/graphics/color/color.ts', (file) => COLOR_PROJECT in graph.nodes && (files[COLOR_PROJECT] ?? []).some((entry) => entry.file === file)).pipe(
                    Option.map((file) => ({ _tag: 'SharedColorProbe', ecosystem: 'typescript', project: COLOR_PROJECT, file, allowedProjects: within([COLOR_PROJECT], 'incoming').add(COLOR_PROJECT).values().toArray().toSorted(Order.String) }) satisfies Probe),
                ),
                Array.findFirst(projects, ({ project, data, held }) =>
                    Option.map(
                        Array.findFirst(held, (file) => file === posix.join(data.root, 'README.md')),
                        (file) => ({ _tag: 'Readme', project, file }) satisfies Probe,
                    ),
                ),
            ]),
        ];
    },
    evaluate: Effect.fnUntraced(function* (graph: ProjectGraph, nxJson: NxJsonConfiguration, probes: readonly Probe[]) {
        const context = createTaskPlanningContext(graph, nxJson);
        const within = closure(graph);
        const targets = Array.dedupe(
            Record.values(graph.nodes)
                .flatMap(({ data }) => Record.keys(data.targets ?? {}))
                .filter((target) => TARGETS.some((name) => verb(target, name))),
        );
        const results = yield* Effect.forEach(
            probes,
            Effect.fnUntraced(function* (probe) {
                const node = yield* Effect.fromNullishOr(graph.nodes[probe.project]);
                const selected = yield* Effect.tryPromise({
                    try: () => selectAffectedTasks(graph, nxJson, context, { targets, changedFiles: [probe.file], overrides: {}, extraTargetDependencies: {}, excludeTaskDependencies: false, exclude: [], explain: true }, { touchedFiles: [{ file: probe.file, getChanges: () => [new WholeFileChange()] }] }),
                    catch: (cause) => new Cause.UnknownError(cause, `Failed to compute affected tasks for probe ${probe.file}`),
                });
                const explanation = hydrateExplanation(yield* Effect.fromNullishOr(selected.explanation));
                const named: NonNullable<NxJsonConfiguration['namedInputs']> = getNamedInputs(nxJson, node);
                const tasks = Record.values(selected.taskGraph.tasks);
                const cacheable = tasks.filter(isCacheableTask);
                const invalidated = cacheable.filter(({ id }) => selected.affectedTaskIds.has(id)).toSorted(Order.mapInput(Order.String, Struct.get('id')));
                const required = new Set(tasks.filter(({ target }) => verb(target.target, 'test')).flatMap(({ id, target }) => (selected.taskGraph.dependencies[id] ?? []).map(Struct.get('id')).filter((dependency) => selected.taskGraph.tasks[dependency]?.target.project === target.project)));
                const excluded =
                    Predicate.isTagged(probe, 'TestFile') &&
                    named['production'] !== undefined &&
                    filterUsingGlobPatterns(
                        node.data.root,
                        [{ file: probe.file, hash: '' }],
                        extractPatternsFromFileSets(expandNamedInput('production', named)).map((pattern) => pattern.replace('{workspaceRoot}/', '')),
                    ).length === 0;
                const isAccounted = (taskId: string, seen: ReadonlySet<string>, allowedProjects: readonly string[]): boolean => {
                    const targetTask = selected.taskGraph.tasks[taskId];
                    const reasons = Array.dedupe([...(explanation.affected[taskId] ?? []), ...(explanation.upstream[taskId] ?? [])]);
                    if (targetTask === undefined || !Array.isReadonlyArrayNonEmpty(reasons)) {
                        return false;
                    }
                    const taskInputs = getInputs(targetTask, graph, nxJson);
                    const taskRoot = graph.nodes[targetTask.target.project]?.data.root ?? '';
                    const projectPatterns = taskInputs.projectInputs
                        .filter(({ projects, dependencies }) => new Set(projects).isDisjointFrom(CATCH_ALL) && (dependencies === true ? within(findMatchingProjects(projects, graph.nodes), 'outgoing') : new Set(findMatchingProjects(projects, graph.nodes))).has(probe.project))
                        .flatMap(({ input }) => extractPatternsFromFileSets(expandNamedInput(input, named)))
                        .filter((pattern) => !pattern.startsWith('!'))
                        .map((pattern) => normalizePattern(pattern, node.data.root));
                    const exactSelf = extractPatternsFromFileSets(taskInputs.selfInputs)
                        .filter((pattern) => !pattern.startsWith('!'))
                        .map((pattern) => normalizePattern(pattern, taskRoot))
                        .filter((pattern) => !/[*?{[]/u.test(pattern));
                    const exactDeps = within([targetTask.target.project], 'outgoing').has(probe.project)
                        ? taskInputs.depsFilesets
                              .map(({ fileset }) => fileset)
                              .filter((pattern) => !pattern.startsWith('!'))
                              .map((pattern) => normalizePattern(pattern, node.data.root))
                              .filter((pattern) => !/[*?{[]/u.test(pattern))
                        : [];
                    const declared = new Set([...projectPatterns, ...exactSelf, ...exactDeps]);
                    return reasons.every(({ kind, pattern, producer }) =>
                        kind === 'input-file'
                            ? pattern !== undefined && declared.has(pattern)
                            : kind === 'dependent-output' &&
                              producer !== undefined &&
                              !seen.has(producer) &&
                              Option.exists(Option.fromUndefinedOr(selected.taskGraph.tasks[producer]), (producerTask) => allowedProjects.includes(producerTask.target.project) || isAccounted(producer, new Set([...seen, taskId]), allowedProjects)),
                    );
                };
                const falseInvalidations = invalidated
                    .filter((task) => {
                        const production = (graph.nodes[task.target.project]?.data.targets?.[task.target.target]?.inputs ?? []).some((entry) => entry === 'production' || (Predicate.isObject(entry) && 'input' in entry && entry.input === 'production' && !('projects' in entry) && !('dependencies' in entry)));
                        const isRootCheck = graph.nodes[task.target.project]?.data.root === '.' && verb(task.target.target, 'check');
                        const outsideAllowed = (allowedProjects: readonly string[]) => !isRootCheck && !allowedProjects.includes(task.target.project) && !isAccounted(task.id, new Set(), allowedProjects);
                        return Match.value(probe).pipe(
                            Match.tagsExhaustive({
                                Readme: () => true,
                                LeafSource: ({ allowedProjects }) => outsideAllowed(allowedProjects),
                                SharedLib: ({ allowedProjects }) => outsideAllowed(allowedProjects),
                                SharedColorProbe: ({ allowedProjects }) => outsideAllowed(allowedProjects),
                                TestFile: ({ allowedProjects }) => outsideAllowed(allowedProjects) || (excluded && verb(task.target.target, 'build') && (production || !required.has(task.id))),
                                BenchOnlyEdit: ({ allowedProjects }) => verb(task.target.target, 'build') || verb(task.target.target, 'test') || outsideAllowed(allowedProjects),
                                TestOnlyEdit: ({ allowedProjects }) => verb(task.target.target, 'build') || outsideAllowed(allowedProjects),
                            }),
                        );
                    })
                    .map((task) => ({
                        taskId: task.id,
                        ...task.target,
                        reason: Array.match(explanation.affected[task.id] ?? explanation.upstream[task.id] ?? [], { onEmpty: () => 'affected without explanation', onNonEmpty: (reasons) => reasons.map((reason) => formatAffectedReason(reason)).join('; ') }),
                    }));
                return { probe, totalTasks: cacheable.length, affectedTasks: invalidated.length, cacheHitRatePct: cacheable.length === 0 ? 100 : Number.round((1 - invalidated.length / cacheable.length) * 100, 2), falseInvalidations };
            }),
        );
        return {
            totalFalseInvalidations: Number.sumAll(results.map(({ falseInvalidations }) => falseInvalidations.length)),
            readmeAffectedTasks: Number.sumAll(results.filter(({ probe }) => Predicate.isTagged(probe, 'Readme')).map(Struct.get('affectedTasks'))),
            minLeafCacheHitRatePct: pipe(
                results.filter(({ probe }) => Predicate.isTagged(probe, 'LeafSource')).map(Struct.get('cacheHitRatePct')),
                Array.reduce(100, (low, rate) => Number.min(low, rate)),
            ),
            results,
        };
    }),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Probe };
