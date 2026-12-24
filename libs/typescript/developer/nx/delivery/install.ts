import { execFileSync } from 'node:child_process';
import { hash } from 'node:crypto';
import { chmod, constants, cp, lstat, readdir } from 'node:fs/promises';
import { platform } from 'node:os';
import process, { pid } from 'node:process';
import { systemError } from '@rasm/process/posix/errno';
import { Array, Effect, Exit, FileSystem, Option, Path, PathFilter, PlatformError, Result, Struct } from 'effect';
import { workspaceDataDirectory } from 'nx/src/utils/cache-directory';
import { Runtime } from '#/runtime';

// --- [VALUES] --------------------------------------------------------------------------

const FILES = PathFilter.select(['**', PathFilter.exclude('**', { directoryOnly: true, subtree: 'self' })], { dot: true });
const STAGING = /^\.nx-install-(?<owner>\d+)-/v;

// --- [OPERATIONS] ----------------------------------------------------------------------

const io = <A>(method: string, pathOrDescriptor: string, operation: () => Promise<A>) => Effect.tryPromise({ try: operation, catch: (cause) => systemError({ module: 'FileSystem', method, pathOrDescriptor, cause }) });

const own = Effect.fnUntraced(function* (folder: string) {
    const { join } = yield* Path.Path;
    const held = yield* io('readdir', folder, () => readdir(folder, { recursive: true, withFileTypes: true }));
    yield* Effect.forEach(
        held.flatMap((each) => (each.isSymbolicLink() ? [] : [join(each.parentPath, each.name)])),
        (at) => io('chmod', at, () => lstat(at).then(({ mode }) => chmod(at, (mode & 0o7777) | constants.S_IWUSR))),
        { concurrency: 'unbounded', discard: true },
    );
});

const discard = (folder: string) => own(folder).pipe(Effect.andThen(FileSystem.FileSystem.use((fs) => fs.remove(folder, { recursive: true, force: true }))));

const replace = Effect.fnUntraced(function* <E = never, R = never>(pairs: readonly (readonly [from: string | undefined, to: string])[], prepare: (staged: string, to: string) => Effect.Effect<unknown, E, R> = () => Effect.void) {
    const [fs, { basename, dirname, join, relative, resolve, resolveWithin }] = yield* Effect.all([FileSystem.FileSystem, Path.Path]);
    const holds = (outer: string, inner: string) => Option.isSome(resolveWithin(outer, relative(outer, inner)));
    const located = (at: string) => Effect.map(fs.realPath(dirname(resolve(at))), (directory) => ({ directory, at: join(directory, basename(resolve(at))) }));
    const targets = yield* Effect.forEach(
        pairs,
        Effect.fnUntraced(function* ([source, destination]) {
            const from = yield* Option.fromUndefinedOr(source).pipe(Option.map(located), Effect.transposeOption);
            yield* fs.makeDirectory(dirname(resolve(destination)), { recursive: true });
            return { from: Option.map(from, Struct.get('at')), to: yield* located(destination), destination };
        }),
    );
    yield* Effect.forEach(
        targets.filter(({ to }, index) => targets.some((other, at) => Option.exists(other.from, (from) => holds(from, to.at) || holds(to.at, from)) || (index !== at && holds(other.to.at, to.at)))),
        ({ to }) => Effect.fail(PlatformError.badArgument({ module: 'FileSystem', method: 'install', description: `Install path overlaps a source or another destination: ${to.at}` })),
        { discard: true },
    );
    const staged = yield* Effect.forEach(
        targets,
        Effect.fnUntraced(function* ({ from, to: { at, directory }, destination }) {
            const folder = yield* Effect.acquireRelease(fs.makeTempDirectory({ directory, prefix: `.nx-install-${pid}-` }), (made) => Effect.orDie(discard(made)));
            yield* fs.writeFileString(join(folder, '.gitignore'), '*\n');
            const artifact = join(folder, basename(at));
            const copied = Option.map(
                from,
                Effect.fnUntraced(function* (origin) {
                    yield* io<unknown>('cp', origin, () => (platform() === 'darwin' ? Promise.try(() => execFileSync('/bin/cp', ['-cpR', origin, artifact], { stdio: 'pipe' })) : cp(origin, artifact, { recursive: true, verbatimSymlinks: true, preserveTimestamps: true, mode: constants.COPYFILE_FICLONE })));
                    yield* own(folder);
                    yield* prepare(artifact, destination);
                    return yield* io('lstat', artifact, () => lstat(artifact));
                }),
            );
            return { at, artifact, previous: join(folder, 'previous'), made: yield* Effect.transposeOption(copied) };
        }),
        { concurrency: 'unbounded' },
    );
    const directories = Array.dedupe(targets.map(({ to }) => to.directory)).toSorted();
    yield* Effect.forEach(directories, (directory) => Runtime.hold(join(workspaceDataDirectory, 'install', `${hash('sha256', directory)}.lock`)), { discard: true });
    yield* Effect.forEach(
        staged,
        Effect.fnUntraced(function* ({ at, artifact, previous, made }) {
            const aside = fs.rename(at, previous);
            yield* Effect.acquireRelease(
                (Option.exists(made, (stats) => stats.isFile()) ? Effect.catch(fs.link(at, previous), () => aside) : aside).pipe(
                    Effect.as(true),
                    Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeed(false)),
                ),
                (held, exit) => Effect.orDie(Exit.isSuccess(exit) ? Effect.void : Effect.andThen(fs.remove(at, { recursive: true, force: true }), held ? fs.rename(previous, at) : Effect.void)),
            );
            yield* Option.isSome(made) ? fs.rename(artifact, at) : Effect.void;
        }),
        { discard: true },
    );
    const beside = yield* Effect.forEach(directories, (directory) =>
        Effect.map(
            fs.readDirectory(directory),
            Array.map((name) => ({ at: join(directory, name), owner: STAGING.exec(name)?.groups?.['owner'] })),
        ),
    );
    const abandoned = beside.flat().filter(({ owner }) => owner !== undefined && Result.isFailure(Result.try(() => process.kill(Number(owner), 0))));
    yield* Effect.forEach(abandoned, ({ at }) => Effect.ignore(discard(at)), { discard: true });
}, Effect.scoped);

const install = Object.assign(replace, {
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
