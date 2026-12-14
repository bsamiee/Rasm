import { posix } from 'node:path';
import { escapeGlob, type NxJsonConfiguration, type ProjectFileMap, type ProjectGraph, type Task } from '@nx/devkit';
import { filterUsingGlobPatterns, findMatchingProjects, isCacheableTask, WholeFileChange } from '@nx/devkit/internal';
import { Reach } from '@rasm/nx/reach';
import { Array, Cause, type Data, Effect, Function, Match, Number, Option, Order, pipe, Predicate, Record, Struct } from 'effect';
import { expandNamedInput, extractPatternsFromFileSets, getInputs, getNamedInputs } from 'nx/src/hasher/task-hasher';
import { createTaskPlanningContext } from 'nx/src/hasher/task-planning-context';
import { formatAffectedReason, hydrateExplanation } from 'nx/src/project-graph/affected/affected-reasons';
import { selectAffectedTasks } from 'nx/src/project-graph/affected/affected-tasks';

// --- [TYPES] ---------------------------------------------------------------------------

type Invalidation = Data.TaggedEnum<
    Record.ReadonlyRecord<'LeafSource' | 'TestFile' | 'SharedLib' | 'Manifest' | 'BenchOnlyEdit' | 'TestOnlyEdit' | 'SharedFile', { readonly ecosystem: keyof typeof ECOSYSTEMS; readonly project: string; readonly file: string; readonly allowedProjects: readonly string[] }> & {
        readonly Readme: { readonly project: string; readonly file: string };
    }
>;

// --- [CONSTANTS] -----------------------------------------------------------------------

const TARGETS = ['check', 'build', 'test'];
const CATCH_ALL = new Set(['*', '**']);
const FIXTURE = /(?:^|\/)fixtures\//u;

const ECOSYSTEMS = {
    typescript: { technologies: new Set(['typescript', 'vite', 'vitest', 'playwright', 'chrome', 'uxp', 'cloudflare']), source: /\.[cm]?ts$/u, test: /\.(?:test|spec|bench|media)\.[cm]?ts$/u, manifest: /(?:^|\/)package\.json$/u },
    python: { technologies: new Set(['python', 'uv', 'blender']), source: /\.py$/u, test: /(?:^|\/)(?:(?:test|case|ui|bench)_[^/]+|[^/]+_test|conftest)\.py$/u, manifest: /(?:^|\/)pyproject\.toml$/u },
    rust: { technologies: new Set(['rust', 'cargo']), source: /\.rs$/u, test: /(?:^|\/)(?:tests|benches)\//u, manifest: /(?:^|\/)Cargo\.toml$/u },
    dotnet: { technologies: new Set(['dotnet', 'csharp']), source: /\.cs$/u, test: /(?:Tests?|Benchmarks?)\.cs$/u, manifest: /\.csproj$/u },
    cpp: { technologies: new Set(['cpp', 'cmake']), source: /\.(?:cpp|cc|cxx|hpp|h|mm|m)$/u, test: /(?:test|bench)[^/]*\.(?:cpp|cc|cxx|mm)$/iu, manifest: /(?:^|\/)CMakeLists\.txt$/u },
    swift: { technologies: new Set(['swift', 'xcode', 'apple']), source: /\.swift$/u, test: /(?:Tests?|Benchmarks?)\.swift$/u, manifest: /(?:^|\/)Package\.swift$/u },
};

// --- [OPERATIONS] ----------------------------------------------------------------------

const verb = (target: string, name: string) => target === name || target.startsWith(`${name}--`);
const normalizePattern = (pattern: string, projectRoot: string) => pattern.replace('{workspaceRoot}/', '').replace('{projectRoot}', escapeGlob(projectRoot)).replace(/^\.\//u, '');

const closure = (graph: ProjectGraph) => {
    const built = Reach(
        Record.keys(graph.nodes),
        Record.toEntries(graph.dependencies).flatMap(([source, edges]) => edges.map(({ target }) => [source, target] as const)),
    );
    return (projects: readonly string[], direction: 'outgoing' | 'incoming') => new Set(built.reach(projects, direction, true));
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const Invalidation = {
    select: (graph: ProjectGraph, files: ProjectFileMap, { testRoot, sharedFile }: { readonly testRoot: string; readonly sharedFile?: { readonly ecosystem: keyof typeof ECOSYSTEMS; readonly project: string; readonly file: string } | undefined }): readonly Invalidation[] => {
        const within = closure(graph);
        const isTestTree = (path: string) => path.startsWith(`${testRoot}/`);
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
        const selectFirst = <Tag extends Exclude<Invalidation['_tag'], 'Readme'>>({ _tag, ecosystem, candidates, accept }: { readonly _tag: Tag; readonly ecosystem: keyof typeof ECOSYSTEMS; readonly candidates: typeof projects; readonly accept: (file: string) => boolean }) =>
            Array.findFirst(candidates.toSorted(Order.mapInput(Order.flip(Order.Boolean), Struct.get('cacheable'))), ({ project, held, allowedProjects }) =>
                Option.liftPredicate(held.filter(accept), Array.isReadonlyArrayNonEmpty<string>).pipe(
                    Option.map(Array.min(Order.String)),
                    Option.map((file) => ({ _tag, ecosystem, project, file, allowedProjects }) satisfies Invalidation),
                ),
            );
        const belongsTo = (ecosystem: keyof typeof ECOSYSTEMS) => {
            const { technologies, source } = ECOSYSTEMS[ecosystem];
            return projects.filter(({ data, held }) => Array.match(data.metadata?.technologies ?? [], { onEmpty: () => held.some((file) => source.test(file)), onNonEmpty: (named) => !technologies.isDisjointFrom(new Set(named)) }));
        };
        const dependents = Order.mapInput(Order.Number, ({ allowedProjects }: { readonly allowedProjects: readonly string[] }) => allowedProjects.length);
        const tsProjects = belongsTo('typescript');
        const tsTestProjects = tsProjects.filter(({ data }) => isTestTree(data.root));
        const tsShared = tsProjects.filter(({ allowedProjects, data }) => allowedProjects.length > 1 && !isTestTree(data.root)).toSorted(Order.flip(dependents));
        const sharedFileProbe =
            sharedFile === undefined
                ? selectFirst({
                      _tag: 'SharedFile',
                      ecosystem: 'typescript',
                      candidates: tsShared.filter(({ project, allowedProjects }) => allowedProjects.some((other) => other !== project && !isTestTree(graph.nodes[other]?.data.root ?? ''))).slice(1),
                      accept: (file) => ECOSYSTEMS.typescript.source.test(file) && !ECOSYSTEMS.typescript.test.test(file) && !isTestTree(file),
                  })
                : Array.findFirst(projects, ({ project, held, allowedProjects }) => (project === sharedFile.project && held.includes(sharedFile.file) ? Option.some({ _tag: 'SharedFile', ...sharedFile, allowedProjects } satisfies Invalidation) : Option.none()));
        return [
            ...Record.toEntries(ECOSYSTEMS).flatMap(([ecosystem, { source, test, manifest }]) => {
                const owned = belongsTo(ecosystem);
                const shared = owned.filter(({ allowedProjects, data }) => allowedProjects.length > 1 && !isTestTree(data.root)).toSorted(Order.flip(dependents));
                return Array.getSomes([
                    selectFirst({
                        _tag: 'LeafSource',
                        ecosystem,
                        candidates: owned.filter(({ allowedProjects, data }) => allowedProjects.length === 1 && !isTestTree(data.root)),
                        accept: (file) => source.test(file) && !test.test(file) && !isTestTree(file) && !FIXTURE.test(file) && !/\.fuzz\./u.test(file) && !/(?:^|\/)(?:Package\.swift|build\.rs|setup\.py)$|\.config\.[cm]?ts$/u.test(file),
                    }),
                    selectFirst({
                        _tag: 'TestFile',
                        ecosystem,
                        candidates: owned.filter(({ data }) => Record.keys(data.targets ?? {}).some((target) => verb(target, 'test'))).toSorted(dependents),
                        accept: (file) => source.test(file) && test.test(file) && !FIXTURE.test(file),
                    }),
                    selectFirst({
                        _tag: 'SharedLib',
                        ecosystem,
                        candidates: shared,
                        accept: (file) => source.test(file) && !test.test(file) && !isTestTree(file),
                    }),
                    selectFirst({
                        _tag: 'Manifest',
                        ecosystem,
                        candidates: shared,
                        accept: (file) => manifest.test(file),
                    }),
                ]);
            }),
            ...Array.getSomes([
                selectFirst({ _tag: 'BenchOnlyEdit', ecosystem: 'typescript', candidates: tsTestProjects, accept: (file) => isTestTree(file) && file.endsWith('.bench.ts') }),
                selectFirst({ _tag: 'TestOnlyEdit', ecosystem: 'typescript', candidates: tsTestProjects, accept: (file) => isTestTree(file) && file.endsWith('.test.ts') }),
                sharedFileProbe,
                Array.findFirst(projects, ({ project, data, held }) =>
                    Option.map(
                        Array.findFirst(held, (file) => file === posix.join(data.root, 'README.md')),
                        (file) => ({ _tag: 'Readme', project, file }) satisfies Invalidation,
                    ),
                ),
            ]),
        ];
    },
    evaluate: Effect.fnUntraced(function* (graph: ProjectGraph, nxJson: NxJsonConfiguration, probes: readonly Invalidation[]) {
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
                const isAccounted = (targetTask: Task, seen: ReadonlySet<string>, allowedProjects: readonly string[]): boolean => {
                    const reasons = Array.dedupe([...(explanation.affected[targetTask.id] ?? []), ...(explanation.upstream[targetTask.id] ?? [])]);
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
                    return (
                        Array.isReadonlyArrayNonEmpty(reasons) &&
                        reasons.every(({ kind, pattern, producer }) =>
                            kind === 'input-file'
                                ? pattern !== undefined && declared.has(pattern)
                                : kind === 'dependent-output' &&
                                  producer !== undefined &&
                                  !seen.has(producer) &&
                                  Option.exists(Option.fromUndefinedOr(selected.taskGraph.tasks[producer]), (producerTask) => allowedProjects.includes(producerTask.target.project) || isAccounted(producerTask, new Set([...seen, targetTask.id]), allowedProjects)),
                        )
                    );
                };
                const falseInvalidations = invalidated
                    .filter((task) => {
                        const production = (graph.nodes[task.target.project]?.data.targets?.[task.target.target]?.inputs ?? []).some((entry) => entry === 'production' || (Predicate.isObject(entry) && 'input' in entry && entry.input === 'production' && !('projects' in entry) && !('dependencies' in entry)));
                        const isRootCheck = graph.nodes[task.target.project]?.data.root === '.' && verb(task.target.target, 'check');
                        const outsideAllowed = (allowedProjects: readonly string[]) => !isRootCheck && !allowedProjects.includes(task.target.project) && !isAccounted(task, new Set(), allowedProjects);
                        return Match.value(probe).pipe(
                            Match.tag('Readme', Function.constTrue),
                            Match.tag('LeafSource', 'SharedLib', 'Manifest', 'SharedFile', ({ allowedProjects }) => outsideAllowed(allowedProjects)),
                            Match.tag('TestFile', ({ allowedProjects }) => outsideAllowed(allowedProjects) || (excluded && verb(task.target.target, 'build') && (production || !required.has(task.id)))),
                            Match.tag('BenchOnlyEdit', ({ allowedProjects }) => verb(task.target.target, 'build') || verb(task.target.target, 'test') || outsideAllowed(allowedProjects)),
                            Match.tag('TestOnlyEdit', ({ allowedProjects }) => verb(task.target.target, 'build') || outsideAllowed(allowedProjects)),
                            Match.exhaustive,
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

export { Invalidation };
