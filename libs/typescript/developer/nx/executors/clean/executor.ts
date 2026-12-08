import { homedir } from 'node:os';
import { posix } from 'node:path';
import { escapeGlob } from '@nx/devkit';
import { run } from '@rasm/process/run';
import { Array, Config, Console, Effect, FileSystem, Glob, Option, Order, Path, PathFilter, Record, Schema, String } from 'effect';
import { expandOutputs } from 'nx/src/native';
import { getOutputs } from 'nx/src/tasks-runner/utils';
import { workspaceDataDirectoryForWorkspace } from 'nx/src/utils/cache-directory';
import { Command } from '#/command';
import { executor } from '#/executor';
import { paths } from '#/paths';

// --- [MODELS] --------------------------------------------------------------------------

const FolderEntry = Schema.Struct({
    variable: Schema.String,
    home: Schema.optionalKey(Schema.String),
});

// --- [OPERATIONS] ----------------------------------------------------------------------

const parentDirs = (at: string) => paths.ancestors(at).filter((dir) => dir !== '.');

// --- [COMPOSITION] ---------------------------------------------------------------------

const clean = executor(
    Schema.Struct({
        commands: Schema.Array(Command.Entry)
            .annotate({ description: 'Commands run in order up to the first failure before any removal, each accepting an argv list or an object with per-command cwd and env', default: [] })
            .pipe(Schema.withDecodingDefaultKey(Effect.succeed([]))),
        cwd: Schema.String.annotate({ description: 'Default folder commands run in, relative to the workspace root', default: '.' }).pipe(Schema.withDecodingDefaultKey(Effect.succeed('.'))),
        folders: Schema.Array(FolderEntry)
            .annotate({ description: 'Folders emptied except for the entry holding Nx workspace data, each named by an environment variable or by home under the user home directory while unset', default: [] })
            .pipe(Schema.withDecodingDefaultKey(Effect.succeed([]))),
        patterns: Schema.Array(Schema.String)
            .annotate({ description: 'Globs removed beside declared target outputs, relative to the workspace root', default: [] })
            .pipe(Schema.withDecodingDefaultKey(Effect.succeed([]))),
        cache: Schema.Boolean.annotate({ description: 'Includes cacheCommands, cacheFolders, and cachePatterns when true', default: false }).pipe(Schema.withDecodingDefaultKey(Effect.succeed(false))),
        cacheCommands: Schema.Array(Command.Entry)
            .annotate({ description: 'Additional commands run when cache is true', default: [] })
            .pipe(Schema.withDecodingDefaultKey(Effect.succeed([]))),
        cacheFolders: Schema.Array(FolderEntry)
            .annotate({ description: 'Additional folders emptied when cache is true', default: [] })
            .pipe(Schema.withDecodingDefaultKey(Effect.succeed([]))),
        cachePatterns: Schema.Array(Schema.String)
            .annotate({ description: 'Additional globs removed when cache is true', default: [] })
            .pipe(Schema.withDecodingDefaultKey(Effect.succeed([]))),
        dryRun: Schema.Boolean.annotate({ description: 'Prints planned commands and removals without modifying files, default from NX_DRY_RUN' }).pipe(Schema.optionalKey),
    }).annotate({
        description: 'Runs clean commands up to the first failure, then removes declared outputs of every target of the project and glob matches except tracked files, and empties configured folders',
    }),
    function* ({ commands, cwd, folders, patterns, cache, cacheCommands, cacheFolders, cachePatterns, dryRun, __unparsed__ }, { project, projectGraph, root }) {
        const [fs, path] = yield* Effect.all([FileSystem.FileSystem, Path.Path]);
        const activePatterns = cache ? [...patterns, ...cachePatterns] : patterns;
        yield* Effect.forEach(cache ? [...commands, ...cacheCommands] : commands, (entry) => Command.run(entry, { root, cwd, dryRun, __unparsed__ }), { discard: true });
        const targetOutputs = Record.toEntries(project.data.targets ?? {})
            .filter(([, { outputs }]) => outputs !== undefined && outputs.length > 0)
            .map(([target, config]) => {
                const declared = Array.dedupe([undefined, ...Record.keys(config.configurations ?? {})].flatMap((configuration) => getOutputs(projectGraph.nodes, { project: project.name, target, ...(configuration !== undefined && { configuration }) }, {})));
                return { positive: declared.filter((output) => !output.startsWith('!')), negated: declared.filter((output) => output.startsWith('!')) };
            });
        const covering = [...Array.dedupe(targetOutputs.flatMap(({ positive }) => positive)), ...activePatterns].map((glob) => Glob.make(`${glob}{,/**}`, { dot: true }));
        const indexed = yield* Effect.when(
            run(['git', 'rev-parse', '--is-inside-work-tree'], { cwd: root }).pipe(
                Effect.as(true),
                Effect.catchTag('ExitError', () => Effect.succeed(false)),
                Effect.flatMap((inside) => (inside ? run(['git', 'ls-files', '-z'], { cwd: root }).pipe(Effect.map(({ stdout }) => stdout.split('\0'))) : Effect.succeed(Array.empty<string>()))),
            ),
            Effect.succeed(Array.isReadonlyArrayNonEmpty(covering)),
        );
        const tracked = Option.getOrElse(indexed, Array.empty).filter((at) => String.isNonEmpty(at) && covering.some((glob) => Glob.match(glob, at)));
        yield* Effect.forEach(tracked, (at) => Console.log(`kept: ${at}, tracked`), { discard: true });
        const held = new Set(tracked.flatMap((at) => [at, ...parentDirs(at)]));
        const matched = Array.dedupe([...targetOutputs.flatMap(({ positive, negated }) => positive.flatMap((output) => expandOutputs(root, [output, ...negated]))), ...activePatterns.flatMap((pattern) => expandOutputs(root, [pattern]))]);
        const removed = Array.dedupe(matched.flatMap((at) => (held.has(at) ? expandOutputs(root, [posix.join(escapeGlob(at), '**')]) : [at])).filter((at) => !held.has(at)));
        const named = yield* Effect.forEach(cache ? [...folders, ...cacheFolders] : folders, ({ variable, home }) => Config.option(home === undefined ? Config.NonEmptyString(variable) : Config.withDefault(Config.NonEmptyString(variable), path.join(homedir(), home))));
        const workspaceData = workspaceDataDirectoryForWorkspace(root);
        const [emptied, unread] = yield* Effect.partition(Array.dedupe(Array.getSomes(named)), (folder) => fs.glob(PathFilter.select('*', { dot: true }), { root: folder }).pipe(Effect.map(Array.map((entry) => path.join(folder, entry)))), { concurrency: 'unbounded' });
        const cached = emptied.flat().filter((entry) => Option.isNone(path.resolveWithin(entry, path.relative(entry, workspaceData))));
        const [, unremoved] = yield* Effect.partition([...removed, ...cached], (at) => (dryRun ? Console.log(`would remove: ${at}`) : Effect.andThen(fs.remove(path.resolve(root, at), { recursive: true, force: true }), Console.log(`removed: ${at}`))), { concurrency: 'unbounded' });
        const projectDir = path.resolve(root, project.data.root);
        const parents = dryRun
            ? []
            : Array.dedupe(removed.flatMap(parentDirs)).filter((at) => {
                  const resolved = path.resolve(root, at);
                  return resolved !== projectDir && Option.isSome(path.resolveWithin(projectDir, path.relative(projectDir, resolved)));
              });
        const [, unpruned] = yield* Effect.partition(Array.sort(parents, Order.flip(Order.String)), (parent) =>
            Effect.when(fs.remove(path.join(root, parent), { recursive: true }).pipe(Effect.andThen(Console.log(`removed: ${parent}, empty`))), Effect.map(fs.readDirectory(path.join(root, parent)), Array.isReadonlyArrayEmpty)).pipe(Effect.catchReason('PlatformError', 'NotFound', () => Effect.void)),
        );
        const failed = [...unread, ...unremoved, ...unpruned];
        yield* Effect.when(Effect.fail(failed), Effect.succeed(Array.isReadonlyArrayNonEmpty(failed)));
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { clean };
