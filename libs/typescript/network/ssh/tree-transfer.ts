import { Effect, type FileSystem, HashSet, Match, Option } from 'effect';
import { SftpWire } from '#/sftp-wire';

// --- [TYPES] ---------------------------------------------------------------------------

interface TransferEndpoint<E> {
    readonly stat: (path: string) => Effect.Effect<FileSystem.File.Info, E>;
    readonly lstatOpt: (path: string) => Effect.Effect<Option.Option<FileSystem.File.Info>, E>;
    readonly readLink: (path: string) => Effect.Effect<string, E>;
    readonly remove: (path: string) => Effect.Effect<void, E>;
    readonly symlink: (target: string, linkPath: string) => Effect.Effect<void, E>;
    readonly mkdir: (path: string, mode: number) => Effect.Effect<void, E>;
    readonly readdir: (path: string) => Effect.Effect<readonly string[], E>;
    readonly join: (dir: string, name: string) => string;
    readonly setMode: (path: string, mode: number) => Effect.Effect<void, E>;
    readonly directoryKey?: ((from: string, info: FileSystem.File.Info) => Effect.Effect<Option.Option<string>, E>) | undefined;
}

interface TransferOps<E> {
    readonly source: TransferEndpoint<E>;
    readonly dest: TransferEndpoint<E>;
    readonly overwrite: boolean;
    readonly copyFile: (from: string, to: string, mode: number) => Effect.Effect<void, E>;
    readonly onUnsupported: (from: string, type: FileSystem.File.Type) => Effect.Effect<never, E>;
    readonly onExists?: ((to: string) => Effect.Effect<never, E>) | undefined;
    readonly onCycle?: ((from: string) => Effect.Effect<never, E>) | undefined;
    readonly afterNode?: ((to: string, info: FileSystem.File.Info) => Effect.Effect<void, E>) | undefined;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const transferDirectory = Effect.fnUntraced(function* <E>(ops: TransferOps<E>, from: string, to: string, info: FileSystem.File.Info, ancestors: HashSet.HashSet<string>): Effect.fn.Return<void, E> {
    const key = ops.source.directoryKey === undefined ? Option.none<string>() : yield* ops.source.directoryKey(from, info);
    yield* Option.exists(key, (value) => HashSet.has(ancestors, value)) && ops.onCycle !== undefined ? ops.onCycle(from) : Effect.void;
    const nextAncestors = Option.match(key, { onNone: () => ancestors, onSome: (value) => HashSet.add(ancestors, value) });
    const finalMode = SftpWire.effectiveMode(info.mode, 0o755);
    yield* ops.dest.mkdir(to, finalMode | 0o700);
    const entries = yield* ops.source.readdir(from);
    yield* Effect.forEach(entries, (entry) => walk(ops, ops.source.join(from, entry), ops.dest.join(to, entry), nextAncestors), { concurrency: 'unbounded', discard: true });
    yield* ops.dest.setMode(to, finalMode).pipe(Effect.when(Effect.succeed((finalMode & 0o700) !== 0o700)));
    yield* ops.afterNode === undefined ? Effect.void : ops.afterNode(to, info);
});

const transferFile = Effect.fnUntraced(function* <E>(ops: TransferOps<E>, from: string, to: string, info: FileSystem.File.Info, existingDest: Option.Option<FileSystem.File.Info>): Effect.fn.Return<void, E> {
    yield* ops.dest.remove(to).pipe(Effect.when(Effect.succeed(ops.overwrite && Option.exists(existingDest, ({ type }) => type === 'SymbolicLink'))));
    yield* ops.copyFile(from, to, SftpWire.effectiveMode(info.mode, 0o644));
    yield* ops.afterNode === undefined ? Effect.void : ops.afterNode(to, info);
});

const transferSymlink = Effect.fnUntraced(function* <E>(ops: TransferOps<E>, from: string, to: string, existingDest: Option.Option<FileSystem.File.Info>): Effect.fn.Return<void, E> {
    const target = yield* ops.source.readLink(from);
    yield* ops.dest.remove(to).pipe(Effect.when(Effect.succeed(ops.overwrite && Option.isSome(existingDest))));
    yield* ops.dest.symlink(target, to);
});

const walk = Effect.fnUntraced(function* <E>(ops: TransferOps<E>, from: string, to: string, ancestors: HashSet.HashSet<string>, initialInfo?: FileSystem.File.Info): Effect.fn.Return<void, E> {
    const info = initialInfo ?? (yield* ops.source.stat(from));
    const existingDest = yield* ops.dest.lstatOpt(to);
    yield* !ops.overwrite && Option.isSome(existingDest) && ops.onExists !== undefined ? ops.onExists(to) : Effect.void;
    return yield* Match.value(info.type).pipe(
        Match.when('SymbolicLink', () => transferSymlink(ops, from, to, existingDest)),
        Match.when('Directory', () => transferDirectory(ops, from, to, info, ancestors)),
        Match.when('File', () => transferFile(ops, from, to, info, existingDest)),
        Match.orElse((type) => ops.onUnsupported(from, type)),
    );
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const TreeTransfer = {
    transfer: <E>(ops: TransferOps<E>, from: string, to: string, initialInfo?: FileSystem.File.Info): Effect.Effect<void, E> => walk(ops, from, to, HashSet.empty(), initialInfo),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { TreeTransfer };
