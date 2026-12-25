import { Engine } from '@rasm/claude-mods/session/engine';
import { Array, Cause, Context, Effect, FileSystem, Layer, Option, Path, Record, Ref, Result, Schema, String } from 'effect';
import { Yaml } from 'effect/encoding';

// --- [VALUES] --------------------------------------------------------------------------

const INDEX = 'MEMORY.md';
const FRONTMATTER = /^\u{FEFF}?---\r?\n(?<yaml>[\s\S]*?)\r?\n---[\t ]*(?:\r?\n|$)/v;

// --- [TYPES] ---------------------------------------------------------------------------

class MemoryFolder extends Context.Service<MemoryFolder>()('@rasm/dreamweave/hooks/memory-folder/MemoryFolder', {
    make: Effect.gen(function* () {
        const [engine, fs, path, held] = yield* Effect.all([Engine, FileSystem.FileSystem, Path.Path, Ref.make(Option.none<string>())]);
        const realPath = (target: string): Effect.Effect<string> =>
            fs.realPath(target).pipe(
                Effect.catchReason('PlatformError', 'NotFound', () => Effect.map(fs.realPath(path.dirname(target)), (parent) => path.join(parent, path.basename(target)))),
                Effect.orElseSucceed(() => path.resolve(target)),
            );
        const locate = Effect.fnUntraced(function* (configured: Option.Option<string>) {
            const [{ context }, { transcriptPath }] = yield* Effect.all([engine.session.usage({ breakdown: 'summary' }), engine.session.info]);
            const loaded = Array.findFirst(context.breakdown?.memoryFiles ?? [], (file) => file.type === 'AutoMem' && path.basename(file.path) === INDEX);
            const session = Option.map(Option.liftPredicate(transcriptPath, String.isNonEmpty), (transcript) => path.join(path.dirname(transcript), 'memory'));
            const found = Option.firstSomeOf([Option.map(loaded, (file) => path.dirname(file.path)), configured, session]);
            return yield* found.pipe(
                Option.map(realPath),
                Effect.transposeOption,
                Effect.tap((folder) => Ref.set(held, folder)),
            );
        });
        const current = Effect.gen(function* () {
            const [{ isEnabled, directory }, known] = yield* Effect.all([engine.autoMemory, Ref.get(held)]);
            const folder = Option.isSome(known) ? Effect.succeed(known) : locate(directory);
            return yield* isEnabled ? folder : Effect.succeedNone;
        }).pipe(
            Effect.tapError((error) => Effect.logWarning('memory directory unresolved', Cause.fail(error))),
            Effect.orElseSucceed(Option.none<string>),
        );
        const list = (folder: string) => Effect.map(engine.fs.list(folder), (listed) => listed.filter(({ name, kind }) => !name.startsWith('.') && name.endsWith('.md') && kind !== 'dir')).pipe(Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeed([])));
        const follow = (file: string) => Effect.map(engine.fs.stat(file, { resolve: true }), Array.of).pipe(Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeed([])));
        return {
            current,
            set: (index: string) =>
                realPath(index).pipe(
                    Effect.map(path.dirname),
                    Effect.tap((folder) => Ref.set(held, Option.some(folder))),
                ),
            forget: Ref.set(held, Option.none()),
            within: <A, E, R>(use: (folder: string) => Effect.Effect<A, E, R>) => Effect.flatMap(current, (folder) => folder.pipe(Option.map(use), Effect.transposeOption)),
            entry: Effect.fnUntraced(function* (file: string) {
                const [folder, parent] = yield* Effect.all([current, realPath(path.dirname(file))]);
                const { name, ext, base } = path.parse(file);
                return ext === '.md' && !base.startsWith('.') && Option.contains(folder, parent) ? Option.some({ folder: parent, stem: name, isIndex: base === INDEX }) : Option.none();
            }),
            topics: Effect.fnUntraced(function* (folder: string) {
                const files = yield* Effect.forEach(
                    (yield* list(folder)).filter(({ name }) => name !== INDEX),
                    Effect.fnUntraced(function* (entry) {
                        const { name, isLink } = entry;
                        const fullPath = path.join(folder, name);
                        const landed = isLink ? yield* follow(fullPath) : [entry];
                        return landed.map(({ kind, size, mtimeMs }) => ({ kind, size, mtimeMs, name, fullPath, stem: name.slice(0, -3) }));
                    }),
                    { concurrency: 'unbounded' },
                );
                return files.flat().filter(({ kind }) => kind === 'file');
            }),
            stamps: Effect.fnUntraced(function* (folder: string) {
                const stamps = yield* Effect.forEach(
                    yield* list(folder),
                    ({ name }) =>
                        Effect.map(
                            follow(path.join(folder, name)),
                            Array.map(({ realPath: landed, size, mtimeMs, version }) => [name, [landed, size, mtimeMs, version].join(':')] as const),
                        ),
                    { concurrency: 'unbounded' },
                );
                return Record.fromEntries(stamps.flat());
            }),
        };
    }),
}) {
    static readonly index = INDEX;
    static readonly layer = Layer.effect(this, this.make);
    static readonly read = (text: string) => {
        const [front = '', yaml = ''] = FRONTMATTER.exec(text) ?? [];
        return { body: text.slice(front.length), frontmatter: Yaml.parse(yaml).pipe(Result.flatMap(decodeFrontmatter), Result.getOrElse(Record.empty<string, unknown>)) };
    };
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeFrontmatter = Schema.decodeUnknownResult(Schema.Record(Schema.String, Schema.Unknown));

// --- [EXPORTS] -------------------------------------------------------------------------

export { MemoryFolder };
