import { posix } from 'node:path';
import { getOutputsForTargetAndConfiguration } from '@nx/devkit';
import { createTaskId } from '@nx/devkit/internal';
import { Array, Cause, Effect, FileSystem, Filter, Order, Path, Record, Schema, Struct } from 'effect';
import { expandOutputs, getFilesForOutputsBatch } from 'nx/src/native';
import { workspaceDataDirectoryForWorkspace } from 'nx/src/utils/cache-directory';
import { ancestorDirectories } from 'nx/src/utils/registry-config/utils';
import { based, globbed, inside } from '#/files';
import { executor, Folder, spawned, Words } from '#/runtime';

// --- [MODELS] --------------------------------------------------------------------------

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

// --- [COMPOSITION] ---------------------------------------------------------------------

const execute = executor(Clean, function* ({ targets, commands, cwd, folders, patterns = [], __unparsed__: words }, { project, ...context }) {
    const [fs, path, targetName] = yield* Effect.all([FileSystem.FileSystem, Path.Path, Effect.fromNullishOr(context.targetName)]);
    const selections = targets.flatMap((target) => [{ target }, ...Record.keys(project.data.targets?.[target]?.configurations ?? {}).map((configuration) => ({ target, configuration }))]);
    const [negated, outputs] = Array.partition(
        Array.dedupe(selections.flatMap((selected) => getOutputsForTargetAndConfiguration({ project: project.name, ...selected }, {}, project))),
        Filter.fromPredicate((output: string) => output.startsWith('!')),
    );
    yield* Effect.forEach(commands, (command) => spawned(Array.appendAll(command, words), { cwd: path.join(context.root, cwd) }), { discard: true });
    const globs = [...outputs, ...patterns].flatMap((glob) => [glob, posix.join(glob, '**')]);
    const tracked = yield* globbed(context.root, globs);
    yield* Effect.forEach(tracked, (at) => Effect.annotateLogs(Effect.logInfo('kept'), { path: at, tracked: true }), { discard: true });
    const [written = [], permitted = []] = getFilesForOutputsBatch(context.root, [outputs, [...outputs, ...negated]]);
    const held = new Set([...tracked, ...new Set(written).difference(new Set(permitted))].flatMap((at) => [at, ...ancestorDirectories(at)]));
    const entries = expandOutputs(context.root, outputs);
    const mixed = entries.filter((at) => held.has(at));
    const declared = [...entries, ...written.filter((at) => mixed.some((entry) => inside(entry)(at)))].filter((at) => !held.has(at));
    const workspaceData = workspaceDataDirectoryForWorkspace(context.root);
    const [emptied, unemptied] = yield* Effect.partition(Array.getSomes(folders), (folder) => fs.glob('*', { root: folder, dot: true }).pipe(Effect.map(Array.map((entry) => path.join(folder, entry))), Effect.map(Array.filter((entry) => !inside(entry)(workspaceData)))));
    const [matched, unmatched] = yield* Effect.partition(patterns, (pattern) => fs.glob(pattern, { root: context.root }));
    const [, unremoved] = yield* Effect.partition([...declared, ...emptied.flat(), ...matched.flat().filter((at) => !held.has(at))], (at) => Effect.andThen(fs.remove(path.resolve(context.root, at), { recursive: true, force: true }), Effect.annotateLogs(Effect.logInfo('removed'), { path: at })));
    const bases = outputs.map(based);
    const parents = Array.difference([...new Set([...bases, ...declared.flatMap((at) => ancestorDirectories(at))])], [project.data.root, ...declared]).filter((at) => [project.data.root, ...bases].some((folder) => inside(folder)(at)));
    const [, unpruned] = yield* Effect.partition(
        Array.sort(parents, Order.flip(Order.String)),
        Effect.fnUntraced(function* (parent: string) {
            const empty = fs.readDirectory(path.join(context.root, parent)).pipe(
                Effect.map(Array.isReadonlyArrayEmpty),
                Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeed(false)),
            );
            yield* Effect.when(Effect.andThen(fs.remove(path.join(context.root, parent), { recursive: true }), Effect.annotateLogs(Effect.logInfo('removed'), { path: parent, empty: true })), empty);
        }),
    );
    const failed = [...unemptied, ...unmatched, ...unremoved, ...unpruned];
    yield* Effect.when(new Cause.UnknownError(failed, `${createTaskId(project.name, targetName, context.configurationName)} leaves unremoved ${failed.map(Struct.get('message')).join(', ')}`), Effect.succeed(Array.isReadonlyArrayNonEmpty(failed)));
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { Clean, execute };
