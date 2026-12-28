import { posix } from 'node:path';
import { ByteSize, Effect, Equivalence, type FileSystem, Option, type Path, PathFilter, PlatformError, Semaphore, Stream, Struct } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

type FileLocation = { readonly fs: FileSystem.FileSystem; readonly path: string; readonly paths?: Pick<Path.Path, 'basename' | 'dirname' | 'isAbsolute' | 'join' | 'parse' | 'relative' | 'sep'> };

// --- [OPERATIONS] ----------------------------------------------------------------------

const transfer = Effect.fn('transfer')(function* (
    from: FileLocation,
    to: FileLocation,
    {
        followSymlinks = true,
        existing = 'replace',
        preserveTimestamps = false,
        concurrency = 4,
        filter = PathFilter.empty,
        onFile,
    }: {
        readonly followSymlinks?: boolean | undefined;
        readonly existing?: 'replace' | 'keep' | 'refuse' | undefined;
        readonly preserveTimestamps?: boolean | undefined;
        readonly concurrency?: number | undefined;
        readonly filter?: PathFilter.Input | undefined;
        readonly onFile?: ((path: string, info: FileSystem.File.Info) => Effect.Effect<void>) | undefined;
    } = {},
) {
    const append = (root: string, separator: string, name: string) => (root.endsWith(separator) ? `${root}${name}` : `${root}${separator}${name}`);
    const input = from.paths ?? posix;
    const output = to.paths ?? posix;
    const isSameFileSystem = from.fs === to.fs;
    const parallelism = concurrency >= 1 ? Math.floor(concurrency) : 1;
    const permits = Semaphore.makeUnsafe(parallelism);
    const rules = PathFilter.fromInput(filter);
    const read = followSymlinks ? from.fs.stat : from.fs.lstat;
    const refuse = (description: string) => PlatformError.badArgument({ module: 'FileSystem', method: 'copy', description });
    const contains = (root: string, path: string) => {
        const relative = output.relative(root, path);
        return !output.isAbsolute(relative) && relative.split(output.sep, 1)[0] !== '..';
    };
    const resolve = (path: string): Effect.Effect<string, PlatformError.PlatformError> => to.fs.realPath(path).pipe(Effect.catchReason('PlatformError', 'NotFound', (_reason, error) => (output.dirname(path) === path ? error : entry(path))));
    const entry = (path: string) => Effect.map(resolve(output.dirname(path)), (directory) => output.join(directory, output.basename(path)));
    const inspect = (path: string) =>
        to.fs.lstat(path).pipe(
            Effect.map(Struct.get('type')),
            Effect.catchReason('PlatformError', 'NotFound', () => Effect.undefined),
        );
    const stage = Effect.fnUntraced(function* (source: string, target: string, link: string | undefined) {
        const destination = yield* entry(target);
        const follow = Effect.fnUntraced(function* (path: string, cwd?: string, seen: readonly string[] = []): Effect.fn.Return<string | undefined, PlatformError.PlatformError> {
            const { root, dir, base } = output.parse(path);
            const origin = root === '' ? cwd : root;
            const parent = dir === root ? (origin ?? (yield* to.fs.realPath('.'))) : yield* follow(dir, cwd, seen);
            const name = parent === undefined ? undefined : output.join(parent, base);
            yield* name === destination ? refuse(`cannot replace the target of ${source}`) : Effect.void;
            const type = name === undefined || seen.includes(name) ? undefined : yield* inspect(name);
            const folder = type === 'Directory' ? name : undefined;
            return type === 'SymbolicLink' && name !== undefined ? yield* follow(yield* to.fs.readLink(name), output.dirname(name), [...seen, name]) : folder;
        });
        const directory = isSameFileSystem ? yield* follow(input.dirname(source)) : undefined;
        yield* directory !== undefined && link !== undefined ? follow(link, directory) : Effect.void;
        return output.join(yield* to.fs.makeTempDirectoryScoped({ directory: output.dirname(destination) }), output.basename(destination));
    });

    const walk = Effect.fnUntraced(function* (source: string, target: string, path: string, ancestors: readonly (readonly [string, string])[], parent: Effect.Effect<unknown, PlatformError.PlatformError>): Effect.fn.Return<boolean, PlatformError.PlatformError> {
        const info = yield* permits.withPermit(read(source));
        const selected = path === '' || !PathFilter.excludes(rules, path, { directory: info.type === 'Directory' });
        const prepare = Effect.andThen(parent, () => inspect(target)).pipe(
            Effect.filterOrFail(
                (found) => existing !== 'refuse' || found === undefined,
                () => PlatformError.systemError({ _tag: 'AlreadyExists', module: 'FileSystem', method: 'copy', pathOrDescriptor: target }),
            ),
        );
        const preserve = Effect.suspend(() => (preserveTimestamps && Option.isSome(info.atime) && Option.isSome(info.mtime) ? to.fs.utimes(target, info.atime.value, info.mtime.value) : Effect.void));

        const write = Effect.fnUntraced(function* (found: FileSystem.File.Type | undefined) {
            yield* info.type === 'File' || info.type === 'SymbolicLink' ? Effect.void : refuse(`cannot copy ${info.type}: ${source}`);
            yield* found === undefined || found === 'File' || found === 'SymbolicLink' ? Effect.void : refuse(`cannot replace ${found}: ${target}`);
            const link = info.type === 'SymbolicLink' ? yield* from.fs.readLink(source) : undefined;
            const replace = found !== undefined && (link !== undefined || found === 'SymbolicLink');
            const file = replace ? yield* stage(source, target, link) : target;
            const stream = Effect.gen(function* () {
                const content = from.fs.stream(source);
                const sink = to.fs.sink(file, { mode: info.mode === 0 ? undefined : info.mode & 0o777 });
                return onFile === undefined
                    ? yield* Effect.as(Stream.run(content, sink), info)
                    : {
                          ...info,
                          size: yield* Stream.runFold(
                              Stream.tapSink(content, sink),
                              () => ByteSize.zero,
                              (total, { length }) => ByteSize.sum(total, ByteSize.bytes(length)),
                          ),
                      };
            });
            const copy = isSameFileSystem ? Effect.as(from.fs.copyFile(source, file), info) : stream;
            const written = yield* link === undefined ? copy : Effect.as(to.fs.symlink(link, file), info);
            yield* replace ? to.fs.rename(file, target) : Effect.void;
            yield* info.type === 'File' ? Effect.andThen(preserve, () => onFile?.(path, written) ?? Effect.void) : Effect.void;
            return true;
        }, Effect.scoped);

        const descend = Effect.gen(function* () {
            const [key, directory] = yield* Effect.all([from.fs.realPath(source), isSameFileSystem ? resolve(target) : Effect.succeed(target)], { concurrency: 'unbounded' });
            yield* ancestors.some(([ancestor]) => ancestor === key) ? refuse(`symbolic link cycle at ${source}`) : Effect.void;
            const next = [...ancestors, [key, directory] as const];
            const mode = info.mode === 0 ? 0o755 : info.mode & 0o777;
            const create = yield* Effect.cached(
                Effect.gen(function* () {
                    yield* isSameFileSystem && next.some(([ancestor, folder]) => contains(ancestor, directory) || contains(folder, key)) ? refuse(`overlapping directories: ${source} and ${target}`) : Effect.void;
                    const found = yield* prepare;
                    yield* found === 'Directory' ? Effect.void : to.fs.makeDirectory(target, { recursive: true, mode: mode | 0o700 });
                    return found === undefined;
                }),
            );
            yield* selected ? create : Effect.void;
            const children = yield* permits.withPermit(from.fs.readDirectoryEntries(source));
            const written = yield* Effect.forEach(
                children,
                ({ name, type }) => {
                    const inner = posix.join(path, name);
                    const leaf = type === 'File' || (type === 'SymbolicLink' && !followSymlinks);
                    const rule = PathFilter.match(rules, inner, { directory: !leaf });
                    const skip = leaf ? PathFilter.excludes(rules, inner) : rule._tag === 'Exclude' && rule.rule.subtree === 'barrier';
                    return skip ? Effect.succeed(false) : walk(append(source, input.sep, name), append(target, output.sep, name), inner, next, create);
                },
                { concurrency: parallelism },
            );
            const copied = selected || written.includes(true);
            yield* copied && (yield* create) && mode !== 0o755 ? to.fs.chmod(target, mode) : Effect.void;
            yield* copied ? preserve : Effect.void;
            return copied;
        });
        const leaf = selected ? permits.withPermit(Effect.flatMap(prepare, (found) => (existing === 'keep' && found !== undefined ? Effect.succeed(false) : write(found)))) : Effect.succeed(false);
        return yield* info.type === 'Directory' ? descend : leaf;
    });
    const isSelfCopy = isSameFileSystem && existing !== 'refuse' && (yield* Effect.zipWith(entry(from.path), entry(to.path), Equivalence.String, { concurrent: true }));
    yield* isSelfCopy ? Effect.asVoid(from.fs.lstat(from.path)) : walk(from.path, to.path, '', [], Effect.void);
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { transfer };
