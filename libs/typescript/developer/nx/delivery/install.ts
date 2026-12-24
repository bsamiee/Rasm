import { hash } from 'node:crypto';
import { chmod, constants, cp, link, lstat, readdir } from 'node:fs/promises';
import { platform } from 'node:os';
import { getSystemErrorMessage, getSystemErrorName } from 'node:util';
import { FileLock } from '@nx/devkit/internal';
import { systemError } from '@rasm/process/posix/errno';
import { Array, Effect, Exit, FileSystem, Option, Path, PathFilter, PlatformError, Predicate, Ref, Stream, Struct, UndefinedOr } from 'effect';
import { ChildProcess } from 'effect/process';
import { workspaceDataDirectory } from 'nx/src/utils/cache-directory';
import { Runtime } from '#/runtime';

// --- [VALUES] --------------------------------------------------------------------------

const FILES = PathFilter.select(['**', PathFilter.exclude('**', { directoryOnly: true, subtree: 'self' })], { dot: true });
const NATIVE_PLATFORM = { darwin: { errno: '__error', rename: 'renameatx_np', cwd: -2, excl: 4 }, linux: { errno: '__errno_location', rename: 'renameat2', cwd: -100, excl: 1 } } as const;
const RENAME_EXCHANGE = 2;
const LOCK = '.lock';
const STAGING = '.nx-install-';

// --- [OPERATIONS] ----------------------------------------------------------------------

const io = <A>(method: string, pathOrDescriptor: string, operation: () => Promise<A>) => Effect.tryPromise({ try: operation, catch: (cause) => systemError({ module: 'FileSystem', method, pathOrDescriptor, cause }) });
const entry = (at: string) => io('lstat', at, () => lstat(at, { bigint: true })).pipe(Effect.catchReason('PlatformError', 'NotFound', () => Effect.undefined));
const own = Effect.fnUntraced(function* (folder: string, files: boolean = false) {
    const [{ join }, held] = yield* Effect.all([Path.Path, io('readdir', folder, () => readdir(folder, { recursive: true, withFileTypes: true }))]);
    const paths = held.flatMap((each) => ((files ? each.isFile() : each.isDirectory()) ? [join(each.parentPath, each.name)] : []));
    yield* Effect.forEach(paths, (at) => io('chmod', at, () => lstat(at).then(({ mode }) => ((mode & constants.S_IWUSR) === 0 ? chmod(at, (mode & 0o7777) | constants.S_IWUSR) : undefined))), { concurrency: 'unbounded', discard: true });
});

const native = Effect.fnUntraced(function* (spec: (typeof NATIVE_PLATFORM)['darwin' | 'linux']) {
    const { DynamicLibrary, getInt32 } = yield* io('import', 'node:ffi', () => import('node:ffi'));
    const library = yield* Effect.acquireDisposable(Effect.try({ try: () => new DynamicLibrary(null), catch: (cause) => systemError({ module: 'FileSystem', method: 'dlopen', cause }) }));
    const errno = library.getFunction(spec.errno, { arguments: [], return: 'pointer' });
    const rename = library.getFunction(spec.rename, { arguments: ['int32', 'string', 'int32', 'string', 'uint32'], return: 'int32' });
    const move = (from: string, to: string, flags: number) => {
        const failed = (cause: unknown) => systemError({ module: 'FileSystem', method: spec.rename, pathOrDescriptor: `${from} -> ${to}`, cause });
        return Effect.try({ try: () => rename(spec.cwd, from, spec.cwd, to, flags) && -getInt32(errno()), catch: failed }).pipe(
            Effect.filterOrFail(
                (code) => code === 0,
                (code) => failed(Object.assign(new Error(getSystemErrorMessage(code)), { code: getSystemErrorName(code), errno: code })),
            ),
            Effect.asVoid,
        );
    };
    return { exchange: (from: string, to: string) => move(from, to, RENAME_EXCHANGE), create: (from: string, to: string) => move(from, to, spec.excl) };
});

const replace = Effect.fnUntraced(function* <E = never, R = never>(pairs: readonly (readonly [from: string | undefined, to: string])[], prepare: (staged: string, to: string) => Effect.Effect<unknown, E, R> = () => Effect.void) {
    const [fs, { basename, dirname, join, relative, resolve, resolveWithin }] = yield* Effect.all([FileSystem.FileSystem, Path.Path]);
    const overlaps = (one: string, other: string) => Option.isSome(resolveWithin(one, relative(one, other)));
    const invalid = (description: string) => PlatformError.badArgument({ module: 'FileSystem', method: 'install', description });
    yield* Effect.forEach(
        pairs.flatMap(([from, to]) => [...Array.fromNullishOr(from), to]).filter((at) => at.length === 0 || at.includes('\0') || basename(resolve(at)) === ''),
        () => Effect.fail(invalid('Expected nonempty install paths below a filesystem root without NUL bytes')),
        { discard: true },
    );
    const targets = Array.getSomes(
        yield* Effect.forEach(
            pairs,
            Effect.fnUntraced(function* ([source, destination]) {
                const to = resolve(destination);
                const from = yield* Option.fromUndefinedOr(source).pipe(
                    Option.map((at) =>
                        fs.realPath(dirname(resolve(at))).pipe(
                            Effect.map((dir) => join(dir, basename(resolve(at)))),
                            Effect.tap(() => fs.makeDirectory(dirname(to), { recursive: true })),
                        ),
                    ),
                    Effect.transposeOption,
                );
                const directory = yield* fs.realPath(dirname(to)).pipe(Effect.catchReason('PlatformError', 'NotFound', () => Effect.undefined));
                return Option.map(Option.fromUndefinedOr(directory), (parent) => ({ from, to: join(parent, basename(to)), directory: parent, destination }));
            }),
        ),
    );
    yield* Effect.forEach(
        targets.filter(({ to }, index) => targets.some((other, at) => Option.exists(other.from, (from) => overlaps(from, to) || overlaps(to, from)) || (index !== at && overlaps(other.to, to)))),
        ({ to }) => Effect.fail(invalid(`Install path overlaps a source or another destination: ${to}`)),
        { discard: true },
    );
    const host = platform();
    const operations = host === 'darwin' || host === 'linux' ? yield* native(NATIVE_PLATFORM[host]) : undefined;
    const staged = yield* Effect.forEach(
        targets,
        Effect.fnUntraced(function* ({ from, to, directory, destination }) {
            const retain = yield* Ref.make(false);
            const temporary = yield* Effect.acquireRelease(fs.makeTempDirectory({ directory, prefix: STAGING }).pipe(Effect.tap((folder) => (operations === undefined ? Effect.void : Runtime.hold(join(folder, LOCK))))), (folder) =>
                retain.pipe(
                    Ref.get,
                    Effect.flatMap((kept) => (kept ? fs.remove(join(folder, '.gitignore')) : Effect.andThen(own(folder), fs.remove(folder, { recursive: true, force: true })))),
                    Effect.orDie,
                ),
            );
            yield* fs.writeFileString(join(temporary, '.gitignore'), '*\n');
            const artifact = join(temporary, basename(to));
            const previous = join(temporary, `${basename(to)}.previous`);
            const preserve = (undo: Effect.Effect<void, PlatformError.PlatformError>, kept: string) => undo.pipe(Effect.catchCause((cause) => Ref.set(retain, true).pipe(Effect.andThen(Effect.die(new Error(`Could not restore ${to}. Previous installation remains at ${kept}`, { cause }))))));
            const vacant = entry(to).pipe(Effect.flatMap((found) => (found === undefined ? Effect.void : Effect.fail(invalid(`Install changed before rollback: ${to}`)))));
            const prepared = yield* from.pipe(
                Option.map((origin) =>
                    (host === 'darwin'
                        ? ChildProcess.make('/bin/cp', ['-cpR', origin, artifact]).pipe(
                              Effect.flatMap((handle) => Effect.all([handle.exitCode, handle.stderr.pipe(Stream.decodeText, Stream.mkString)], { concurrency: 'unbounded' })),
                              Effect.filterOrFail(
                                  ([code]) => code === 0,
                                  ([code, stderr]) => systemError({ module: 'FileSystem', method: 'cp', pathOrDescriptor: origin, cause: new Error(stderr.trim() || `/bin/cp exited ${code}`) }),
                              ),
                              Effect.asVoid,
                              Effect.scoped,
                          )
                        : io('cp', origin, () => cp(origin, artifact, { recursive: true, verbatimSymlinks: true, preserveTimestamps: true, mode: constants.COPYFILE_FICLONE }))
                    ).pipe(
                        Effect.uninterruptible,
                        Effect.andThen(own(temporary)),
                        Effect.andThen(prepare(artifact, destination)),
                        Effect.andThen(entry(artifact)),
                        Effect.filterOrFail(Predicate.isNotUndefined, () => invalid(`Prepared install artifact is missing: ${artifact}`)),
                    ),
                ),
                Effect.transposeOption,
            );
            const assertInstalled = entry(to).pipe(Effect.flatMap((found) => (Option.exists(prepared, ({ ino, dev }) => found?.ino === ino && found.dev === dev) ? Effect.void : Effect.fail(invalid(`Install changed before rollback: ${to}`)))));
            const commit = Option.match(prepared, {
                onNone: () =>
                    Effect.acquireRelease(
                        (operations?.create(to, artifact) ?? fs.rename(to, artifact)).pipe(
                            Effect.as(true),
                            Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeed(false)),
                        ),
                        (removed, exit) => (removed && Exit.isFailure(exit) ? preserve(operations?.create(artifact, to) ?? vacant.pipe(Effect.andThen(fs.rename(artifact, to))), artifact) : Effect.void),
                    ),
                onSome: (stats) =>
                    UndefinedOr.match(operations, {
                        onDefined: ({ create, exchange }) =>
                            Effect.acquireRelease(
                                create(artifact, to).pipe(
                                    Effect.as(assertInstalled.pipe(Effect.andThen(create(to, artifact)), Effect.orDie)),
                                    Effect.catchReason('PlatformError', 'AlreadyExists', () => exchange(artifact, to).pipe(Effect.as(preserve(assertInstalled.pipe(Effect.andThen(exchange(artifact, to))), artifact)))),
                                ),
                                (undo, exit) => (Exit.isFailure(exit) ? undo : Effect.void),
                            ),
                        onUndefined: Effect.fnUntraced(function* () {
                            const installed = yield* entry(to);
                            const replaced = installed?.isFile() === true && stats.isFile();
                            const rollback = replaced ? preserve(assertInstalled.pipe(Effect.andThen(fs.rename(previous, to))), previous) : assertInstalled.pipe(Effect.andThen(fs.rename(to, artifact)), Effect.orDie);
                            yield* replaced
                                ? io('link', to, () => link(to, previous))
                                : Effect.forEach(Array.fromNullishOr(installed), () => Effect.acquireRelease(fs.rename(to, previous), (_, exit) => (Exit.isFailure(exit) ? preserve(vacant.pipe(Effect.andThen(fs.rename(previous, to))), previous) : Effect.void)), { discard: true });
                            yield* Effect.acquireRelease(fs.rename(artifact, to), (_, exit) => (Exit.isFailure(exit) ? rollback : Effect.void));
                        }),
                    }),
            });
            return { temporary, commit };
        }),
        { concurrency: 'unbounded' },
    );
    const active = new Set(staged.map(Struct.get('temporary')));
    const directories = Array.dedupe(targets.map(({ directory }) => directory)).toSorted();
    yield* Effect.forEach(directories, (directory) => Runtime.hold(join(workspaceDataDirectory, 'install', `${hash('sha256', directory)}.lock`)), { discard: true });
    yield* Effect.forEach(staged, Struct.get('commit'), { discard: true });
    const candidates = yield* Effect.forEach(
        operations === undefined ? [] : directories,
        (directory) =>
            io('readdir', directory, () => readdir(directory, { withFileTypes: true })).pipe(
                Effect.map((entries) => entries.flatMap((held) => (held.isDirectory() && held.name.startsWith(STAGING) ? [join(directory, held.name)] : [])).filter((folder) => !active.has(folder))),
                Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeed(Array.empty<string>())),
            ),
        { concurrency: 'unbounded' },
    );
    const abandoned = yield* Effect.filter(candidates.flat(), (folder) => Effect.map(fs.exists(join(folder, '.gitignore')), (marked) => marked && !new FileLock(join(folder, LOCK)).check()), { concurrency: 'unbounded' });
    yield* Effect.forEach(abandoned, (folder) => own(folder).pipe(Effect.andThen(fs.remove(folder, { recursive: true, force: true })), Effect.ignore), { discard: true });
}, Effect.scoped);

const install = Object.assign(replace, {
    writable: (folder: string) => own(folder, true),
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
