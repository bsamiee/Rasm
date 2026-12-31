import { rmdir } from 'node:fs/promises';
import { posix } from 'node:path';
import { escapeGlob } from '@nx/devkit';
import { getOutputs } from '@nx/devkit/internal';
import { systemError } from '@rasm/errors/system-error';
import { runProcess } from '@rasm/process/run';
import { Array, Console, Effect, FileSystem, Function, Glob, Option, Order, Path, Result, Schema, String } from 'effect';
import { expandOutputs } from 'nx/src/native';
import { executor } from '#/executor';
import { ExecutorCommand } from '#/executor-command';
import { NxWorkspace } from '#/workspace';

// --- [OPERATIONS] ----------------------------------------------------------------------

const parentDirs = (path: string) => NxWorkspace.ancestors(path).filter((dir) => dir !== '.');

// --- [COMPOSITION] ---------------------------------------------------------------------

const cleanExecutor = executor(
    Schema.Struct({
        commands: executor.withDefault(Schema.Array(ExecutorCommand.Entry), [], 'Commands run in order up to the first failure before any removal, each accepting an argv list or an object with per-command cwd and env'),
        patterns: executor.withDefault(Schema.Array(Schema.String), [], 'Globs removed beside declared target outputs, relative to the workspace root, each led by ! keeping its matches from every other glob'),
        cache: executor.withDefault(Schema.Boolean, false, 'Includes cacheCommands and cachePatterns when true'),
        cacheCommands: executor.withDefault(Schema.Array(ExecutorCommand.Entry), [], 'Additional commands run when cache is true'),
        cachePatterns: executor.withDefault(Schema.Array(Schema.String), [], 'Additional globs removed when cache is true, joining patterns and its ! exclusions'),
        dryRun: executor.dryRun.pipe(Schema.annotateEncoded({ description: 'Prints planned commands and removals without modifying files, default from NX_DRY_RUN' })),
    }).annotate({ description: 'Runs clean commands up to the first failure, then removes declared outputs of every target of the project and glob matches except tracked files' }),
    function* ({ commands, patterns, cache, cacheCommands, cachePatterns, dryRun, __unparsed__ }, { project, projectGraph, root }) {
        const [fs, path] = yield* Effect.all([FileSystem.FileSystem, Path.Path]);
        const activePatterns = cache ? [...patterns, ...cachePatterns] : patterns;
        yield* Effect.forEach(cache ? [...commands, ...cacheCommands] : commands, (entry) => ExecutorCommand.run(entry, { root, dryRun, __unparsed__ }), { discard: true });
        const targetOutputs = NxWorkspace.targets(project)
            .filter(({ configuration: { outputs } }) => outputs !== undefined && outputs.length > 0)
            .map(({ variants }) => {
                const declared = Array.dedupe(variants.flatMap((variant) => getOutputs(projectGraph.nodes, variant, {})));
                const [positive, negated] = Array.partition(declared, (glob) => (glob.startsWith('!') ? Result.fail(glob) : Result.succeed(glob)));
                return { positive, negated };
            });
        const covering = [...Array.dedupe(targetOutputs.flatMap(({ positive }) => positive)), ...activePatterns.filter((glob) => !glob.startsWith('!'))].map((glob) => Glob.make(`${glob}{,/**}`, { dot: true }));
        const gitFiles = Effect.map(runProcess(['git', 'ls-files', '-z'], { cwd: root }), ({ stdout }) => stdout.split('\0'));
        const tracked = (yield* Array.isReadonlyArrayNonEmpty(covering) ? gitFiles : Effect.succeed(Array.empty<string>())).filter((file) => String.isNonEmpty(file) && covering.some((glob) => Glob.match(glob, file)));
        yield* Effect.forEach(tracked, (file) => Console.log(`kept: ${file}, tracked`), { discard: true });
        const trackedPaths = new Set(tracked.flatMap((file) => [file, ...parentDirs(file)]));
        const matched = Array.dedupe([...targetOutputs.flatMap(({ positive, negated }) => positive.flatMap((o) => expandOutputs(root, [o, ...negated]))), ...expandOutputs(root, [...activePatterns])]);
        const removed = Array.dedupe(matched.flatMap((file) => (trackedPaths.has(file) ? expandOutputs(root, [posix.join(escapeGlob(file), '**')]) : [file])).filter((file) => !trackedPaths.has(file)));
        const [, unremoved] = yield* Effect.partition(removed, (file) => (dryRun ? Console.log(`would remove: ${file}`) : Effect.andThen(fs.remove(path.resolve(root, file), { recursive: true, force: true }), Console.log(`removed: ${file}`))), { concurrency: 'unbounded' });
        const projectDir = path.resolve(root, project.data.root);
        const parents = dryRun ? [] : Array.dedupe(removed.flatMap(parentDirs)).filter((file) => path.resolve(root, file) !== projectDir && Option.isSome(path.resolveWithin(projectDir, path.relative(projectDir, path.resolve(root, file)))));
        const [, unpruned] = yield* Effect.partition(Array.sort(parents, Order.flip(Order.String)), (parent) => {
            const folder = path.join(root, parent);
            return Effect.tryPromise({ try: () => rmdir(folder), catch: systemError({ module: 'FileSystem', method: 'rmdir', pathOrDescriptor: folder }) }).pipe(
                Effect.andThen(Console.log(`removed: ${parent}, empty`)),
                Effect.catchReasons('PlatformError', { NotFound: () => Effect.void, DirectoryNotEmpty: () => Effect.void }),
            );
        });
        yield* Effect.fromResult(Result.liftPredicate([...unremoved, ...unpruned], Array.isReadonlyArrayEmpty, Function.identity));
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { cleanExecutor };
