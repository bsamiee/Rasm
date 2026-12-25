import { constants, type Dirent } from 'node:fs';
import { chmod, cp, lstat, readdir } from 'node:fs/promises';
import { type } from 'node:os';
import process, { pid } from 'node:process';
import { runProcess } from '@rasm/process/run';
import { systemError } from '@rasm/process/system-error';
import { Array, Effect, Exit, FileSystem, Option, Path, PathFilter, PlatformError, Predicate, Result, Struct } from 'effect';
import { NxRuntime } from '#/runtime';
import { NxWorkspace } from '#/workspace';

// --- [VALUES] --------------------------------------------------------------------------

const FILES = PathFilter.select(['**', PathFilter.exclude('**', { directoryOnly: true, subtree: 'self' })], { dot: true });
const MARK = '.gitignore';
const STAGING = /^\.nx-install-(?<owner>\d+)-/v;

// --- [OPERATIONS] ----------------------------------------------------------------------

const tryFile = <A>(method: string, pathOrDescriptor: string, operation: () => Promise<A>) => Effect.tryPromise({ try: operation, catch: systemError({ module: 'FileSystem', method, pathOrDescriptor }) });

const makeWritable = Effect.fnUntraced(function* (folder: string, covers: (entry: Dirent) => boolean) {
    const { join } = yield* Path.Path;
    const entries = yield* tryFile('readdir', folder, () => readdir(folder, { recursive: true, withFileTypes: true }));
    yield* Effect.forEach(
        entries.filter(covers).map(({ parentPath, name }) => join(parentPath, name)),
        (path) => tryFile('chmod', path, () => lstat(path).then(({ mode }) => chmod(path, (mode & 0o7777) | constants.S_IWUSR))),
        { concurrency: 'unbounded', discard: true },
    );
});
const makeFoldersWritable = (folder: string) => makeWritable(folder, (entry) => entry.isDirectory());

const discard = Effect.fnUntraced(function* (folder: string) {
    const [fs, { join }] = yield* Effect.all([FileSystem.FileSystem, Path.Path]);
    yield* Effect.when(Effect.andThen(makeFoldersWritable(folder), fs.remove(folder, { recursive: true, force: true })), fs.exists(join(folder, MARK)));
});

const replace = Effect.fnUntraced(function* <E = never, R = never>(pairs: readonly (readonly [from: string | undefined, to: string])[], prepare?: (staged: string, to: string) => Effect.Effect<unknown, E, R>) {
    const [root, fs, { basename, dirname, join, relative, resolve, resolveWithin }] = yield* Effect.all([NxWorkspace.Current, FileSystem.FileSystem, Path.Path]);
    const contains = (outer: string, inner: string) => Option.isSome(resolveWithin(outer, relative(outer, inner)));
    const locate = (path: string) => Effect.map(fs.realPath(dirname(resolve(path))), (directory) => ({ directory, path: join(directory, basename(resolve(path))) }));
    const receiver = Option.filter(NxWorkspace.callerOnPlatform(root), () => prepare === undefined);
    const [fetches, placements] = Array.partition(pairs, ([source, destination]) =>
        Option.all({ caller: receiver, from: Option.fromUndefinedOr(source) }).pipe(
            Option.filter(({ from }) => contains(root, from) && !contains(root, destination)),
            Option.match({ onNone: () => Result.fail([source, destination] as const), onSome: ({ caller, from }) => Result.succeed(caller.fetch(resolve(from), resolve(destination))) }),
        ),
    );
    yield* Effect.all(fetches, { discard: true });
    const locations = yield* Effect.forEach(
        placements,
        Effect.fnUntraced(function* ([source, destination]) {
            const from = yield* Option.fromUndefinedOr(source).pipe(Option.map(locate), Effect.transposeOption);
            yield* Option.isSome(from) ? fs.makeDirectory(dirname(resolve(destination)), { recursive: true }) : Effect.void;
            const to = yield* locate(destination).pipe(
                Effect.asSome,
                Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeedNone),
            );
            return Option.map(to, (location) => ({ from: Option.map(from, Struct.get('path')), to: location, destination }));
        }),
    );
    const targets = Array.getSomes(locations);
    yield* Effect.forEach(
        targets.filter(({ to }, index) => targets.some((other, position) => Option.exists(other.from, (from) => contains(from, to.path) || contains(to.path, from)) || (index !== position && contains(other.to.path, to.path)))),
        ({ to }) => Effect.fail(PlatformError.badArgument({ module: 'FileSystem', method: 'install', description: `Install path overlaps a source or another destination: ${to.path}` })),
        { discard: true },
    );
    const staged = yield* Effect.forEach(
        targets,
        Effect.fnUntraced(function* ({ from, to: { path, directory }, destination }) {
            const folder = yield* Effect.acquireRelease(fs.makeTempDirectory({ directory, prefix: `.nx-install-${pid}-` }), (staging) => Effect.orDie(discard(staging)));
            yield* fs.writeFileString(join(folder, MARK), '*\n');
            const artifact = join(folder, 'next', basename(path));
            yield* fs.makeDirectory(dirname(artifact));
            const copied = Option.map(
                from,
                Effect.fnUntraced(function* (origin) {
                    yield* Effect.uninterruptible(type() === 'Darwin' ? runProcess(['/bin/cp', '-cpR', origin, artifact]) : tryFile('cp', origin, () => cp(origin, artifact, { recursive: true, verbatimSymlinks: true, preserveTimestamps: true, mode: constants.COPYFILE_FICLONE })));
                    yield* makeFoldersWritable(folder);
                    yield* prepare?.(artifact, destination) ?? Effect.void;
                    return yield* tryFile('lstat', artifact, () => lstat(artifact));
                }),
            );
            return { path, folder, artifact, previous: join(folder, 'previous'), artifactStats: yield* Effect.transposeOption(copied) };
        }),
        { concurrency: 'unbounded' },
    );
    yield* NxRuntime.lock(NxWorkspace.dataDirectory(root, 'install.lock'));
    yield* Effect.forEach(
        staged,
        Effect.fnUntraced(function* ({ path, folder, artifact, previous, artifactStats }) {
            const restore = fs.remove(path, { recursive: true, force: true }).pipe(
                Effect.andThen(Effect.when(fs.rename(previous, path), fs.exists(previous))),
                Effect.catch((error) => fs.remove(join(folder, MARK)).pipe(Effect.andThen(Effect.die(new Error(`Could not restore ${path}. Previous installation remains at ${previous}`, { cause: error }))))),
                Effect.orDie,
            );
            const moveAside = fs.rename(path, previous);
            yield* Effect.acquireRelease((Option.exists(artifactStats, (stats) => stats.isFile()) ? Effect.catch(fs.link(path, previous), () => moveAside) : moveAside).pipe(Effect.catchReason('PlatformError', 'NotFound', () => Effect.void)), (_, exit) => (Exit.isSuccess(exit) ? Effect.void : restore));
            yield* Option.isSome(artifactStats) ? fs.rename(artifact, path) : Effect.void;
        }),
        { discard: true },
    );
    const siblings = yield* Effect.forEach(Array.dedupe(targets.map(({ to }) => to.directory)), (directory) =>
        Effect.map(
            fs.readDirectory(directory),
            Array.map((name) => ({ path: join(directory, name), owner: STAGING.exec(name)?.groups?.['owner'] })),
        ),
    );
    const abandoned = siblings.flat().filter(({ owner }) => {
        const signalled = Result.try({ try: () => owner === undefined || process.kill(Number(owner), 0), catch: (cause) => cause });
        return Result.isFailure(signalled) && Predicate.hasProperty(signalled.failure, 'code') && signalled.failure.code === 'ESRCH';
    });
    yield* Effect.forEach(abandoned, ({ path }) => Effect.ignore(discard(path)), { discard: true });
}, Effect.scoped);

const install = Object.assign(replace, {
    writable: (folder: string) => makeWritable(folder, (entry) => !entry.isSymbolicLink()),
    files: (root: string) => FileSystem.FileSystem.use((fs) => fs.glob(FILES, { root })).pipe(Effect.map((files) => files.toSorted())),
    stage: Effect.fnUntraced(function* (entries: Iterable<readonly [entry: string, source: string]>) {
        const [fs, { dirname, join }] = yield* Effect.all([FileSystem.FileSystem, Path.Path]);
        const folder = yield* fs.makeTempDirectoryScoped();
        yield* Effect.forEach(entries, ([name, source]) => Effect.andThen(fs.makeDirectory(dirname(join(folder, name)), { recursive: true }), fs.copyFile(source, join(folder, name))), { concurrency: 'unbounded', discard: true });
        return folder;
    }),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { install };
