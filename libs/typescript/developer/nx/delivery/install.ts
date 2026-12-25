import { constants, type Dirent } from 'node:fs';
import { chmod, cp, lstat, readdir } from 'node:fs/promises';
import { type } from 'node:os';
import process, { pid } from 'node:process';
import { workspaceRoot } from '@nx/devkit';
import { run } from '@rasm/process/child/run';
import { systemError } from '@rasm/process/posix/errno';
import { Array, Effect, Exit, FileSystem, Option, Path, PathFilter, PlatformError, Predicate, Result, Struct } from 'effect';
import { workspaceDataDirectory } from 'nx/src/utils/cache-directory';
import { Runtime } from '#/runtime';
import { NxWorkspace } from '#/workspace';

// --- [VALUES] --------------------------------------------------------------------------

const FILES = PathFilter.select(['**', PathFilter.exclude('**', { directoryOnly: true, subtree: 'self' })], { dot: true });
const MARK = '.gitignore';
const STAGING = /^\.nx-install-(?<owner>\d+)-/v;

// --- [OPERATIONS] ----------------------------------------------------------------------

const io = <A>(method: string, pathOrDescriptor: string, operation: () => Promise<A>) => Effect.tryPromise({ try: operation, catch: (cause) => systemError({ module: 'FileSystem', method, pathOrDescriptor, cause }) });

const own = Effect.fnUntraced(function* (folder: string, covers: (entry: Dirent) => boolean) {
    const { join } = yield* Path.Path;
    const held = yield* io('readdir', folder, () => readdir(folder, { recursive: true, withFileTypes: true }));
    yield* Effect.forEach(
        held.filter(covers).map(({ parentPath, name }) => join(parentPath, name)),
        (at) => io('chmod', at, () => lstat(at).then(({ mode }) => chmod(at, (mode & 0o7777) | constants.S_IWUSR))),
        { concurrency: 'unbounded', discard: true },
    );
});
const unseal = (folder: string) => own(folder, (entry) => entry.isDirectory());

const discard = Effect.fnUntraced(function* (folder: string) {
    const [fs, { join }] = yield* Effect.all([FileSystem.FileSystem, Path.Path]);
    yield* Effect.when(Effect.andThen(unseal(folder), fs.remove(folder, { recursive: true, force: true })), fs.exists(join(folder, MARK)));
});

const replace = Effect.fnUntraced(function* <E = never, R = never>(pairs: readonly (readonly [from: string | undefined, to: string])[], prepare?: (staged: string, to: string) => Effect.Effect<unknown, E, R>) {
    const [fs, { basename, dirname, join, relative, resolve, resolveWithin }] = yield* Effect.all([FileSystem.FileSystem, Path.Path]);
    const holds = (outer: string, inner: string) => Option.isSome(resolveWithin(outer, relative(outer, inner)));
    const located = (at: string) => Effect.map(fs.realPath(dirname(resolve(at))), (directory) => ({ directory, at: join(directory, basename(resolve(at))) }));
    const receiver = Option.filter(NxWorkspace.receiver(workspaceRoot), () => prepare === undefined);
    const [fetches, placed] = Array.partition(pairs, ([source, destination]) =>
        Option.all({ caller: receiver, from: Option.fromUndefinedOr(source) }).pipe(
            Option.filter(({ from }) => holds(workspaceRoot, from) && !holds(workspaceRoot, destination)),
            Option.match({ onNone: () => Result.fail([source, destination] as const), onSome: ({ caller, from }) => Result.succeed(caller.fetch(resolve(from), resolve(destination))) }),
        ),
    );
    yield* Effect.all(fetches, { discard: true });
    const found = yield* Effect.forEach(
        placed,
        Effect.fnUntraced(function* ([source, destination]) {
            const from = yield* Option.fromUndefinedOr(source).pipe(Option.map(located), Effect.transposeOption);
            yield* Option.isSome(from) ? fs.makeDirectory(dirname(resolve(destination)), { recursive: true }) : Effect.void;
            const to = yield* located(destination).pipe(
                Effect.asSome,
                Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeedNone),
            );
            return Option.map(to, (held) => ({ from: Option.map(from, Struct.get('at')), to: held, destination }));
        }),
    );
    const targets = Array.getSomes(found);
    yield* Effect.forEach(
        targets.filter(({ to }, index) => targets.some((other, at) => Option.exists(other.from, (from) => holds(from, to.at) || holds(to.at, from)) || (index !== at && holds(other.to.at, to.at)))),
        ({ to }) => Effect.fail(PlatformError.badArgument({ module: 'FileSystem', method: 'install', description: `Install path overlaps a source or another destination: ${to.at}` })),
        { discard: true },
    );
    const staged = yield* Effect.forEach(
        targets,
        Effect.fnUntraced(function* ({ from, to: { at, directory }, destination }) {
            const folder = yield* Effect.acquireRelease(fs.makeTempDirectory({ directory, prefix: `.nx-install-${pid}-` }), (made) => Effect.orDie(discard(made)));
            yield* fs.writeFileString(join(folder, MARK), '*\n');
            const artifact = join(folder, 'next', basename(at));
            yield* fs.makeDirectory(dirname(artifact));
            const copied = Option.map(
                from,
                Effect.fnUntraced(function* (origin) {
                    yield* Effect.uninterruptible(type() === 'Darwin' ? run(['/bin/cp', '-cpR', origin, artifact]) : io('cp', origin, () => cp(origin, artifact, { recursive: true, verbatimSymlinks: true, preserveTimestamps: true, mode: constants.COPYFILE_FICLONE })));
                    yield* unseal(folder);
                    yield* prepare?.(artifact, destination) ?? Effect.void;
                    return yield* io('lstat', artifact, () => lstat(artifact));
                }),
            );
            return { at, folder, artifact, previous: join(folder, 'previous'), made: yield* Effect.transposeOption(copied) };
        }),
        { concurrency: 'unbounded' },
    );
    yield* Runtime.hold(join(workspaceDataDirectory, 'install.lock'));
    yield* Effect.forEach(
        staged,
        Effect.fnUntraced(function* ({ at, folder, artifact, previous, made }) {
            const restore = fs.remove(at, { recursive: true, force: true }).pipe(
                Effect.andThen(Effect.when(fs.rename(previous, at), fs.exists(previous))),
                Effect.catch((error) => fs.remove(join(folder, MARK)).pipe(Effect.andThen(Effect.die(new Error(`Could not restore ${at}. Previous installation remains at ${previous}`, { cause: error }))))),
                Effect.orDie,
            );
            const aside = fs.rename(at, previous);
            yield* Effect.acquireRelease((Option.exists(made, (stats) => stats.isFile()) ? Effect.catch(fs.link(at, previous), () => aside) : aside).pipe(Effect.catchReason('PlatformError', 'NotFound', () => Effect.void)), (_, exit) => (Exit.isSuccess(exit) ? Effect.void : restore));
            yield* Option.isSome(made) ? fs.rename(artifact, at) : Effect.void;
        }),
        { discard: true },
    );
    const beside = yield* Effect.forEach(Array.dedupe(targets.map(({ to }) => to.directory)), (directory) =>
        Effect.map(
            fs.readDirectory(directory),
            Array.map((name) => ({ at: join(directory, name), owner: STAGING.exec(name)?.groups?.['owner'] })),
        ),
    );
    const abandoned = beside.flat().filter(({ owner }) => {
        const signalled = Result.try({ try: () => owner === undefined || process.kill(Number(owner), 0), catch: (cause) => cause });
        return Result.isFailure(signalled) && Predicate.hasProperty(signalled.failure, 'code') && signalled.failure.code === 'ESRCH';
    });
    yield* Effect.forEach(abandoned, ({ at }) => Effect.ignore(discard(at)), { discard: true });
}, Effect.scoped);

const install = Object.assign(replace, {
    writable: (folder: string) => own(folder, (entry) => !entry.isSymbolicLink()),
    files: (root: string) => FileSystem.FileSystem.use((fs) => fs.glob(FILES, { root })).pipe(Effect.map((found) => found.toSorted())),
    stage: Effect.fnUntraced(function* (entries: Iterable<readonly [entry: string, source: string]>) {
        const [fs, { dirname, join }] = yield* Effect.all([FileSystem.FileSystem, Path.Path]);
        const folder = yield* fs.makeTempDirectoryScoped();
        yield* Effect.forEach(entries, ([at, source]) => Effect.andThen(fs.makeDirectory(dirname(join(folder, at)), { recursive: true }), fs.copyFile(source, join(folder, at))), { concurrency: 'unbounded', discard: true });
        return folder;
    }),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { install };
