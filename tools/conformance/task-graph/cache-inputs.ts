import { realpathSync } from 'node:fs';
import { homedir, tmpdir } from 'node:os';
import { resolve } from 'node:path';
import type { NxJsonConfiguration, ProjectGraph, ProjectGraphProjectNode, Task, TaskGraph } from '@nx/devkit';
import { createTaskId, getExecutorNameForTask, getWorkspacePackagesFromGraph, parseExecutor, resolveNxTokensInOptions } from '@nx/devkit/internal';
import { inside } from '@rasm/nx/inference';
import { Array, Effect, Match, Option, Predicate, Record, Result, Schema, Struct } from 'effect';
import { getNamedInputs } from 'nx/src/hasher/task-hasher';
import { HashPlanInspector, HashPlanner } from 'nx/src/native';
import { transformProjectGraphForRust } from 'nx/src/native/transform-objects';
import { createProjectRootMappings, findProjectForPath } from 'nx/src/project-graph/utils/find-project-for-path';
import type { DependencyOverrides } from 'nx/src/tasks-runner/create-task-graph';
import { getGraphTimeDotEnvForTask } from 'nx/src/tasks-runner/task-env';
import { escapeGlob } from 'nx/src/utils/globs';
import { getNxWorkspaceFilesFromContext } from 'nx/src/utils/workspace-context';

// --- [CONSTANTS] -----------------------------------------------------------------------

const CONFIGURATION = /^(?<project>.+):ProjectConfiguration$/u;
const ENVIRONMENT = /^env:(?<variable>.+)$/u;
const RUNTIME = /^runtime:(?<command>.+)$/su;
const WORKSPACE_FILESETS = /^workspace:\[(?<patterns>.*)\]$/su;
const PARENT_SEGMENT = /(?:^|[/:,])\.\.(?:[/,\]]|$)/u;
const FILESET = /^\^?(?<pattern>!?\{(?:projectRoot|workspaceRoot)\}.*)$/su;
const FILESET_TOKEN = /\{projectRoot\}\/?|\{projectName\}/gu;

// --- [MODELS] --------------------------------------------------------------------------

const WorkingDirectory = Schema.Struct({ cwd: Schema.String });

// --- [ERRORS] --------------------------------------------------------------------------

class HashInspectionError extends Schema.TaggedError<HashInspectionError, { readonly brand: unique symbol }>()('HashInspectionError', { message: Schema.String, cause: Schema.optionalKey(Schema.Unknown) }) {}

// --- [OPERATIONS] ----------------------------------------------------------------------

const configurationStrings = (value: unknown, at: string): readonly (readonly [at: string, text: string])[] =>
    Match.value(value).pipe(
        Match.when(Predicate.isObjectOrArray, (held) => Object.entries(held).flatMap(([key, inner]) => configurationStrings(inner, `${at}.${key}`))),
        Match.when(Predicate.isString, (text) => [[at, text] as const]),
        Match.orElse(() => []),
    );

const declaredFilesets = (nxJson: NxJsonConfiguration, nodes: readonly ProjectGraphProjectNode[]) => {
    const inputs = nodes.flatMap((node) => [...Object.values(getNamedInputs(nxJson, node)).flat(), ...Object.values(node.data.targets ?? {}).flatMap(({ inputs: declared }) => declared ?? [])]);
    return new Set(
        Array.getSomes(
            inputs.map((input) =>
                Match.value(input).pipe(
                    Match.when(Match.string, (fileset) => fileset),
                    Match.when({ fileset: Match.string }, ({ fileset }) => fileset),
                    Match.option,
                    Option.flatMapNullishOr((fileset) => FILESET.exec(fileset)?.groups?.['pattern']),
                ),
            ),
        ),
    );
};

const unambiguousFilesets = (label: string, candidates: readonly string[]): ReadonlySet<string> => {
    const boundaries = [0, ...label.matchAll(/,/gu).map(({ index }) => index + 1)];
    const parses = new Map<number, ReadonlySet<string>>([[0, new Set()]]);
    boundaries.forEach((start) => {
        const parsed = parses.get(start);
        if (parsed !== undefined) {
            candidates.forEach((candidate) => {
                const end = start + candidate.length;
                if (label.startsWith(candidate, start) && (end === label.length || label[end] === ',')) {
                    const next = new Set([...parsed, candidate]);
                    parses.set(end + 1, next.intersection(parses.get(end + 1) ?? next));
                }
            });
        }
    });
    return parses.get(label.length + 1) ?? new Set();
};

const plannedFilesets = (instruction: string, nodes: readonly ProjectGraphProjectNode[], declarations: ReadonlySet<string>): readonly string[] => {
    const workspace = WORKSPACE_FILESETS.exec(instruction)?.groups?.['patterns'];
    const project = workspace === undefined ? nodes.find(({ name }) => instruction.startsWith(`${name}:`)) : undefined;
    if (workspace === undefined && project === undefined) {
        return [];
    }
    const label = workspace ?? instruction.slice((project?.name.length ?? 0) + 1);
    const scope = project === undefined ? nodes : [project];
    const candidates = new Set(
        scope.flatMap(({ name, data: { root } }) => {
            const escapedRoot = escapeGlob(root);
            const escapedName = escapeGlob(name);
            return declarations
                .values()
                .filter((pattern) => /^!?\{workspaceRoot\}/u.test(pattern) === (workspace !== undefined))
                .map((pattern) =>
                    pattern.replaceAll(FILESET_TOKEN, (token) => {
                        if (token === '{projectName}') {
                            return escapedName;
                        }
                        if (root === '.') {
                            return token === '{projectRoot}/' ? '' : token;
                        }
                        return token.replace('{projectRoot}', escapedRoot);
                    }),
                )
                .toArray();
        }),
    );
    return unambiguousFilesets(label, [...candidates])
        .values()
        .filter((pattern) => !pattern.startsWith('!'))
        .map((pattern) => pattern.replace(/^\{workspaceRoot\}\/?/u, ''))
        .toArray();
};

const machineVariables = (variables: readonly string[], configs: readonly (string | undefined)[], root: string, target: string, nonAtomized: string | undefined, nonPortable: (value: string) => boolean) =>
    Array.dedupeWith(
        configs.flatMap((named) => {
            const env = getGraphTimeDotEnvForTask(root, target, named, nonAtomized);
            return Array.filterMap(variables, (variable) => {
                const value = env[variable];
                return value !== undefined && nonPortable(value) ? Result.succeed({ named, variable }) : Result.failVoid;
            });
        }),
        (left, right) => left.variable === right.variable,
    );

const cacheInputs = Effect.fnUntraced(function* (root: string, projectGraph: ProjectGraph, nxJson: NxJsonConfiguration, graph: TaskGraph, cached: Task[], dependencyOverrides: DependencyOverrides) {
    const folders = Array.dedupe([root, homedir(), tmpdir()].flatMap((folder) => [folder, realpathSync(folder)]));
    const machine = new RegExp(`(?<![\\w.~{}$/-])(?:${folders.map(RegExp.escape).join('|')})(?![\\w.-])`, 'u');
    const outside = (path: string) => !inside(root)(resolve(root, path));
    const planner = new HashPlanner(nxJson, transformProjectGraphForRust(projectGraph));
    const plans = yield* Effect.try({
        try: () => planner.getPlans(cached.map(Struct.get('id')), graph),
        catch: (cause) => HashInspectionError.make({ message: Error.isError(cause) ? cause.message : 'Cannot plan task hashes', cause }),
    });
    const nodes = Object.values(projectGraph.nodes);
    const filesets = declaredFilesets(nxJson, nodes);
    const hashed = new Set(Array.getSomes(Object.values(plans).flatMap((instructions) => instructions.map((instruction) => Option.fromUndefinedOr(CONFIGURATION.exec(instruction)?.groups?.['project'])))));
    const packages = getWorkspacePackagesFromGraph(projectGraph);
    const inspect = Array.filterMap(cached, (task) => {
        const [provider] = parseExecutor(getExecutorNameForTask(task, projectGraph));
        const executor = packages.get(provider);
        return executor === undefined ? Result.failVoid : Result.succeed({ task, executor });
    });
    const missingExecutor = yield* Array.match(inspect, {
        onEmpty: () => Effect.succeed([]),
        onNonEmpty: Effect.fnUntraced(function* (candidates: Array.NonEmptyReadonlyArray<(typeof inspect)[number]>) {
            const roots = createProjectRootMappings(projectGraph.nodes);
            const { externalReferences } = yield* Effect.tryPromise({
                try: () => getNxWorkspaceFilesFromContext(root, Object.fromEntries(roots), false),
                catch: (cause) => HashInspectionError.make({ message: 'Cannot read workspace files for executor input inspection', cause }),
            });
            if (externalReferences === undefined) {
                return yield* HashInspectionError.make({ message: 'Nx returned no workspace file references for executor input inspection' });
            }
            const inspector = new HashPlanInspector(externalReferences.allWorkspaceFiles, externalReferences.projectFiles, root);
            const coverage = yield* Effect.try({
                try: () =>
                    inspector.inspectInputs(
                        planner.getPlansReference(
                            candidates.map(({ task }) => task.id),
                            graph,
                        ),
                    ),
                catch: (cause) => HashInspectionError.make({ message: Error.isError(cause) ? cause.message : 'Cannot resolve the file inputs of workspace executors', cause }),
            });
            const owner = (file: string) => findProjectForPath(file, roots);
            return candidates
                .filter(({ task, executor }) => coverage[task.id]?.files.map(owner).includes(executor.name) !== true)
                .map(
                    ({
                        task: {
                            id,
                            target: { project },
                        },
                        executor,
                    }) => ({ sourceProject: project, message: `${id} runs an executor of ${executor.name} and hashes no input of ${executor.name}, add a fileset covering its source` }),
                );
        }),
    });

    const texts = nodes
        .filter(({ name }) => hashed.has(name))
        .flatMap(({ name, data }) => {
            const targets = Record.collect(data.targets ?? {}, (target, configuration) => configurationStrings({ ...Struct.pick(configuration, ['executor', 'outputs', 'options', 'configurations']), ...(configuration.cache === true && Struct.pick(configuration, ['inputs'])) }, `${name}:${target}`));
            return [...configurationStrings(Struct.pick(data, ['tags', 'namedInputs']), name), ...targets.flat()]
                .filter(([, value]) => machine.test(value))
                .map(([at, value]) => ({ value, violation: { sourceProject: name, message: `${at} holds ${value}, which names a folder of this machine, state it relative to {workspaceRoot} or {projectRoot}` } }));
        });
    const diagnosed = new Set(texts.map(Struct.get('value')));
    const taskInputs = cached.flatMap((task) => {
        const {
            id,
            target: { project, target, configuration: selected },
        } = task;
        const node = projectGraph.nodes[project];
        const configuration = node?.data.targets?.[target];
        if (node === undefined || configuration === undefined) {
            return [];
        }
        const instructions = plans[id] ?? [];
        const externalFiles = Array.dedupe(instructions.filter((instruction) => PARENT_SEGMENT.test(instruction)).flatMap((instruction) => plannedFilesets(instruction, nodes, filesets)))
            .filter(outside)
            .map((fileset) => ({ sourceProject: project, message: `${id} hashes ${fileset} outside the workspace, move it inside` }));
        const declared = [undefined, ...Record.keys(configuration.configurations ?? {})].map((named) => ({ named, forwarded: {}, from: undefined }));
        const edged = (dependencyOverrides[id] ?? []).map(({ from, overrides: forwarded }) => ({ named: selected, forwarded, from }));
        const directories = Array.filterMap([...declared, ...edged], ({ named, forwarded, from }) => {
            const located = Schema.decodeUnknownOption(WorkingDirectory)({ ...configuration.options, ...(named === undefined ? {} : configuration.configurations?.[named]), ...forwarded });
            if (Option.isNone(located)) {
                return Result.failVoid;
            }
            const { cwd } = resolveNxTokensInOptions(located.value, node.data, `${id}.cwd`);
            return outside(cwd) ? Result.succeed({ named, from, cwd }) : Result.failVoid;
        });
        const externalDirectories = Array.dedupeWith(directories, (left, right) => left.named === right.named && left.cwd === right.cwd).map(({ named, from, cwd }) => {
            const label = [createTaskId(project, target, named), ...(from === undefined ? [] : [`(via ${from})`])].join(' ');
            return { sourceProject: project, message: `${label} runs in ${cwd} outside the workspace, run it inside` };
        });
        const runtime = Array.filterMap(instructions, (instruction) => {
            const command = RUNTIME.exec(instruction)?.groups?.['command'];
            return command !== undefined && !diagnosed.has(command) && machine.test(command) ? Result.succeed({ sourceProject: project, message: `${id} hashes a runtime command containing a machine-specific path, state it relative to the workspace` }) : Result.failVoid;
        });
        const variables = Array.filterMap(instructions, (instruction) => {
            const variable = ENVIRONMENT.exec(instruction)?.groups?.['variable'];
            return variable !== undefined && variable !== 'NX_CLOUD_ENCRYPTION_KEY' ? Result.succeed(variable) : Result.failVoid;
        });
        const configs = variables.length === 0 ? [] : Array.dedupe([selected, ...Record.keys(configuration.configurations ?? {})]);
        const found = machineVariables(variables, configs, node.data.root, target, configuration.metadata?.nonAtomizedTarget, (value) => machine.test(value) || outside(value));
        const environment = found.map(({ named, variable }) => ({ sourceProject: project, message: `${createTaskId(project, target, named)} hashes ${variable}, whose value names a path tied to this machine, drop it from the inputs` }));
        return [...externalFiles, ...externalDirectories, ...runtime, ...environment];
    });
    return [...missingExecutor, ...texts.map(Struct.get('violation')), ...taskInputs];
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { cacheInputs };
