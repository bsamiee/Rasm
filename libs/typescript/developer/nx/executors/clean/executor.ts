import { homedir } from 'node:os';
import { posix } from 'node:path';
import { escapeGlob, getOutputsForTargetAndConfiguration } from '@nx/devkit';
import { globWithWorkspaceContext } from '@nx/devkit/internal';
import { Array, Config, Console, Effect, FileSystem, Order, Path, PathFilter, Schema } from 'effect';
import { CommandLine } from 'effect/process';
import { expandOutputs } from 'nx/src/native';
import { workspaceDataDirectoryForWorkspace } from 'nx/src/utils/cache-directory';
import { isContainedRelativePath } from 'nx/src/utils/path';
import { ancestorDirectories } from 'nx/src/utils/registry-config/utils';
import { executor, spawn } from '#/runtime';

// --- [COMPOSITION] ---------------------------------------------------------------------

const execute = executor(
    Schema.Struct({
        targets: Schema.Array(Schema.String).annotate({ description: 'Targets of the project with outputs to remove, those of every configuration included', default: [] }),
        commands: Schema.String.pipe(Schema.NonEmptyArray, Schema.Array).annotate({ description: 'Argument lists run before any removal', default: [] }),
        cwd: Schema.String.annotate({ description: 'Folder the commands run in, relative to the workspace root', default: '.' }),
        folders: Schema.Struct({
            variable: Schema.String,
            home: Schema.optionalKey(Schema.String),
        })
            .pipe(Schema.Array)
            .annotate({ description: 'Folders emptied but for the entry holding Nx workspace data, each named by a variable, or by home under the home folder while the variable is unset', default: [] }),
        patterns: Schema.String.pipe(Schema.Array, Schema.optionalKey).annotate({ description: 'Globs removed beside the outputs, relative to the workspace root', default: [] }),
    }).annotate({
        description: 'Runs clean commands up to the first failure, then removes outputs and glob matches but for tracked files, and empties folders, attempting every removal, or prints each step under dry run',
    }),
    function* ({ targets, commands, cwd, folders, patterns = [], dryRun, __unparsed__: words }, { project, root }) {
        const [fs, path] = yield* Effect.all([FileSystem.FileSystem, Path.Path]);
        yield* Effect.forEach(commands, (command) => (dryRun ? Console.log(`would run: ${CommandLine.display(Array.appendAll(command, words))}`) : spawn(Array.appendAll(command, words), { cwd: path.join(root, cwd) })), { discard: true });
        const declared = Array.dedupe(targets.flatMap((target) => [{}, ...Object.values<Record<string, unknown>>(project.data.targets?.[target]?.configurations ?? {})].flatMap((options) => getOutputsForTargetAndConfiguration({ project: project.name, target }, options, project))));
        const outputs = declared.filter((output) => !output.startsWith('!'));
        const globs = [...outputs, ...patterns].flatMap((glob) => [glob, posix.join(glob, '**')]);
        const tracked = globs.length === 0 ? [] : yield* Effect.promise(() => globWithWorkspaceContext(root, globs));
        yield* Effect.forEach(tracked, (at) => Console.log(`kept: ${at}, tracked`), { discard: true });
        const held = new Set(tracked.flatMap((at) => [at, ...ancestorDirectories(at)]));
        const matched = [...outputs.flatMap((output) => expandOutputs(root, [output, ...Array.difference(declared, outputs)])), ...patterns.flatMap((pattern) => expandOutputs(root, [pattern]))];
        const removed = matched.flatMap((at) => (held.has(at) ? expandOutputs(root, [posix.join(escapeGlob(at), '**')]) : [at])).filter((at) => !held.has(at));
        const named = yield* Effect.forEach(folders, ({ variable, home }) => {
            const stated = Config.String(variable);
            return Config.option(home === undefined ? stated : Config.withDefault(stated, path.join(homedir(), home)));
        });
        const [emptied, unread] = yield* Effect.partition(Array.getSomes(named), (folder) => fs.glob(PathFilter.select('*', { dot: true }), { root: folder }).pipe(Effect.map(Array.map((entry) => path.join(folder, entry)))));
        const cached = emptied.flat().filter((entry) => !isContainedRelativePath(path.relative(entry, workspaceDataDirectoryForWorkspace(root))));
        const [, unremoved] = yield* Effect.partition([...removed, ...cached], (at) => (dryRun ? Console.log(`would remove: ${at}`) : Effect.andThen(fs.remove(path.resolve(root, at), { recursive: true, force: true }), Console.log(`removed: ${at}`))));
        const parents = dryRun ? [] : Array.dedupe(removed.flatMap(ancestorDirectories)).filter((at) => ancestorDirectories(at).includes(project.data.root));
        const [, unpruned] = yield* Effect.partition(Array.sort(parents, Order.flip(Order.String)), (parent) =>
            fs.readDirectory(path.join(root, parent)).pipe(
                Effect.flatMap((entries) => (entries.length > 0 ? Effect.void : Effect.andThen(fs.remove(path.join(root, parent), { recursive: true }), Console.log(`removed: ${parent}, empty`)))),
                Effect.catchReason('PlatformError', 'NotFound', () => Effect.void),
            ),
        );
        const failed = [...unread, ...unremoved, ...unpruned];
        yield* failed.length === 0 ? Effect.void : Effect.fail(failed);
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { execute };
