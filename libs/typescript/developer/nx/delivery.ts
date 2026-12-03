import { createProjectFileMapUsingProjectGraph, type ExecutorContext } from '@nx/devkit';
import { createTaskId, matchGlobPaths } from '@nx/devkit/internal';
import { Array, Cause, Config, Effect, Function, Graph, Option, Record, Schema, String, Struct } from 'effect';
import { createNxReleaseConfig } from 'nx/src/command-line/release/config/config';
import { getLatestGitTagForPattern, sanitizeProjectNameForGitTag } from 'nx/src/command-line/release/utils/git';
import { RepoGitTags } from 'nx/src/command-line/release/utils/repository-git-tags';
import { getFilesForOutputsBatch } from 'nx/src/native';
import { createTaskGraph } from 'nx/src/tasks-runner/create-task-graph';
import { Dry, NxError, spawned } from '#/runtime';

// --- [MODELS] --------------------------------------------------------------------------

const Upstream = Schema.Struct({ dependentTasksOutputFiles: Schema.String, transitive: Schema.optionalKey(Schema.Boolean) }).annotate({ description: 'A dependentTasksOutputFiles input of a target, matching the output files of its dependency tasks, transitive ones included where transitive is true' });

// --- [OPERATIONS] ----------------------------------------------------------------------

const forwarded = (words: readonly string[]) => {
    const owned = new RegExp(`^--(?:no-)?(?:${Array.flatMap(Struct.keys(Dry.fields), (key) => [key, String.kebabCase(key)].map(RegExp.escape)).join('|')})(?:=.*)?$`, 'u');
    return words.filter((word) => !owned.test(word));
};

const credentialed = (variable: string) => Effect.map(Config.option(Config.String(variable)), Option.filter(String.isNonEmpty));

const packaged = Effect.fnUntraced(function* ({ root, projectName, targetName, configurationName, projectGraph }: ExecutorContext) {
    const [project, target] = yield* Effect.all([Effect.fromNullishOr(projectName), Effect.fromNullishOr(targetName)]);
    const own = createTaskId(project, target, configurationName);
    const { tasks, dependencies } = yield* Effect.try({ try: () => createTaskGraph(projectGraph, {}, [project], [target], configurationName, {}), catch: NxError.of({ _tag: 'Failed', step: 'task graph' }, own) });
    const declared = Array.filterMap(projectGraph.nodes[project]?.data.targets?.[target]?.inputs ?? [], (input) => Schema.decodeUnknownResult(Upstream)(input));
    const listed = Record.keys(tasks);
    const positions = new Map(listed.map((id, index) => [id, index] as const));
    const edges = listed.flatMap((id, source) => (dependencies[id] ?? []).map((edge) => ({ source, id: edge.id }))).flatMap(({ source, id }) => Array.fromNullishOr(positions.get(id)).map((to) => ({ source, target: to, data: undefined })));
    const graph = Graph.fromSnapshot({ type: 'directed', nodes: listed.map((data, index) => ({ index, data })), edges: edges.map((edge, index) => ({ ...edge, index })) });
    const matched = declared.map(({ dependentTasksOutputFiles, transitive = false }) => {
        const ids = graph.pipe(Graph.dfs({ start: Array.fromNullishOr(positions.get(own)), radius: transitive ? Infinity : 1 }), Graph.values, Array.fromIterable).filter((id) => id !== own);
        const outputs = ids.map((id) => tasks[id]?.outputs ?? []);
        const found = getFilesForOutputsBatch(root, outputs).flat();
        const selected = matchGlobPaths([dependentTasksOutputFiles], found);
        return { input: dependentTasksOutputFiles, tasks: ids, outputs: outputs.flat(), files: found.filter((_, index) => selected[index]) };
    });
    const [outputs, files] = [Array.dedupe(matched.flatMap(Struct.get('outputs'))), Array.dedupe(matched.flatMap(Struct.get('files'))).toSorted()];
    return outputs.length > 0 && files.length === 0 ? yield* new Cause.NoSuchElementError(`${own} unmatched input: ${matched.map(Struct.get('input')).join(' ')}, outputs: ${outputs.join(' ')}, tasks: ${Array.dedupe(matched.flatMap(Struct.get('tasks'))).join(' ')}`) : { project, target, outputs, files };
});

const released = Effect.fnUntraced(function* ({ root, projectName, projectGraph, nxJsonConfiguration }: ExecutorContext) {
    const project = yield* Effect.fromNullishOr(projectName);
    const files = yield* Effect.promise(() => createProjectFileMapUsingProjectGraph(projectGraph));
    const { error, nxReleaseConfig } = yield* Effect.promise(() => createNxReleaseConfig(projectGraph, files, nxJsonConfiguration.release));
    const group = error === null ? Array.findFirst(Record.toEntries(nxReleaseConfig?.groups ?? {}), ([, { projects }]) => projects.includes(project)) : yield* new Cause.UnknownError(error, `nx.json release invalid code: ${error.code}`);
    const [head, ordered] = yield* Effect.all([spawned(['git', 'tag', '--points-at', 'HEAD'], { cwd: root }), Effect.promise(() => RepoGitTags.create().resolveTags())]);
    const tags = Array.intersection(ordered, head.split('\n'));
    const held = yield* Effect.transposeOption(Option.map(group, ([name, { releaseTag }]) => Effect.promise(() => getLatestGitTagForPattern(releaseTag.pattern, { projectName: sanitizeProjectNameForGitTag(project), releaseGroupName: name }, Function.constant(Promise.resolve(tags)), releaseTag))));
    const tag = Option.flatMap(held, Option.fromNullishOr);
    yield* Option.isNone(tag) ? Effect.annotateLogs(Effect.logInfo('untagged'), { project }) : Effect.void;
    return tag;
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { credentialed, forwarded, packaged, released };
