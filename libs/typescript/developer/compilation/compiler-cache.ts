import { basename, dirname, extname, join, resolve } from 'node:path';
import { FileLock, hashFile, hashObject } from '@nx/devkit/internal';
import { NxRuntime } from '@rasm/nx/runtime';
import { NxWorkspace } from '@rasm/nx/workspace';
import { Array, Clock, Effect, FileSystem, Hash, Number, Option, Order, Predicate, Record, Schedule, Schema, Struct } from 'effect';
import { UserDirectories } from 'effect/persistence';

// --- [VALUES] --------------------------------------------------------------------------

const CONCURRENCY = Number.max(1, Math.floor(NxWorkspace.availableCpus() / 2));
const LOCK_STRIPES = 64;
const RECENT_FIRST = Order.flip(Option.makeOrder(Order.Date));

// --- [TYPES] ---------------------------------------------------------------------------

const Held = Schema.fromJsonString(Schema.Struct({ files: Schema.Record(Schema.String, Schema.String), text: Schema.String, failed: Schema.Boolean, blob: Schema.optionalKey(Schema.String) }));

// --- [OPERATIONS] ----------------------------------------------------------------------

const stripeOf = (key: string) => `${Math.abs(Hash.string(key)) % LOCK_STRIPES}`;
const isRecord = (name: string) => extname(name) === '.json' && !basename(name, '.json').includes('.');
const encodeHeld = Schema.encodeEffect(Held);

const CompilerCache = Object.assign(
    Effect.fnUntraced(function* (root: string, sharedPermits?: string) {
        const fs = yield* FileSystem.FileSystem;
        const store = yield* UserDirectories.make().cache('compilation');
        const permits = sharedPermits ?? join(store, 'permits');
        const locks = join(store, 'locks');
        const blobLocks = join(store, 'blob-locks');
        const blobs = join(store, 'blobs');
        yield* Effect.forEach([permits, locks, blobLocks, blobs], (dir) => fs.makeDirectory(dir, { recursive: true }), { discard: true });
        const scratch = yield* fs.makeTempDirectoryScoped({ directory: store });

        const free = Effect.sync(() => Array.makeBy(CONCURRENCY, (index) => new FileLock(join(permits, `${index}`))).find((lock) => lock.tryLock()));
        const taken = Effect.scoped(Effect.andThen(NxRuntime.lock(join(permits, 'line')), Effect.repeat(free, { until: Predicate.isNotUndefined, schedule: Schedule.spaced('50 millis') })));
        const permit = <A, E, R>(work: Effect.Effect<A, E, R>) =>
            Effect.scoped(
                Effect.andThen(
                    Effect.acquireRelease(taken, (lock) => Effect.sync(() => lock?.unlock()), { interruptible: true }),
                    work,
                ),
            );

        const releaseBlob = Effect.fnUntraced(function* (at: string) {
            const meta = yield* Effect.option(NxWorkspace.decodeFile(Held, `${at}.json`));
            const blob = Option.flatMapNullishOr(meta, Struct.get('blob'));
            yield* Option.match(blob, {
                onNone: () => Effect.void,
                onSome: (digest) => {
                    const blobPath = join(blobs, digest);
                    return NxRuntime.lock(join(blobLocks, stripeOf(digest))).pipe(
                        Effect.andThen(
                            fs.remove(at, { force: true }).pipe(
                                Effect.andThen(fs.stat(blobPath)),
                                Effect.flatMap(({ nlink }) => (Option.exists(nlink, (count) => count <= 1n) ? fs.remove(blobPath, { force: true }) : Effect.void)),
                                Effect.ignore,
                            ),
                        ),
                        Effect.scoped,
                    );
                },
            });
        });
        const recall = Effect.fnUntraced(function* (folder: string) {
            const hashes = new Map<string, string | null>();
            const records = (yield* NxWorkspace.listOptional(folder)).filter(isRecord);
            const found = yield* Effect.findFirstFilter(records, (name) =>
                NxWorkspace.decodeFile(Held, name, { root: folder }).pipe(
                    Effect.filterOrFail(({ files }) => Record.every(files, (hash, file) => hashes.getOrInsertComputed(file, (path) => hashFile(resolve(root, path))) === hash)),
                    Effect.map((record) => ({ ...record, at: join(folder, basename(name, '.json')), reused: true })),
                    Effect.result,
                ),
            );
            const now = (yield* Clock.currentTimeMillis) / 1000;
            yield* records.length > 1 ? Effect.forEach(Option.toArray(found), ({ at }) => fs.utimes(`${at}.json`, now, now), { discard: true }) : Effect.void;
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
        const evict = Effect.fnUntraced(function* (folder: string, kept: string) {
            const entries = yield* NxWorkspace.listOptional(folder);
            const previous = entries.filter((name) => isRecord(name) && join(folder, name) !== `${kept}.json`);
            const records = yield* Effect.forEach(previous, (name) => Effect.map(fs.stat(join(folder, name)), ({ mtime, nlink }) => ({ name, mtime, nlink })));
            const unpinned = records.filter(({ nlink }) => !Option.exists(nlink, (count) => count > 1n));
            yield* Effect.forEach(
                Array.sortWith(unpinned, Struct.get('mtime'), RECENT_FIRST).slice(1),
                Effect.fnUntraced(function* ({ name }) {
                    const id = basename(name, '.json');
                    const at = join(folder, id);
                    yield* releaseBlob(at);
                    yield* Effect.forEach([at, ...entries.filter((entry) => entry.startsWith(`${id}.`)).map((entry) => join(folder, entry))], (target) => fs.remove(target, { recursive: true, force: true }), { discard: true });
                }),
                { discard: true },
            );
        });
        const storeOutput = Effect.fnUntraced(function* (output: string, at: string) {
            const info = yield* fs.stat(output);
            return yield* info.type === 'File'
                ? Effect.gen(function* () {
                      const digest = yield* Effect.fromNullishOr(hashFile(output)).pipe(Effect.orDie);
                      const blobPath = join(blobs, digest);
                      yield* NxRuntime.lock(join(blobLocks, stripeOf(digest))).pipe(
                          Effect.andThen(
                              Effect.gen(function* () {
                                  yield* Effect.when(
                                      fs.rename(output, blobPath),
                                      Effect.map(fs.exists(blobPath), (exists) => !exists),
                                  );
                                  yield* fs.remove(at, { recursive: true, force: true });
                                  yield* fs.link(blobPath, at);
                                  yield* fs.remove(output, { force: true });
                              }),
                          ),
                          Effect.scoped,
                      );
                      return Option.some(digest);
                  })
                : fs.remove(at, { recursive: true, force: true }).pipe(Effect.andThen(fs.rename(output, at)), Effect.as(Option.none<string>()));
        });
        const sidecar = Effect.fnUntraced(function* <E, R>(at: string, name: string, make: () => Effect.Effect<{ readonly text: string; readonly failed: boolean }, E, R>) {
            const file = `${at}.${name}.json`;
            const cached = yield* Effect.option(NxWorkspace.decodeFile(Held, file));
            return yield* Option.match(cached, {
                onSome: Effect.succeed,
                onNone: Effect.fnUntraced(function* () {
                    const made = yield* make();
                    const record = { ...made, files: {} };
                    yield* !made.failed && (yield* fs.exists(`${at}.json`))
                        ? Effect.gen(function* () {
                              const staged = yield* fs.makeTempFileScoped({ directory: scratch });
                              yield* fs.writeFileString(staged, yield* encodeHeld(record));
                              yield* fs.rename(staged, file).pipe(Effect.catchReason('PlatformError', 'NotFound', () => Effect.void));
                          }).pipe(Effect.scoped)
                        : Effect.void;
                    return record;
                }),
            });
        });

        return {
            permit,
            sidecar,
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
                        yield* fs.makeDirectory(folder, { recursive: true });
                        const blob = (yield* fs.exists(output)) ? yield* storeOutput(output, at) : Option.none<string>();
                        yield* fs.writeFileString(`${output}.json`, yield* encodeHeld({ ...kept, ...Record.getSomes({ blob }) }));
                        yield* fs.rename(`${output}.json`, `${at}.json`);
                        yield* evict(folder, at);
                    });
                    yield* Option.isNone(read) ? Effect.void : keep;
                    return { ...kept, at, reused: false };
                });
                const load = Effect.flatMap(recall(folder), Option.match({ onNone: () => produce, onSome: Effect.succeed }));
                return yield* NxRuntime.lock(join(locks, stripeOf(key))).pipe(
                    Effect.andThen(load),
                    Effect.tap(({ at }) => (dirname(at) === folder ? fs.link(`${at}.json`, join(scratch, `${key}.${basename(at)}.json`)).pipe(Effect.catchReason('PlatformError', 'AlreadyExists', () => Effect.void)) : Effect.void)),
                    Effect.scoped,
                );
            }),
        };
    }),
    { concurrency: CONCURRENCY },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { CompilerCache };
