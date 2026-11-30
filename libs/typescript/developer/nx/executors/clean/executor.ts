import { homedir } from 'node:os';
import { join, posix } from 'node:path';
import { type ExecutorContext, getOutputsForTargetAndConfiguration, type PostTasksExecutionContext, readProjectsConfigurationFromProjectGraph, readTargetOptions } from '@nx/devkit';
import { createTaskId, globWithWorkspaceContext, workspaceDataDirectory } from '@nx/devkit/internal';
import { Array, Config, Effect, FileSystem, Filter, Glob, Option, Order, Path, Record, Schema } from 'effect';
import { resetHandler } from 'nx/src/command-line/reset/reset';
import { getFilesForOutputsBatch } from 'nx/src/native';
import { readProjectGraphCache } from 'nx/src/project-graph/nx-deps-cache';
import { above, below, EXECUTORS, inside } from '#/inference';
import { executor, NxError, spawned, Words } from '#/runtime';

// --- [MODELS] --------------------------------------------------------------------------

const Folder = Schema.Struct({
    variable: Schema.String.annotate({ description: 'Environment variable naming the folder' }),
    home: Schema.String.pipe(Schema.Array, Schema.optionalKey).annotate({ description: "Path segments under the user's home folder the tool reads where the variable is unset, an unset variable without them naming no folder" }),
    segments: Schema.String.pipe(Schema.Array, Schema.optionalKey).annotate({ description: 'Path segments under the folder' }),
});
const Clean = Schema.Struct({
    targets: Schema.Array(Schema.String).annotate({ description: 'Targets of the project, each declared output of every configuration is removed', default: [] }),
    commands: Schema.String.pipe(Schema.NonEmptyArray, Schema.Array).annotate({ description: "The tool's own clean commands, each an argument list", default: [] }),
    cwd: Schema.String.annotate({ description: 'Folder the commands run in, relative to the workspace root', default: '.' }),
    folders: Schema.Array(Folder).annotate({ description: "Folders whose entries are removed, the entry holding Nx's workspace data emptied by nx reset once the run's tasks end", default: [] }),
    patterns: Schema.String.pipe(Schema.Array, Schema.optionalKey).annotate({ description: 'Glob patterns relative to the workspace root, each match is removed whole unless the workspace tracks it or a file under it', default: [] }),
    __unparsed__: Words,
}).annotate({
    title: 'Clean',
    description:
        "Runs the tool's own clean commands when given, stopping at the first that fails, then removes the outputs the named targets of the project declare and the matches of the named patterns, keeping any the workspace tracks as source, and empties the named folders, attempting every removal and failing with each one that failed",
});

// --- [OPERATIONS] ----------------------------------------------------------------------

const located = ({ variable, home, segments = [] }: typeof Folder.Type) =>
    Config.map(Config.option(Config.String(variable)), (held) =>
        held.pipe(
            Option.orElse(() => Option.map(Option.fromUndefinedOr(home), (under) => join(homedir(), ...under))),
            Option.map((folder) => join(folder, ...segments)),
        ),
    );

const reset = Effect.fnUntraced(function* ({ workspaceRoot, nxJsonConfiguration, taskResults }: PostTasksExecutionContext) {
    const succeeded = Object.values(taskResults)
        .filter(({ status }) => status === 'success')
        .map(({ task }) => task.target);
    const graph = Option.flatMap(Option.liftPredicate(succeeded, Array.isReadonlyArrayNonEmpty), () => Option.fromNullishOr(readProjectGraphCache()?.projectGraph));
    const cleaned = Option.match(graph, {
        onNone: Array.empty<unknown>,
        onSome: (projectGraph) => {
            const context: ExecutorContext = { root: workspaceRoot, cwd: workspaceRoot, isVerbose: false, projectGraph, projectsConfigurations: readProjectsConfigurationFromProjectGraph(projectGraph), nxJsonConfiguration };
            return succeeded.filter(({ project, target }) => projectGraph.nodes[project]?.data.targets?.[target]?.executor === EXECUTORS.clean).map((target): unknown => readTargetOptions(target, context));
        },
    });
    const named = yield* Effect.forEach(cleaned, (options) => Effect.flatMap(Schema.decodeUnknownEffect(Clean)(options), ({ folders }) => Effect.forEach(folders, located)));
    yield* Effect.when(
        Effect.promise(() => resetHandler({})),
        Effect.succeed(Array.getSomes(named.flat()).some((folder) => inside(folder)(workspaceDataDirectory))),
    );
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const execute = executor(Clean, function* ({ targets, commands, cwd, folders, patterns = [], __unparsed__: words = [] }, context) {
    const [fs, path, project, targetName] = yield* Effect.all([FileSystem.FileSystem, Path.Path, Effect.fromNullishOr(context.projectName), Effect.fromNullishOr(context.targetName)]);
    const node = yield* Effect.fromNullishOr(context.projectGraph.nodes[project]);
    const selections = targets.flatMap((target) => [{ target }, ...Record.keys(node.data.targets?.[target]?.configurations ?? {}).map((configuration) => ({ target, configuration }))]);
    const [negated, outputs] = Array.partition(
        Array.dedupe(selections.flatMap((selected) => getOutputsForTargetAndConfiguration({ project, ...selected }, {}, node))),
        Filter.fromPredicate((output: string) => output.startsWith('!')),
    );
    yield* Effect.forEach(commands, (command) => spawned(Array.appendAll(command, words), { cwd: path.join(context.root, cwd) }), { discard: true });
    const globs = [...outputs, ...patterns].flatMap((glob) => [glob, posix.join(glob, '**')]);
    const tracked = new Set(Array.isReadonlyArrayNonEmpty(globs) ? (yield* Effect.promise(() => globWithWorkspaceContext(context.root, globs))).flatMap(above) : []);
    const [declared, undeclared] = yield* Effect.partition(
        outputs,
        Effect.fnUntraced(function* (output) {
            const base = Array.takeWhile(output.split('/'), (segment) => Glob.escape(segment) === segment).join('/') || '.';
            const [matched = [], held = []] = getFilesForOutputsBatch(context.root, [[output, ...negated], [base]]);
            const [kept, removable] = Array.partition(
                matched,
                Filter.fromPredicate((at: string) => tracked.has(at)),
            );
            yield* Effect.forEach(kept, (at) => Effect.annotateLogs(Effect.logInfo('kept'), { path: at, tracked: true }), { discard: true });
            return { base, swept: removable.length === held.length && (Array.isReadonlyArrayNonEmpty(held) || (base === output && (yield* fs.exists(path.join(context.root, base))))) ? [base] : removable };
        }),
    );
    const named = Array.getSomes(yield* Effect.forEach(folders, located));
    const [emptied, unemptied] = yield* Effect.partition(named, (folder) => fs.glob('*', { root: folder, dot: true }).pipe(Effect.map(Array.map((entry) => path.join(folder, entry))), Effect.map(Array.filter((entry) => !inside(entry)(workspaceDataDirectory)))));
    const [matched, unmatched] = yield* Effect.partition(patterns, (pattern) => fs.glob(pattern, { root: context.root }));
    const [, unremoved] = yield* Effect.partition([...declared.flatMap(({ swept }) => swept), ...emptied.flat(), ...matched.flat().filter((at) => !tracked.has(at))], (at) =>
        Effect.andThen(fs.remove(path.resolve(context.root, at), { recursive: true, force: true }), Effect.annotateLogs(Effect.logInfo('removed'), { path: at })),
    );
    const parents = Array.dedupe(declared.flatMap(({ base, swept }) => [base, ...swept]).flatMap((at) => above(posix.dirname(at)))).filter(below(node.data.root));
    const [, unpruned] = yield* Effect.partition(
        Array.sort(parents, Order.flip(Order.String)),
        Effect.fnUntraced(function* (parent: string) {
            const empty = (yield* fs.exists(path.join(context.root, parent))) && (yield* fs.readDirectory(path.join(context.root, parent))).length === 0;
            yield* empty ? Effect.andThen(fs.remove(path.join(context.root, parent), { recursive: true }), Effect.annotateLogs(Effect.logInfo('removed'), { path: parent, empty: true })) : Effect.void;
        }),
    );
    const failed = [...undeclared, ...unemptied, ...unmatched, ...unremoved, ...unpruned];
    return Array.isReadonlyArrayNonEmpty(failed) ? yield* NxError.of({ _tag: 'Failed', step: 'remove' }, createTaskId(project, targetName, context.configurationName))(failed) : { success: true };
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { Clean, execute, reset };
