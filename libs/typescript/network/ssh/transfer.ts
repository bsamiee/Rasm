import { posix } from 'node:path';
import { Effect, type FileSystem, HashSet, Match, Option, PathFilter, PlatformError, Semaphore, Stream } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

type FileLocation = { readonly fs: FileSystem.FileSystem; readonly path: string };

// --- [OPERATIONS] ----------------------------------------------------------------------

const refuse = (description: string) => PlatformError.badArgument({ module: 'FileSystem', method: 'copy', description });
const resolveCanonicalPath = ({ fs, path }: FileLocation): Effect.Effect<string, PlatformError.PlatformError> => {
    const parent = posix.dirname(path);
    return fs.realPath(path).pipe(Effect.catchReason('PlatformError', 'NotFound', (_reason, error) => (parent === path ? error : Effect.map(resolveCanonicalPath({ fs, path: parent }), (existing) => posix.join(existing, posix.basename(path))))));
};

const transfer = Effect.fn('transfer')(function* (
    from: FileLocation,
    to: FileLocation,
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
    const permits = Semaphore.makeUnsafe(concurrency);
    const rules = PathFilter.fromInput(filter);
    const isSameFileSystem = from.fs === to.fs;
    const read = followSymlinks ? from.fs.stat : from.fs.lstat;
    const prepareTarget = Effect.fnUntraced(function* (target: string, type: FileSystem.File.Type, parent: Effect.Effect<unknown, PlatformError.PlatformError>) {
        yield* parent;
        const existingInfo = yield* to.fs.lstat(target).pipe(
            Effect.asSome,
            Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeedNone),
        );
        yield* existing === 'refuse' && Option.isSome(existingInfo) ? PlatformError.systemError({ _tag: 'AlreadyExists', module: 'FileSystem', method: 'copy', pathOrDescriptor: target }) : Effect.void;
        const isWritable = existing !== 'keep' || Option.isNone(existingInfo);
        yield* isWritable && Option.exists(existingInfo, (targetInfo) => type === 'SymbolicLink' || (type === 'File' && targetInfo.type === 'SymbolicLink')) ? to.fs.remove(target) : Effect.void;
        return isWritable;
    });
    const walk: (inner: string, isSelected: boolean, ancestors: HashSet.HashSet<string>, parent: Effect.Effect<unknown, PlatformError.PlatformError>) => Effect.Effect<boolean, PlatformError.PlatformError> = Effect.fnUntraced(function* (inner, isSelected, ancestors, parent) {
        const source = posix.join(from.path, inner);
        const target = posix.join(to.path, inner);
        const info = yield* read(source);
        const preparedTarget = prepareTarget(target, info.type, parent);
        const copyEntry = Match.value(info.type).pipe(
            Match.when('File', () => Effect.andThen(permits.withPermit(isSameFileSystem ? from.fs.copyFile(source, target) : from.fs.stream(source).pipe(Stream.run(to.fs.sink(target, { mode: info.mode === 0 ? 0o644 : info.mode & 0o777 })))), onFile(inner, info))),
            Match.when('SymbolicLink', () => Effect.flatMap(from.fs.readLink(source), (link) => to.fs.symlink(link, target))),
            Match.orElse((type) => refuse(`cannot copy ${type}: ${source}`)),
        );
        const entry = isSelected ? Effect.flatMap(preparedTarget, (isWritable) => (isWritable ? Effect.as(copyEntry, true) : Effect.succeed(false))) : Effect.succeed(false);
        const hasWritten = yield* info.type === 'Directory' ? descend(inner, info.mode === 0 ? 0o755 : info.mode & 0o777, isSelected, ancestors, preparedTarget) : entry;
        const times = Option.all([info.atime, info.mtime]);
        yield* hasWritten && preserveTimestamps && info.type !== 'SymbolicLink' && Option.isSome(times) ? to.fs.utimes(target, ...times.value) : Effect.void;
        return hasWritten;
    });
    const descend = Effect.fnUntraced(function* (inner: string, mode: number, isSelected: boolean, ancestors: HashSet.HashSet<string>, preparedTarget: Effect.Effect<boolean, PlatformError.PlatformError>) {
        const source = posix.join(from.path, inner);
        const target = posix.join(to.path, inner);
        const key = yield* from.fs.realPath(source);
        yield* HashSet.has(ancestors, key) ? refuse(`symbolic link cycle at ${source}`) : Effect.void;
        const makeFolder = yield* Effect.cached(Effect.andThen(preparedTarget, to.fs.makeDirectory(target, { recursive: true, mode: mode | 0o700 })));
        yield* isSelected ? makeFolder : Effect.void;
        const entries = yield* permits.withPermit(from.fs.readDirectoryEntries(source));
        const writtenChildren = yield* Effect.forEach(
            entries,
            ({ name, type }) => {
                const path = posix.join(inner, name);
                const isDirectory = type === 'Directory';
                const decision = PathFilter.match(rules, path, { directory: isDirectory });
                const isChosen = !PathFilter.excludes(rules, path, { directory: isDirectory });
                const isTraversed = type !== 'File' && (decision._tag !== 'Exclude' || (isDirectory && decision.rule.subtree !== 'barrier'));
                return isChosen || isTraversed ? walk(path, isChosen, HashSet.add(ancestors, key), makeFolder) : Effect.succeed(false);
            },
            { concurrency: 'unbounded' },
        );
        const hasWritten = isSelected || writtenChildren.includes(true);
        yield* hasWritten && (mode & 0o700) !== 0o700 ? to.fs.chmod(target, mode) : Effect.void;
        return hasWritten;
    });
    const isNested = isSameFileSystem && (yield* read(from.path)).type === 'Directory' ? yield* Effect.zipWith(resolveCanonicalPath(from), resolveCanonicalPath(to), (source, target) => target === source || target.startsWith(`${source}/`)) : false;
    yield* isNested ? refuse(`cannot copy ${from.path} into itself`) : Effect.void;
    yield* walk('', true, HashSet.empty(), Effect.void);
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { transfer };
