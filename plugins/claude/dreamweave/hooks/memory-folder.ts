import { Engine } from '@rasm/claude-mods/session/engine';
import { Array, Cause, Context, Effect, FileSystem, flow, Layer, Option, Path, Record, Ref, String } from 'effect';

// --- [VALUES] --------------------------------------------------------------------------

const INDEX = 'MEMORY.md';

// --- [TYPES] ---------------------------------------------------------------------------

class MemoryFolder extends Context.Service<MemoryFolder>()('@rasm/dreamweave/hooks/memory-folder/MemoryFolder', {
    make: Effect.gen(function* () {
        const [engine, fs, path, knownFolder] = yield* Effect.all([Engine, FileSystem.FileSystem, Path.Path, Ref.make(Option.none<string>())]);
        yield* engine.session.onEnd(() => Ref.set(knownFolder, Option.none()));
        const realPath = (target: string): Effect.Effect<string> =>
            fs.realPath(target).pipe(
                Effect.catchReason('PlatformError', 'NotFound', () => Effect.map(fs.realPath(path.dirname(target)), (parent) => path.join(parent, path.basename(target)))),
                Effect.orElseSucceed(() => path.resolve(target)),
            );
        const locate = Effect.fnUntraced(function* (configured: Option.Option<string>) {
            const [{ context }, { transcriptPath }] = yield* Effect.all([engine.session.usage({ breakdown: 'summary' }), engine.session.info()]);
            const index = Array.findFirst(context.breakdown?.memoryFiles ?? [], (file) => file.type === 'AutoMem' && path.basename(file.path) === INDEX);
            const session = Option.map(Option.liftPredicate(transcriptPath, String.isNonEmpty), (transcript) => path.join(path.dirname(transcript), 'memory'));
            const candidate = Option.firstSomeOf([Option.map(index, (file) => path.dirname(file.path)), configured, session]);
            return yield* candidate.pipe(
                Option.map(realPath),
                Effect.transposeOption,
                Effect.tap((folder) => Ref.set(knownFolder, folder)),
            );
        });
        const current = Effect.gen(function* () {
            const [{ isEnabled, directory }, cachedFolder] = yield* Effect.all([engine.autoMemory, Ref.get(knownFolder)]);
            const folder = Option.isSome(cachedFolder) ? Effect.succeed(cachedFolder) : locate(directory);
            return yield* isEnabled ? folder : Effect.succeedNone;
        }).pipe(
            Effect.tapError((error) => Effect.logWarning('memory directory unresolved', Cause.fail(error))),
            Effect.orElseSucceed(Option.none<string>),
        );
        const files = Effect.fnUntraced(function* (folder: string) {
            const entries = yield* Effect.catchReason(engine.fs.list(folder), 'PlatformError', 'NotFound', () => Effect.succeed([]));
            const targets = yield* Effect.forEach(
                entries.filter(({ name, kind }) => name.endsWith('.md') && !name.startsWith('.') && kind !== 'dir'),
                ({ name, isLink, kind, size, mtimeMs }) => {
                    const fullPath = path.join(folder, name);
                    const target = Effect.map(engine.fs.stat(fullPath, { resolve: true }), (stat) => [{ name, fullPath, kind: stat.kind, size: stat.size, mtimeMs: stat.mtimeMs, target: stat.realPath ?? '' }]);
                    return isLink ? Effect.catchReason(target, 'PlatformError', 'NotFound', () => Effect.succeed([])) : Effect.succeed([{ name, fullPath, kind, size, mtimeMs, target: '' }]);
                },
                { concurrency: 'unbounded' },
            );
            return targets.flat();
        });
        return {
            current,
            set: (index: string) =>
                realPath(index).pipe(
                    Effect.map(path.dirname),
                    Effect.tap((folder) => Ref.set(knownFolder, Option.some(folder))),
                ),
            within: <A, E, R>(use: (folder: string) => Effect.Effect<A, E, R>) => Effect.flatMap(current, (folder) => folder.pipe(Option.map(use), Effect.transposeOption)),
            entry: Effect.fnUntraced(function* (file: string) {
                const [folder, parent, target] = yield* Effect.all([current, realPath(path.dirname(file)), realPath(file)]);
                const { name, ext, base } = path.parse(file);
                return ext === '.md' && !base.startsWith('.') && Option.contains(folder, parent) ? Option.some({ folder: parent, stem: name, isIndex: base === INDEX || target === path.join(parent, INDEX), isLink: target !== path.join(parent, base) }) : Option.none();
            }),
            topics: flow(files, Effect.map(Array.flatMap(({ name, fullPath, kind, size, mtimeMs }) => (kind === 'file' && name !== INDEX ? [{ name, fullPath, size, mtimeMs, stem: name.slice(0, -3) }] : [])))),
            stamps: flow(
                files,
                Effect.map(
                    flow(
                        Array.map(({ name, target, size, mtimeMs }) => [name, [target, size, mtimeMs].join(':')] as const),
                        Record.fromEntries,
                    ),
                ),
            ),
        };
    }),
}) {
    static readonly index = INDEX;
    static readonly layer = Layer.effect(this, this.make);
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { MemoryFolder };
