import { posix } from 'node:path';
import { Effect, type FileSystem, HashSet, Match, Option, PathFilter, PlatformError, Semaphore, Stream } from 'effect';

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
        existing = 'replace',
        preserveTimestamps = false,
        concurrency = 4,
        filter = PathFilter.empty,
        onFile = () => Effect.void,
    }: {
        readonly followSymlinks?: boolean | undefined;
        readonly existing?: 'replace' | 'keep' | 'refuse' | undefined;
        readonly preserveTimestamps?: boolean | undefined;
        readonly concurrency?: number | undefined;
        readonly filter?: PathFilter.Input | undefined;
        readonly onFile?: ((path: string, info: FileSystem.File.Info) => Effect.Effect<void>) | undefined;
    } = {},
) {
    const gate = Semaphore.makeUnsafe(concurrency);
    const rules = PathFilter.fromInput(filter);
    const shared = from.fs === to.fs;
    const read = followSymlinks ? from.fs.stat : from.fs.lstat;
    const clear = Effect.fnUntraced(function* (target: string, type: FileSystem.File.Type, parent: Effect.Effect<unknown, PlatformError.PlatformError>) {
        yield* parent;
        const standing = yield* to.fs.lstat(target).pipe(
            Effect.asSome,
            Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeedNone),
        );
        yield* existing === 'refuse' && Option.isSome(standing) ? PlatformError.systemError({ _tag: 'AlreadyExists', module: 'FileSystem', method: 'copy', pathOrDescriptor: target }) : Effect.void;
        const free = existing !== 'keep' || Option.isNone(standing);
        yield* free && type !== 'Directory' && Option.exists(standing, (found) => found.type === 'SymbolicLink' || type === 'SymbolicLink') ? to.fs.remove(target) : Effect.void;
        return free;
    });
    const walk: (inner: string, kept: boolean, ancestors: HashSet.HashSet<string>, parent: Effect.Effect<unknown, PlatformError.PlatformError>) => Effect.Effect<boolean, PlatformError.PlatformError> = Effect.fnUntraced(function* (inner, kept, ancestors, parent) {
        const source = posix.join(from.path, inner);
        const target = posix.join(to.path, inner);
        const info = yield* read(source);
        const cleared = clear(target, info.type, parent);
        const placed = Match.value(info.type).pipe(
            Match.when('File', () => Effect.andThen(gate.withPermit(shared ? from.fs.copyFile(source, target) : from.fs.stream(source).pipe(Stream.run(to.fs.sink(target, { mode: info.mode === 0 ? 0o644 : info.mode & 0o777 })))), onFile(inner, info))),
            Match.when('SymbolicLink', () => Effect.flatMap(from.fs.readLink(source), (link) => to.fs.symlink(link, target))),
            Match.orElse((type) => refuse(`cannot copy ${type}: ${source}`)),
        );
        const entry = kept ? Effect.flatMap(cleared, (free) => (free ? Effect.as(placed, true) : Effect.succeed(false))) : Effect.succeed(false);
        const written = yield* info.type === 'Directory' ? descend(inner, info.mode === 0 ? 0o755 : info.mode & 0o777, kept, ancestors, cleared) : entry;
        const times = Option.all([info.atime, info.mtime]);
        yield* written && preserveTimestamps && info.type !== 'SymbolicLink' && Option.isSome(times) ? to.fs.utimes(target, ...times.value) : Effect.void;
        return written;
    });
    const descend = Effect.fnUntraced(function* (inner: string, mode: number, kept: boolean, ancestors: HashSet.HashSet<string>, cleared: Effect.Effect<boolean, PlatformError.PlatformError>) {
        const source = posix.join(from.path, inner);
        const target = posix.join(to.path, inner);
        const key = yield* from.fs.realPath(source);
        yield* HashSet.has(ancestors, key) ? refuse(`symbolic link cycle at ${source}`) : Effect.void;
        const made = yield* Effect.cached(Effect.andThen(cleared, to.fs.makeDirectory(target, { recursive: true, mode: mode | 0o700 })));
        yield* kept ? made : Effect.void;
        const entries = yield* gate.withPermit(from.fs.readDirectoryEntries(source));
        const inside = yield* Effect.forEach(
            entries,
            ({ name, type }) => {
                const path = posix.join(inner, name);
                const directory = type === 'Directory';
                const decision = PathFilter.match(rules, path, { directory });
                const chosen = !PathFilter.excludes(rules, path, { directory });
                const opens = type !== 'File' && (decision._tag !== 'Exclude' || (directory && decision.rule.subtree !== 'barrier'));
                return chosen || opens ? walk(path, chosen, HashSet.add(ancestors, key), made) : Effect.succeed(false);
            },
            { concurrency: 'unbounded' },
        );
        const written = kept || inside.includes(true);
        yield* written && (mode & 0o700) !== 0o700 ? to.fs.chmod(target, mode) : Effect.void;
        return written;
    });
    const nested = shared && (yield* read(from.path)).type === 'Directory' ? yield* Effect.zipWith(canonical(from), canonical(to), (source, target) => target === source || target.startsWith(`${source}/`)) : false;
    yield* nested ? refuse(`cannot copy ${from.path} into itself`) : Effect.void;
    yield* walk('', true, HashSet.empty(), Effect.void);
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { transfer };
