import { join, posix } from 'node:path';
import { escapeGlob, type NxJsonConfiguration, type ProjectFileMap, type ProjectGraph, readJsonFile, type TargetConfiguration, type Task, type TaskGraph } from '@nx/devkit';
import { createProjectRootMappings, isCacheableTask } from '@nx/devkit/internal';
import { Array, Cause, Effect, Graph, Option, Order, pipe, Predicate, Record, Result, Schema, Struct } from 'effect';
import { readNxJson } from 'nx/src/config/nx-json';
import { expandNamedInput, extractPatternsFromFileSets, filterUsingGlobPatterns, getInputs, getNamedInputs } from 'nx/src/hasher/task-hasher';
import { createTaskPlanningContext } from 'nx/src/hasher/task-planning-context';
import { type AffectedExplanation, formatAffectedReason, hydrateExplanation } from 'nx/src/project-graph/affected/affected-reasons';
import { selectAffectedTasks } from 'nx/src/project-graph/affected/affected-tasks';
import { WholeFileChange } from 'nx/src/project-graph/file-utils';
import { findMatchingProjects } from 'nx/src/utils/find-matching-projects';
import { getNxWorkspaceFilesFromContext } from 'nx/src/utils/workspace-context';

// --- [TYPES] ---------------------------------------------------------------------------

interface EcosystemDefinition {
    readonly id: typeof Ecosystem.Type;
    readonly technologies: readonly string[];
    readonly extensions: readonly string[];
    readonly testPattern: RegExp;
}

interface EvaluateInput {
    readonly projectGraph: ProjectGraph;
    readonly nxJson: NxJsonConfiguration;
    readonly probes: readonly Probe[];
    readonly targets: readonly string[];
    readonly packageJson?: Readonly<Record<string, unknown>>;
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const DEFAULT_TARGETS = ['check', 'build', 'test'] as const;

const ECOSYSTEMS: readonly EcosystemDefinition[] = [
    { id: 'typescript', technologies: ['typescript', 'vite', 'vitest', 'playwright', 'chrome', 'uxp', 'cloudflare'], extensions: ['.ts', '.mts', '.cts'], testPattern: /\.(?:test|spec|bench|media)\.[cm]?ts$/u },
    { id: 'python', technologies: ['python', 'uv', 'blender', 'pixi'], extensions: ['.py'], testPattern: /(?:^|\/)(?:(?:test|case|ui|bench)_[^/]+|[^/]+_test|conftest)\.py$/u },
    { id: 'rust', technologies: ['rust', 'cargo'], extensions: ['.rs'], testPattern: /(?:^|\/)(?:tests|benches)\//u },
    { id: 'dotnet', technologies: ['dotnet', 'csharp'], extensions: ['.cs'], testPattern: /(?:Tests?|Benchmarks?)\.cs$/u },
    { id: 'cpp', technologies: ['cpp', 'cmake'], extensions: ['.cpp', '.cc', '.cxx', '.hpp', '.h', '.mm', '.m'], testPattern: /(?:test|bench)[^/]*\.(?:cpp|cc|cxx|mm)$/iu },
    { id: 'swift', technologies: ['swift', 'xcode', 'apple'], extensions: ['.swift'], testPattern: /(?:Tests?|Benchmarks?)\.swift$/u },
];

// --- [MODELS] --------------------------------------------------------------------------

const Ecosystem = Schema.Literals(['typescript', 'python', 'rust', 'dotnet', 'cpp', 'swift', 'docs']);
const ProbeKind = Schema.Literals(['leaf-source', 'test-file', 'shared-lib', 'readme']);
const JsonRecord = Schema.Record(Schema.String, Schema.Unknown);

class Probe extends Schema.Opaque<Probe>()(
    Schema.Struct({
        ecosystem: Ecosystem,
        kind: ProbeKind,
        project: Schema.String,
        file: Schema.String,
        allowedProjects: Schema.Array(Schema.String),
    }),
) {}

class FalseInvalidation extends Schema.Opaque<FalseInvalidation>()(
    Schema.Struct({
        taskId: Schema.String,
        project: Schema.String,
        target: Schema.String,
        reason: Schema.String,
    }),
) {}

class ProbeResult extends Schema.Opaque<ProbeResult>()(
    Schema.Struct({
        probe: Probe,
        totalTasks: Schema.Int,
        affectedTasks: Schema.Int,
        cacheHitRatePct: Schema.Finite,
        falseInvalidations: Schema.Array(FalseInvalidation),
    }),
) {}

class InvalidationSummary extends Schema.Opaque<InvalidationSummary>()(
    Schema.Struct({
        targets: Schema.Array(Schema.String),
        probesEvaluated: Schema.Int,
        totalFalseInvalidations: Schema.Int,
        readmeAffectedTasks: Schema.Int,
        minLeafCacheHitRatePct: Schema.Finite,
        results: Schema.Array(ProbeResult),
    }),
) {}

// --- [OPERATIONS] ----------------------------------------------------------------------

const hasExtension = (file: string, extensions: readonly string[]) => extensions.some((ext) => file.endsWith(ext));

const matchesEcosystem = (ecosystem: EcosystemDefinition, technologies: readonly string[], files: readonly string[]) => (technologies.length > 0 ? technologies.some((tech) => ecosystem.technologies.includes(tech)) : files.some((file) => hasExtension(file, ecosystem.extensions)));

const buildDependencyGraph = (projectGraph: ProjectGraph) => {
    const names = Record.keys(projectGraph.nodes).toSorted(Order.String);
    const indexes = new Map(names.map((name, index) => [name, index] as const));
    const edges = names.flatMap((source, sourceIdx) =>
        (projectGraph.dependencies[source] ?? []).flatMap(({ target }) => {
            const targetIdx = indexes.get(target);
            return targetIdx === undefined ? [] : [{ source: sourceIdx, target: targetIdx, data: undefined }];
        }),
    );
    return {
        graph: Graph.fromSnapshot({ type: 'directed', nodes: names.map((data, index) => ({ index, data })), edges: edges.map((edge, index) => ({ ...edge, index })) }),
        indexes,
    };
};

const reverseDependents = (dependencyGraph: ReturnType<typeof buildDependencyGraph>, project: string): readonly string[] => {
    const start = dependencyGraph.indexes.get(project);
    return start === undefined ? [project] : [...dependencyGraph.graph.pipe(Graph.dfs({ start: [start], direction: 'incoming' }), Graph.values)].toSorted(Order.String);
};

const forwardDependencies = (dependencyGraph: ReturnType<typeof buildDependencyGraph>, projectGraph: ProjectGraph, projects: readonly string[]): ReadonlySet<string> => {
    const starts = Array.dedupe(projects.flatMap((project) => (projectGraph.dependencies[project] ?? []).flatMap(({ target }) => Option.toArray(Option.fromUndefinedOr(dependencyGraph.indexes.get(target))))));
    return starts.length === 0 ? new Set() : new Set(dependencyGraph.graph.pipe(Graph.dfs({ start: starts, direction: 'outgoing' }), Graph.values));
};

const isTargetVerb = (target: string, verb: string): boolean => target === verb || target.startsWith(`${verb}--`);

const isCatchAllProjectSelector = (selector: string): boolean => selector === '*' || selector === '**';

const expandPatternForRoot = (root: string, pattern: string): string => {
    const replaced = pattern.replace('{workspaceRoot}/', '').replace('{projectRoot}', escapeGlob(root));
    if (replaced.startsWith('./')) {
        return replaced.slice(2);
    }
    if (replaced.startsWith('!./')) {
        return `!${replaced.slice(3)}`;
    }
    return replaced;
};

const usesProductionInput = (inputs: TargetConfiguration['inputs']): boolean => (inputs ?? []).some((entry) => entry === 'production' || (Predicate.isObject(entry) && 'input' in entry && entry.input === 'production' && !('projects' in entry) && !('dependencies' in entry)));

const isBuildRequiredForProjectTests = (task: Task, taskGraph: TaskGraph, projectGraph: ProjectGraph): boolean => {
    const { project, target } = task.target;
    const targetConfig = projectGraph.nodes[project]?.data.targets?.[target];
    if (targetConfig === undefined || usesProductionInput(targetConfig.inputs)) {
        return false;
    }
    return Record.values(taskGraph.tasks).some((candidate) => candidate.target.project === project && isTargetVerb(candidate.target.target, 'test') && (taskGraph.dependencies[candidate.id] ?? []).some(({ id }) => id === task.id));
};

const declaredProjectInputPatterns = (task: Task, probe: Probe, projectGraph: ProjectGraph, nxJson: NxJsonConfiguration, dependencyGraph: ReturnType<typeof buildDependencyGraph>): ReadonlySet<string> => {
    const probeNode = projectGraph.nodes[probe.project];
    if (probeNode === undefined) {
        return new Set();
    }
    const { projectInputs } = getInputs(task, projectGraph, nxJson);
    const probeNamedInputs = getNamedInputs(nxJson, probeNode);
    return new Set(
        projectInputs.flatMap((entry) => {
            if (entry.projects.some(isCatchAllProjectSelector)) {
                return [];
            }
            const matched = findMatchingProjects(entry.projects, projectGraph.nodes);
            const covered = entry.dependencies === true ? forwardDependencies(dependencyGraph, projectGraph, matched) : new Set(matched);
            if (!covered.has(probe.project)) {
                return [];
            }
            return extractPatternsFromFileSets(expandNamedInput(entry.input, probeNamedInputs))
                .map((pattern) => expandPatternForRoot(probeNode.data.root, pattern))
                .filter((pattern) => !pattern.startsWith('!'));
        }),
    );
};

const isAccountedByDeclaredProjectInputs = (task: Task, probe: Probe, projectGraph: ProjectGraph, nxJson: NxJsonConfiguration, dependencyGraph: ReturnType<typeof buildDependencyGraph>, explanation: AffectedExplanation | undefined): boolean => {
    const reasons = explanation?.affected[task.id] ?? [];
    if (reasons.length === 0) {
        return false;
    }
    const declaredPatterns = declaredProjectInputPatterns(task, probe, projectGraph, nxJson, dependencyGraph);
    return declaredPatterns.size > 0 && reasons.every((reason) => reason.kind === 'input-file' && reason.pattern !== undefined && declaredPatterns.has(reason.pattern));
};

const pickProbeFile = (files: readonly string[], extensions: readonly string[], testPattern: RegExp, wantTest: boolean): Option.Option<string> => {
    const matching = files.filter((file) => hasExtension(file, extensions) && testPattern.test(file) === wantTest);
    return Array.isReadonlyArrayNonEmpty(matching) ? Option.some(Array.min(matching, Order.String)) : Option.none();
};

const selectEcosystemProbes = (ecosystem: EcosystemDefinition, projectGraph: ProjectGraph, projectFileMap: ProjectFileMap, dependencyGraph: ReturnType<typeof buildDependencyGraph>): readonly Probe[] => {
    const candidates = Record.keys(projectGraph.nodes)
        .toSorted(Order.String)
        .flatMap((name) => {
            const node = projectGraph.nodes[name];
            if (node === undefined || node.data.root === '.') {
                return [];
            }
            const files = (projectFileMap[name] ?? []).map(Struct.get('file'));
            if (!matchesEcosystem(ecosystem, node.data.metadata?.technologies ?? [], files)) {
                return [];
            }
            const closure = reverseDependents(dependencyGraph, name);
            const targetEntries = Record.toEntries(node.data.targets ?? {});
            return [{ name, files, closure, dependents: closure.length - 1, cacheable: targetEntries.some(([, config]) => config.cache === true), hasTest: targetEntries.some(([target]) => target === 'test' || target.startsWith('test--')) }];
        });

    const pickFirst = (rows: typeof candidates, kind: typeof ProbeKind.Type, wantTest: boolean) =>
        pipe(
            rows.toSorted((left, right) => Number(right.cacheable) - Number(left.cacheable)),
            Array.filterMap(({ name, files, closure }) =>
                Option.match(pickProbeFile(files, ecosystem.extensions, ecosystem.testPattern, wantTest), {
                    onNone: () => Result.failVoid,
                    onSome: (file) => Result.succeed({ ecosystem: ecosystem.id, kind, project: name, file, allowedProjects: closure } satisfies Probe),
                }),
            ),
            Array.head,
        );

    return Array.getSomes([
        pickFirst(
            candidates.filter(({ dependents }) => dependents === 0),
            'leaf-source',
            false,
        ),
        pickFirst(
            candidates.filter(({ hasTest }) => hasTest).toSorted((left, right) => left.dependents - right.dependents || Order.String(left.name, right.name)),
            'test-file',
            true,
        ),
        pickFirst(
            candidates.filter(({ dependents }) => dependents > 0).toSorted((left, right) => right.dependents - left.dependents || Order.String(left.name, right.name)),
            'shared-lib',
            false,
        ),
    ]);
};

const selectReadmeProbe = (projectGraph: ProjectGraph, projectFileMap: ProjectFileMap): Option.Option<Probe> =>
    pipe(
        Record.keys(projectGraph.nodes).toSorted(Order.String),
        Array.filterMap((name) => {
            const node = projectGraph.nodes[name];
            if (node === undefined || node.data.root === '.') {
                return Result.failVoid;
            }
            const expected = posix.join(node.data.root, 'README.md');
            return (projectFileMap[name] ?? []).some(({ file }) => file === expected) ? Result.succeed({ ecosystem: 'docs', kind: 'readme', project: name, file: expected, allowedProjects: [] } satisfies Probe) : Result.failVoid;
        }),
        Array.head,
    );

const selectProbes = (projectGraph: ProjectGraph, projectFileMap: ProjectFileMap): readonly Probe[] => {
    const dependencyGraph = buildDependencyGraph(projectGraph);
    return [...ECOSYSTEMS.flatMap((ecosystem) => selectEcosystemProbes(ecosystem, projectGraph, projectFileMap, dependencyGraph)), ...Option.toArray(selectReadmeProbe(projectGraph, projectFileMap))];
};

const isProductionExcluded = (probe: Probe, projectGraph: ProjectGraph, nxJson: NxJsonConfiguration): boolean => {
    const node = projectGraph.nodes[probe.project];
    if (node === undefined) {
        return false;
    }
    const namedInputs: NonNullable<NxJsonConfiguration['namedInputs']> = { default: [{ fileset: '{projectRoot}/**/*' }], ...nxJson.namedInputs, ...node.data.namedInputs };
    if (namedInputs['production'] === undefined) {
        return false;
    }
    const patterns = extractPatternsFromFileSets(expandNamedInput('production', namedInputs)).map((pattern) => pattern.replace('{workspaceRoot}/', ''));
    return filterUsingGlobPatterns(node.data.root, [{ file: probe.file, hash: '' }], patterns).length === 0;
};

const formatReason = (taskId: string, explanation: AffectedExplanation | undefined): string => {
    const reasons = explanation?.affected[taskId] ?? explanation?.upstream[taskId] ?? [];
    return reasons.length === 0 ? 'affected without explanation' : reasons.map((reason) => formatAffectedReason(reason, false)).join('; ');
};

const evaluateProbe = Effect.fnUntraced(function* (input: Omit<EvaluateInput, 'probes'>, planningContext: ReturnType<typeof createTaskPlanningContext>, dependencyGraph: ReturnType<typeof buildDependencyGraph>, probe: Probe) {
    const selected = yield* Effect.tryPromise({
        try: () =>
            selectAffectedTasks(
                input.projectGraph,
                input.nxJson,
                planningContext,
                { targets: [...input.targets], changedFiles: [probe.file], overrides: {}, extraTargetDependencies: {}, excludeTaskDependencies: false, exclude: [], explain: true },
                { touchedFiles: [{ file: probe.file, getChanges: () => [new WholeFileChange()] }], ...(input.packageJson !== undefined && { packageJson: input.packageJson }) },
            ),
        catch: (cause) => new Cause.UnknownError(cause, `Failed to compute affected tasks for probe ${probe.file}`),
    });
    const explanation = selected.explanation === undefined ? undefined : hydrateExplanation(selected.explanation);
    const cacheable = Record.values(selected.taskGraph.tasks).filter(isCacheableTask);
    const cacheableIds = new Set(cacheable.map(Struct.get('id')));
    const affectedIds = [...selected.affectedTaskIds].filter((id) => cacheableIds.has(id)).toSorted(Order.String);
    const totalTasks = cacheable.length;
    const affectedTasks = affectedIds.length;
    const allowed = new Set(probe.allowedProjects);
    const excludedByProduction = probe.kind === 'test-file' && isProductionExcluded(probe, input.projectGraph, input.nxJson);
    const falseInvalidations: readonly FalseInvalidation[] = affectedIds.flatMap((taskId) => {
        const task = selected.taskGraph.tasks[taskId];
        if (task === undefined) {
            return [];
        }
        const { project, target } = task.target;
        const unexpectedProject = !allowed.has(project) && !isAccountedByDeclaredProjectInputs(task, probe, input.projectGraph, input.nxJson, dependencyGraph, explanation);
        const unexpectedBuild = probe.kind === 'test-file' && excludedByProduction && isTargetVerb(target, 'build') && !isBuildRequiredForProjectTests(task, selected.taskGraph, input.projectGraph);
        const unexpected = probe.kind === 'readme' || unexpectedProject || unexpectedBuild;
        return unexpected ? [{ taskId, project, target, reason: formatReason(taskId, explanation) }] : [];
    });
    return {
        probe,
        totalTasks,
        affectedTasks,
        cacheHitRatePct: totalTasks === 0 ? 100 : Math.round(((totalTasks - affectedTasks) / totalTasks) * 10_000) / 100,
        falseInvalidations,
    } satisfies ProbeResult;
});

const evaluateProbes = Effect.fnUntraced(function* ({ probes, ...rest }: EvaluateInput) {
    const planningContext = createTaskPlanningContext(rest.projectGraph, rest.nxJson);
    const dependencyGraph = buildDependencyGraph(rest.projectGraph);
    const results = yield* Effect.forEach(probes, (probe) => evaluateProbe(rest, planningContext, dependencyGraph, probe));
    const leafRates = results.filter(({ probe }) => probe.kind === 'leaf-source').map(Struct.get('cacheHitRatePct'));
    return {
        targets: [...rest.targets],
        probesEvaluated: results.length,
        totalFalseInvalidations: results.reduce((total, { falseInvalidations }) => total + falseInvalidations.length, 0),
        readmeAffectedTasks: results.filter(({ probe }) => probe.kind === 'readme').reduce((total, { affectedTasks }) => total + affectedTasks, 0),
        minLeafCacheHitRatePct: leafRates.length === 0 ? 100 : Math.min(...leafRates),
        results,
    } satisfies InvalidationSummary;
});

const evaluateWorkspace = Effect.fnUntraced(function* (workspaceRoot: string, projectGraph: ProjectGraph, nxJson: NxJsonConfiguration = readNxJson(workspaceRoot), targets: readonly string[] = DEFAULT_TARGETS) {
    const roots = createProjectRootMappings(projectGraph.nodes);
    const { projectFileMap } = yield* Effect.tryPromise({
        try: () => getNxWorkspaceFilesFromContext(workspaceRoot, Record.fromEntries(roots), false),
        catch: (cause) => new Cause.UnknownError(cause, `Failed to enumerate workspace files for ${workspaceRoot}`),
    });
    const probes = selectProbes(projectGraph, projectFileMap);
    const packageJson = Option.liftThrowable((path: string): unknown => readJsonFile(path))(join(workspaceRoot, 'package.json')).pipe(Option.flatMap(Schema.decodeUnknownOption(JsonRecord)), Option.getOrUndefined);
    return yield* evaluateProbes({ projectGraph, nxJson, probes, targets, ...(packageJson !== undefined && { packageJson }) });
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const invalidation = {
    DEFAULT_TARGETS,
    InvalidationSummary,
    selectProbes,
    evaluateProbes,
    evaluateWorkspace,
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { invalidation };
