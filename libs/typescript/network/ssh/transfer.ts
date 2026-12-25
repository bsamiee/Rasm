import { posix } from 'node:path';
import { Effect, type FileSystem, Function, HashSet, Match, Option, PlatformError, Semaphore, Stream } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

type Place = { readonly fs: FileSystem.FileSystem; readonly path: string };

// --- [OPERATIONS] ----------------------------------------------------------------------

const refuse = (description: string) => PlatformError.badArgument({ module: 'FileSystem', method: 'copy', description });
const canonical = ({ fs, path }: Place): Effect.Effect<string, PlatformError.PlatformError> => fs.realPath(path).pipe(Effect.catchReason('PlatformError', 'NotFound', () => Effect.map(canonical({ fs, path: posix.dirname(path) }), (parent) => posix.join(parent, posix.basename(path)))));

const transfer = Effect.fn('transfer')(function* (
    from: Place,
    to: Place,
    {
        followSymlinks = true,
        overwrite = true,
        preserveTimestamps = false,
        concurrency = 4,
        filter = Function.constTrue,
        onFile = () => Effect.void,
    }: {
        readonly followSymlinks?: boolean | undefined;
        readonly overwrite?: boolean | undefined;
        readonly preserveTimestamps?: boolean | undefined;
        readonly concurrency?: number | undefined;
        readonly filter?: ((path: string, info: FileSystem.File.Info) => boolean) | undefined;
        readonly onFile?: ((path: string, info: FileSystem.File.Info) => Effect.Effect<void>) | undefined;
    } = {},
) {
    const gate = Semaphore.makeUnsafe(concurrency);
    const shared = from.fs === to.fs;
    const read = followSymlinks ? from.fs.stat : from.fs.lstat;
    const walk = (inner: string, ancestors: HashSet.HashSet<string>): Effect.Effect<void, PlatformError.PlatformError> => Effect.flatMap(read(posix.join(from.path, inner)), (info) => (inner === '' || filter(inner, info) ? copy(inner, info, ancestors) : Effect.void));
    const copy = Effect.fnUntraced(function* (inner: string, info: FileSystem.File.Info, ancestors: HashSet.HashSet<string>) {
        const source = posix.join(from.path, inner);
        const target = posix.join(to.path, inner);
        const held = yield* to.fs.lstat(target).pipe(
            Effect.asSome,
            Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeedNone),
        );
        yield* overwrite || Option.isNone(held) ? Effect.void : PlatformError.systemError({ _tag: 'AlreadyExists', module: 'FileSystem', method: 'copy', pathOrDescriptor: target });
        const clear = Option.exists(held, ({ type }) => type === 'SymbolicLink' || info.type === 'SymbolicLink') ? to.fs.remove(target) : Effect.void;
        yield* Match.value(info.type).pipe(
            Match.when('File', () => clear.pipe(Effect.andThen(gate.withPermit(shared ? from.fs.copyFile(source, target) : from.fs.stream(source).pipe(Stream.run(to.fs.sink(target, { mode: info.mode === 0 ? 0o644 : info.mode & 0o777 }))))), Effect.andThen(onFile(inner, info)))),
            Match.when('SymbolicLink', () => Effect.flatMap(from.fs.readLink(source), (link) => Effect.andThen(clear, to.fs.symlink(link, target)))),
            Match.when('Directory', () => descend(inner, info.mode === 0 ? 0o755 : info.mode & 0o777, ancestors)),
            Match.orElse((type) => refuse(`cannot copy ${type}: ${source}`)),
        );
        const times = Option.all([info.atime, info.mtime]);
        yield* preserveTimestamps && info.type !== 'SymbolicLink' && Option.isSome(times) ? to.fs.utimes(target, ...times.value) : Effect.void;
    });
    const descend = Effect.fnUntraced(function* (inner: string, mode: number, ancestors: HashSet.HashSet<string>) {
        const source = posix.join(from.path, inner);
        const target = posix.join(to.path, inner);
        const key = yield* from.fs.realPath(source);
        yield* HashSet.has(ancestors, key) ? refuse(`symbolic link cycle at ${source}`) : Effect.void;
        const names = yield* gate.withPermit(from.fs.readDirectory(source));
        yield* to.fs.makeDirectory(target, { recursive: true, mode: mode | 0o700 });
        yield* Effect.forEach(names, (name) => walk(posix.join(inner, name), HashSet.add(ancestors, key)), { concurrency: 'unbounded', discard: true });
        yield* (mode & 0o700) === 0o700 ? Effect.void : to.fs.chmod(target, mode);
    });
    const inside = shared && (yield* read(from.path)).type === 'Directory' ? yield* Effect.zipWith(canonical(from), canonical(to), (source, target) => target === source || target.startsWith(`${source}/`)) : false;
    yield* inside ? refuse(`cannot copy ${from.path} into itself`) : Effect.void;
    yield* walk('', HashSet.empty());
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { transfer };
