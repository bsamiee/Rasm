import { Engine } from '@rasm/claude-mods/session/engine';
import { Store } from '@rasm/claude-mods/session/store';
import { Array, Cause, Context, Effect, FileSystem, HashMap, Layer, Number, Option, Record, Ref, Schema, String, Struct } from 'effect';
import { Activity } from '#/hooks/activity';
import { MemoryCorpus } from '#/hooks/memory-corpus';
import { MemoryFolder } from '#/hooks/memory-folder';

// --- [VALUES] --------------------------------------------------------------------------

const CUES = { count: 3, turns: 6, scoreRatio: 1.5 } as const;
const SHELL = /^\s*<bash-input>(?<command>[\s\S]*?)<\/bash-input>/v;
const MARKUP = /<pasted_content\b[\s\S]*?<\/pasted_content[^>]*>|<!--[\s\S]*?-->|^[\t ]*>.*$/gmv;

// --- [TYPES] ---------------------------------------------------------------------------

type Hit = ReturnType<MemoryCorpus['search']>[number];

const Stats = Schema.Struct({ total: Schema.Finite, counts: Schema.Record(Schema.String, Schema.Finite) });

class Recall extends Context.Service<Recall>()('@rasm/dreamweave/hooks/recall', {
    make: Effect.gen(function* () {
        const initialState = { turn: 0, loaded: HashMap.empty<string, Hit['file']>(), cued: HashMap.empty<string, Hit & { readonly turn: number }>() };
        const [engine, store, activity, folders, fs, conversation, corpus] = yield* Effect.all([Engine, Store, Activity, MemoryFolder, FileSystem.FileSystem, Ref.make(initialState), Ref.make(MemoryCorpus.empty)]);
        const forget = Ref.set(conversation, initialState);
        yield* engine.session.onEnd(() => forget);
        yield* engine.session.onCompact(() => forget);
        const read = ({ fullPath }: Hit['file']) =>
            fs.readFileString(fullPath).pipe(
                Effect.tapError((error) => Effect.logWarning('memory file unread', Cause.fail(error))),
                Effect.option,
            );
        const search = Effect.fnUntraced(function* (folder: string, query: string) {
            const files = yield* folders.topics(folder);
            const previous = yield* Ref.get(corpus);
            const next = yield* previous.refresh(files, read);
            yield* Ref.set(corpus, next);
            const { loaded, cued, turn } = yield* Ref.get(conversation);
            const isKnown = ({ file, score }: Hit) =>
                Option.exists(HashMap.get(loaded, file.stem), (loadedFile) => MemoryCorpus.isSame(loadedFile, file)) || Option.exists(HashMap.get(cued, file.stem), (last) => MemoryCorpus.isSame(last.file, file) && turn - last.turn < CUES.turns && score < last.score * CUES.scoreRatio);
            return next
                .search(query)
                .filter((hit) => !isKnown(hit))
                .slice(0, CUES.count);
        });
        const markLoaded = Effect.fnUntraced(function* (folder: string, stems: readonly string[]) {
            const requested = new Set(stems);
            const files = (yield* folders.topics(folder)).filter(({ stem }) => requested.has(stem));
            yield* Ref.update(conversation, (current) => ({
                ...current,
                loaded: HashMap.setMany(
                    current.loaded,
                    files.map((file) => [file.stem, file]),
                ),
            }));
            return files;
        });
        return {
            cue: Effect.fnUntraced(
                function* (prompt: string) {
                    const query = (SHELL.exec(prompt)?.groups?.['command'] ?? prompt).replaceAll(MARKUP, ' ').trim();
                    const folder = query === '' ? Option.none() : yield* folders.current;
                    const hits = yield* Option.match(folder, { onNone: () => Effect.succeed([]), onSome: (memoryFolder) => search(memoryFolder, query) });
                    const text = [
                        `Memory files in ${Option.getOrElse(folder, () => '')} share rare words with this prompt; read one before acting only if its description applies, and follow the prompt where a memory disagrees:`,
                        ...hits.map(({ file, description }) => [`- ${file.name}`, ...Array.filter([description], String.isNonEmpty)].join(': ')),
                    ].join('\n');
                    return { hits, context: Array.isReadonlyArrayEmpty(hits) ? [] : [text] };
                },
                Effect.tapError((error) => Effect.logWarning('memory recall failed', Cause.fail(error))),
                Effect.orElseSucceed(() => ({ hits: [], context: [] })),
            ),
            completeTurn: Effect.fnUntraced(function* (hits: readonly Hit[]) {
                yield* Ref.update(conversation, ({ turn, loaded, cued }) => ({
                    loaded,
                    turn: turn + 1,
                    cued: HashMap.setMany(
                        cued,
                        hits.map((hit) => [hit.file.stem, { ...hit, turn }]),
                    ),
                }));
                yield* activity.report(Array.isReadonlyArrayEmpty(hits) ? Option.none() : Option.some({ line: [`memory cued ${hits.length}`], color: 'suggestion' }));
            }),
            markLoaded,
            countReads: Effect.fnUntraced(function* (folder: string, stems: readonly string[]) {
                const files = yield* markLoaded(folder, stems);
                const count = store.update(`recall:${folder}`, Stats, (stats) => {
                    const { total, counts } = Option.getOrElse(stats, () => ({ total: 0, counts: {} }));
                    return Option.some({
                        total: total + 1,
                        counts: Record.union(
                            counts,
                            Record.fromIterableWith(files, ({ stem }) => [stem, 1]),
                            Number.sum,
                        ),
                    });
                });
                yield* Array.isReadonlyArrayEmpty(files) ? Effect.void : Effect.ignore(count, { log: 'Warn', message: 'memory recalls not counted' });
            }),
            unread: Effect.fnUntraced(function* (folder: string) {
                const [files, stats] = yield* Effect.all([folders.topics(folder), store.get(`recall:${folder}`, Stats)]);
                return Option.match(stats, { onNone: () => [], onSome: ({ counts }) => files.map(Struct.get('stem')).filter((stem) => (counts[stem] ?? 0) === 0) });
            }),
        };
    }),
}) {
    static readonly layer = Layer.provide(Layer.effect(this, this.make), [Activity.layer, MemoryFolder.layer]);
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Recall };
