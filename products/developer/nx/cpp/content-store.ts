import { availableParallelism, homedir } from 'node:os';
import { basename, extname, join, resolve } from 'node:path';
import process from 'node:process';
import { FileLock, hashFile, hashObject } from '@nx/devkit/internal';
import { NxRuntime } from '@rasm/nx/runtime';
import { NxWorkspace } from '@rasm/nx/workspace';
import { Array, Clock, Effect, FileSystem, Number, Option, Order, Predicate, Record, Schedule, Schema, Struct } from 'effect';

// --- [VALUES] --------------------------------------------------------------------------

const PLACES = Number.max(1, Math.floor(availableParallelism() / 2));
const VERSIONS = 6;

// --- [TYPES] ---------------------------------------------------------------------------

const Held = Schema.fromJsonString(Schema.Struct({ files: Schema.Record(Schema.String, Schema.String), text: Schema.String, failed: Schema.Boolean }));

// --- [OPERATIONS] ----------------------------------------------------------------------

const ContentStore = Object.assign(
    Effect.fnUntraced(function* (root: string) {
        const fs = yield* FileSystem.FileSystem;
        const store = join(process.env['XDG_CACHE_HOME'] ?? join(homedir(), '.cache'), 'nx-cpp');
        const hashes = new Map<string, string | null>();
        yield* fs.makeDirectory(join(store, 'places'), { recursive: true });
        const scratch = yield* fs.makeTempDirectoryScoped({ directory: store });

        const free = Effect.sync(() => Array.makeBy(PLACES, (index) => new FileLock(join(store, 'places', `${index}`))).find((lock) => lock.tryLock()));
        const taken = Effect.scoped(Effect.andThen(NxRuntime.lock(join(store, 'places', 'line')), Effect.repeat(free, { until: Predicate.isNotUndefined, schedule: Schedule.spaced('50 millis') })));
        const seat = <A, E, R>(work: Effect.Effect<A, E, R>) =>
            Effect.scoped(
                Effect.andThen(
                    Effect.acquireRelease(taken, (lock) => Effect.sync(() => lock?.unlock()), { interruptible: true }),
                    work,
                ),
            );

        const recall = Effect.fnUntraced(function* (folder: string) {
            const records = (yield* NxWorkspace.listOptional(folder)).filter((name) => extname(name) === '.json');
            const held = yield* Effect.forEach(records, (name) => Effect.option(Effect.map(NxWorkspace.decodeFile(Held, name, { root: folder }), (record) => ({ ...record, at: join(folder, basename(name, '.json')), reused: true }))));
            const found = Array.findFirst(Array.getSomes(held), ({ files }) => Record.every(files, (hash, file) => hashes.getOrInsertComputed(file, (path) => hashFile(resolve(root, path))) === hash));
            const now = yield* Clock.currentTimeMillis;
            yield* Effect.forEach(Option.toArray(found), ({ at }) => fs.utimes(`${at}.json`, now / 1000, now / 1000), { discard: true });
            return found;
        });
        const settled = (files: readonly string[], started: number) =>
            Effect.forEach(files, (file) =>
                Effect.option(fs.stat(resolve(root, file))).pipe(
                    Effect.map(Option.flatMap(Struct.get('mtime'))),
                    Effect.map(Option.filter((written) => written.getTime() < started)),
                    Effect.map(Option.flatMap(() => Option.fromNullishOr(hashFile(resolve(root, file))))),
                    Effect.map(Option.map((hash) => [file, hash] as const)),
                ),
            ).pipe(Effect.map(Option.all));
        const evict = Effect.fnUntraced(function* (folder: string) {
            const records = (yield* NxWorkspace.listOptional(folder)).filter((name) => extname(name) === '.json');
            const dated = yield* Effect.forEach(records, (name) => Effect.map(Effect.option(fs.stat(join(folder, name))), (info) => ({ at: join(folder, basename(name, '.json')), used: Option.match(Option.flatMap(info, Struct.get('mtime')), { onNone: () => 0, onSome: (at) => at.getTime() }) })));
            const old = dated.toSorted(Order.mapInput(Order.flip(Order.Number), Struct.get('used'))).slice(VERSIONS);
            yield* Effect.forEach(old, ({ at }) => Effect.andThen(fs.remove(`${at}.json`, { force: true }), fs.remove(at, { recursive: true, force: true })), { discard: true });
        });

        return {
            seat,
            remember: Effect.fnUntraced(function* <E, R>(key: string, make: (output: string) => Effect.Effect<{ readonly started: number; readonly files: Option.Option<readonly string[]>; readonly text: string; readonly failed: boolean }, E, R>) {
                const folder = join(store, key.slice(0, 2), key);
                const produce = Effect.gen(function* () {
                    const output = join(scratch, key);
                    const { files, started, ...made } = yield* make(output);
                    const read = yield* files.pipe(
                        Option.map((paths) => settled(paths, started)),
                        Effect.transposeOption,
                        Effect.map(Option.flatten),
                    );
                    const kept = { ...made, files: Record.fromEntries(Option.getOrElse(read, () => Option.getOrElse(files, () => []).map((file) => [file, ''] as const))) };
                    const at = Option.isNone(read) ? output : join(folder, hashObject(kept.files));
                    const keep = Effect.gen(function* () {
                        yield* fs.writeFileString(`${output}.json`, yield* Schema.encodeEffect(Held)(kept));
                        yield* (yield* fs.exists(output)) ? Effect.andThen(fs.remove(at, { recursive: true, force: true }), fs.rename(output, at)) : Effect.void;
                        yield* fs.rename(`${output}.json`, `${at}.json`);
                        yield* evict(folder);
                    });
                    yield* Option.isNone(read) ? Effect.void : keep;
                    return { ...kept, at, reused: false };
                });
                const otherwise = <E2, R2>(miss: Effect.Effect<Effect.Success<typeof produce>, E2, R2>) => Effect.flatMap(recall(folder), Option.match({ onNone: () => miss, onSome: Effect.succeed }));
                return yield* NxRuntime.lock(join(folder, 'lock')).pipe(Effect.andThen(otherwise(produce)), Effect.scoped, otherwise);
            }),
        };
    }),
    { places: PLACES },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { ContentStore };
