import { basename, dirname, extname, join, resolve } from 'node:path';
import { FileLock, hashFile, hashObject } from '@nx/devkit/internal';
import { NxRuntime } from '@rasm/nx/runtime';
import { NxWorkspace } from '@rasm/nx/workspace';
import { Array, Clock, Effect, FileSystem, Hash, Number, Option, Order, Predicate, Record, Ref, Schedule, Schema, Scope, Struct } from 'effect';
import { UserDirectories } from 'effect/persistence';

// --- [VALUES] --------------------------------------------------------------------------

const LOCK_STRIPES = 64;
const RECENT_FIRST = Order.flip(Option.makeOrder(Order.Date));

// --- [TYPES] ---------------------------------------------------------------------------

const CacheEntry = Schema.fromJsonString(Schema.Struct({ files: Schema.Record(Schema.String, Schema.String), text: Schema.String, failed: Schema.Boolean, blob: Schema.optionalKey(Schema.NullOr(Schema.String)) }));

// --- [OPERATIONS] ----------------------------------------------------------------------

const locked = <A, E, R>(folder: string, key: string, work: Effect.Effect<A, E, R>) => Effect.scoped(Effect.andThen(NxRuntime.lock(join(folder, `${Math.abs(Hash.string(key)) % LOCK_STRIPES}`)), work));
const isRecord = (name: string) => extname(name) === '.json' && !basename(name, '.json').includes('.');
const encodeEntry = Schema.encodeEffect(CacheEntry);

const CompilerCache = Effect.fnUntraced(function* (root: string, sharedPlaces?: string) {
    const fs = yield* FileSystem.FileSystem;
    const store = yield* UserDirectories.make().cache('compilation');
    const capacity = Number.max(1, Math.floor(NxWorkspace.availableCpus() / 2));
    const places = sharedPlaces ?? join(store, 'permits');
    const locks = join(store, 'locks');
    const blobLocks = join(store, 'blob-locks');
    const blobs = join(store, 'blobs');
    yield* Effect.forEach([places, locks, blobLocks, blobs], (dir) => fs.makeDirectory(dir, { recursive: true }), { discard: true });
    const scratch = yield* fs.makeTempDirectoryScoped({ directory: store });
    const temporary = Effect.map(Ref.getAndUpdate(Ref.makeUnsafe(0), Number.increment), (index) => join(scratch, `${index}`));

    const idle = yield* Ref.make<readonly FileLock[]>(Array.makeBy(capacity, (index) => new FileLock(join(places, `${index}`))));
    const available = Ref.modify(idle, (permits) => {
        const permit = permits.find((lock) => lock.tryLock());
        return [permit, permits.filter((lock) => lock !== permit)] as const;
    }).pipe(
        Effect.tap((permit) =>
            permit === undefined
                ? Effect.void
                : Effect.addFinalizer(() =>
                      Effect.andThen(
                          Effect.sync(() => permit.unlock()),
                          Ref.update(idle, Array.append(permit)),
                      ),
                  ),
        ),
        Effect.uninterruptible,
    );
    const acquire = Effect.scopedWith((line) => Effect.andThen(Scope.provide(NxRuntime.lock(join(places, 'line')), line), Effect.repeat(available, { until: Predicate.isNotUndefined, schedule: Schedule.spaced('50 millis') })));
    const withPermit = <A, E, R>(work: Effect.Effect<A, E, R>) => Effect.scoped(Effect.andThen(acquire, work));

    const releaseBlob = Effect.fnUntraced(function* (at: string) {
        const meta = yield* Effect.option(NxWorkspace.decodeFile(CacheEntry, `${at}.json`));
        const blob = Option.flatMapNullishOr(meta, Struct.get('blob'));
        yield* Option.match(blob, {
            onNone: () => Effect.void,
            onSome: (digest) => {
                const blobPath = join(blobs, digest);
                return locked(
                    blobLocks,
                    digest,
                    fs.remove(at, { force: true }).pipe(
                        Effect.andThen(fs.stat(blobPath)),
                        Effect.flatMap(({ nlink }) => (Option.exists(nlink, (count) => count <= 1n) ? fs.remove(blobPath, { force: true }) : Effect.void)),
                        Effect.ignore,
                    ),
                );
            },
        });
    });
    const lookup = Effect.fnUntraced(function* (folder: string) {
        const hashes = new Map<string, string | null>();
        const records = (yield* NxWorkspace.listOptional(folder)).filter(isRecord);
        const found = yield* Effect.findFirstFilter(records, (name) => {
            const at = join(folder, basename(name, '.json'));
            return NxWorkspace.decodeFile(CacheEntry, name, { root: folder }).pipe(
                Effect.filterOrFail(({ files }) => Record.every(files, (hash, file) => hashes.getOrInsertComputed(file, (path) => hashFile(resolve(root, path))) === hash)),
                Effect.filterOrFail(({ blob }) => typeof blob !== 'string' || hashFile(at) === blob),
                Effect.tap(({ blob }) => (blob === null ? fs.stat(at).pipe(Effect.filterOrFail(({ type }) => type === 'Directory')) : Effect.void)),
                Effect.map((record) => ({ ...record, at, reused: true })),
                Effect.result,
            );
        });
        const now = (yield* Clock.currentTimeMillis) / 1000;
        yield* records.length > 1 ? Effect.forEach(Option.toArray(found), ({ at }) => fs.utimes(`${at}.json`, now, now), { discard: true }) : Effect.void;
        return found;
    });
    const digests = Effect.fnUntraced(function* (files: Option.Option<readonly string[]>, started: number, ended: number, generated?: Predicate.Predicate<string>) {
        const pairs = yield* Effect.forEach(
            yield* Effect.fromOption(files),
            Effect.fnUntraced(function* (file) {
                const path = resolve(root, file);
                const digest = yield* Effect.fromNullishOr(hashFile(path));
                const { mtime, birthtime } = yield* fs.stat(path);
                const written = (yield* Effect.fromOption(mtime)).getTime();
                const fresh = written <= ended && Option.exists(birthtime, (created) => created.getTime() >= started) && generated?.(yield* fs.realPath(path)) === true;
                return yield* Effect.fromNullishOr(written < started || fresh ? ([file, digest] as const) : undefined);
            }),
        );
        return Record.fromEntries(pairs);
    }, Effect.option);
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
        const digest = (yield* fs.stat(output)).type === 'File' ? yield* Effect.fromNullishOr(hashFile(output)).pipe(Effect.orDie) : null;
        yield* digest === null
            ? fs.remove(at, { recursive: true, force: true })
            : locked(
                  blobLocks,
                  digest,
                  Effect.gen(function* () {
                      const blob = join(blobs, digest);
                      yield* hashFile(blob) === digest ? fs.remove(output) : fs.rename(output, blob);
                      yield* fs.link(blob, output);
                  }),
              );
        yield* fs.rename(output, at);
        return { blob: digest };
    });
    const publish = Effect.fnUntraced(function* (file: string, entry: typeof CacheEntry.Type) {
        const staged = yield* temporary;
        yield* fs.writeFileString(staged, yield* encodeEntry(entry));
        yield* fs.rename(staged, file);
    });
    const sidecar = <E, R>(at: string, name: string, work: Effect.Effect<{ readonly text: string; readonly failed: boolean }, E, R>) => {
        const file = `${at}.${name}.json`;
        const inspect = withPermit(work);
        const save = inspect.pipe(Effect.tap((report) => (report.failed ? Effect.void : publish(file, { ...report, files: {} }))));
        return dirname(at) === scratch ? inspect : locked(locks, file, NxWorkspace.decodeFile(CacheEntry, file).pipe(Effect.catch(() => save)));
    };

    return {
        capacity,
        withPermit,
        sidecar,
        getOrCompute: <E, R>(key: string, make: (output: string) => Effect.Effect<{ readonly files: Option.Option<readonly string[]>; readonly text: string; readonly failed: boolean }, E, R>, generated?: Predicate.Predicate<string>) => {
            const folder = join(store, key.slice(0, 2), key);
            const produce = Effect.gen(function* () {
                const output = yield* temporary;
                const [started, { files, ...made }, ended] = yield* withPermit(Effect.all([Clock.currentTimeMillis, make(output), Clock.currentTimeMillis]));
                const read = yield* digests(files, started, ended, generated);
                const kept = {
                    ...made,
                    files: Option.getOrElse(read, () =>
                        Struct.Record(
                            Option.getOrElse(files, () => []),
                            '',
                        ),
                    ),
                };
                const at = Option.isNone(read) ? output : join(folder, hashObject(kept.files));
                const keep = Effect.gen(function* () {
                    yield* fs.makeDirectory(folder, { recursive: true });
                    const artifact = (yield* fs.exists(output)) ? yield* storeOutput(output, at) : {};
                    yield* publish(`${at}.json`, { ...kept, ...artifact });
                    yield* evict(folder, at);
                });
                yield* Option.isNone(read) ? Effect.void : keep;
                return { ...kept, at, reused: false };
            });
            const load = Effect.flatMap(lookup(folder), Option.match({ onNone: () => produce, onSome: Effect.succeed })).pipe(
                Effect.tap(({ at }) => (dirname(at) === folder ? fs.link(`${at}.json`, join(scratch, `${key}.${basename(at)}.json`)).pipe(Effect.catchReason('PlatformError', 'AlreadyExists', () => Effect.void)) : Effect.void)),
            );
            return locked(locks, key, load);
        },
    };
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { CompilerCache };
