import { stopwords } from '@orama/stopwords/english';
import { Array, Boolean, Data, Effect, Equivalence, HashMap, HashSet, Number, Option, Order, Record, Result, Schema, Struct } from 'effect';
import { Yaml } from 'effect/encoding';
import { stem } from 'porter2';
import type { MemoryFolder } from '#/hooks/memory-folder';

// --- [VALUES] --------------------------------------------------------------------------

const BM25 = { k1: 1.2, b: 0.75, floor: 1.2, window: 16, stride: 4, smallCorpus: 8, weights: { stem: 3, description: 2, body: 1 } } as const;
const FIELDS = Struct.keys(BM25.weights);
const LIMITS = { bytes: 65_536, chars: 65_536, files: 2000, description: 150 } as const;
const STOPWORDS = HashSet.fromIterable(stopwords);
const MARKS = /\p{M}/gv;
const GROUP = /[CFGcfg](?:\+\+|#)|[\p{L}\p{N}]+(?:['\-.\/:_][\p{L}\p{N}]+)*/gv;
const CONNECTOR = /[\-\/:_]|(?<!\p{N})\.|\.(?!\p{N})/v;
const CAMEL = /(?<=\p{Ll})(?=\p{Lu})|(?<=\p{Lu})(?=\p{Lu}\p{Ll}{2})/v;
const SIGNIFICANT = /\p{L}|\p{N}\.\p{N}/v;
const LATIN_WORD = /^[a-z]+$/v;
const FRONTMATTER = /^\u{FEFF}?---\r?\n(?<yaml>[\s\S]*?)\r?\n---[\t ]*(?:\r?\n|$)/v;
const HEADING = /^#[\t ]+(?<heading>\S.*)$/mv;
const ZERO_COUNTS = Record.map(BM25.weights, () => 0);
const SCORE = Struct.makeReducer({ value: Number.ReducerSum, hasTitleMatch: Boolean.ReducerOr });

// --- [TYPES] ---------------------------------------------------------------------------

type Topic = Effect.Success<ReturnType<MemoryFolder['Service']['topics']>>[number];

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeDescribed = Schema.decodeUnknownResult(Schema.Struct({ description: Schema.Trim.check(Schema.isNonEmpty()) }));

const normalizeTerm = (word: string): string => (LATIN_WORD.test(word) ? stem(word) : word);

const terms = (text: string) =>
    text
        .normalize('NFKD')
        .replaceAll(MARKS, '')
        .replaceAll('’', "'")
        .matchAll(GROUP)
        .map(([group]) => {
            const raw = group.split(CONNECTOR);
            const standalone = raw.length === 1;
            return Array.filterMap(raw, (segment) => {
                const rawLower = segment.toLowerCase();
                const clean = rawLower.replaceAll("'", '');
                const whole = (!standalone || !HashSet.has(STOPWORDS, rawLower)) && clean.length >= 2 && SIGNIFICANT.test(clean) ? normalizeTerm(clean) : '';
                const split = whole.length >= 2 ? segment.replaceAll("'", '').split(CAMEL) : Array.empty<string>();
                const parts =
                    split.length <= 1
                        ? Array.empty<string>()
                        : Array.dedupe(
                              split
                                  .values()
                                  .map((part) => part.toLowerCase())
                                  .filter((part) => part.length >= 2 && SIGNIFICANT.test(part) && !HashSet.has(STOPWORDS, part))
                                  .map(normalizeTerm)
                                  .filter((part) => part.length >= 2 && part !== whole),
                          );
                return whole.length >= 2 ? Result.succeed({ whole, parts }) : Result.failVoid;
            });
        })
        .filter(Array.isReadonlyArrayNonEmpty)
        .toArray();

const indexFile = (file: Topic, raw: string) => {
    const text = raw.includes('\0') ? '' : raw.slice(0, LIMITS.chars);
    const [front = '', yaml = ''] = FRONTMATTER.exec(text) ?? [];
    const body = text.slice(front.length);
    const description = Result.match(Result.flatMap(Yaml.parse(yaml), decodeDescribed), { onFailure: () => HEADING.exec(body)?.groups?.['heading'] ?? '', onSuccess: Struct.get('description') })
        .trim()
        .replaceAll(/\s+/gv, ' ')
        .slice(0, LIMITS.description)
        .trimEnd();
    const fields = Record.map({ stem: file.stem, description, body }, (value) => terms(value).flat());
    const frequencies = FIELDS.reduce(
        (map, field) =>
            fields[field]
                .values()
                .flatMap(({ whole, parts }) => [whole, ...parts])
                .reduce(
                    (counts, term) =>
                        HashMap.modifyAt(counts, term, (entry) =>
                            entry.pipe(
                                Option.getOrElse(() => ZERO_COUNTS),
                                Record.modify(field, Number.increment),
                            ),
                        ),
                    map,
                ),
        HashMap.empty<string, typeof ZERO_COUNTS>(),
    );
    return { file, description, frequencies, lengths: Record.map(fields, Struct.get('length')) };
};

class MemoryCorpus extends Data.Class<{ readonly files: HashMap.HashMap<string, ReturnType<typeof indexFile>> }> {
    static readonly empty = new MemoryCorpus({ files: HashMap.empty() });
    static readonly isSame = Equivalence.Struct({ fullPath: Equivalence.String, size: Equivalence.Number, mtimeMs: Equivalence.Number });

    readonly #postings = HashMap.reduce(this.files, HashMap.empty<string, HashSet.HashSet<string>>(), (postings, { file, frequencies }) =>
        Iterator.from(HashMap.keys(frequencies)).reduce((held, term) => HashMap.modifyAt(held, term, (stems) => stems.pipe(Option.getOrElse(HashSet.empty<string>), HashSet.add(file.stem), Option.some)), postings),
    );
    readonly #total = HashMap.size(this.files);
    readonly #average = Record.map(ZERO_COUNTS, (_, field) => Math.max(1, HashMap.reduce(this.files, 0, (sum, { lengths }) => sum + lengths[field]) / Math.max(1, this.#total)));

    refresh<R>(topics: readonly Topic[], read: (file: Topic) => Effect.Effect<Option.Option<string>, never, R>): Effect.Effect<MemoryCorpus, never, R> {
        const sized = topics.filter(({ size }) => size <= LIMITS.bytes);
        const eligible = sized.length <= LIMITS.files ? sized : Array.sort(sized, Order.Struct({ mtimeMs: Order.flip(Order.Number), name: Order.String })).slice(0, LIMITS.files);
        const unchangedFiles = HashMap.fromIterable(
            eligible.flatMap((file) =>
                Option.toArray(
                    this.files.pipe(
                        HashMap.get(file.stem),
                        Option.filter((held) => MemoryCorpus.isSame(held.file, file)),
                    ),
                ).map((held) => [file.stem, held] as const),
            ),
        );
        const changed = eligible.filter(({ stem: held }) => !HashMap.has(unchangedFiles, held));
        return Array.isReadonlyArrayEmpty(changed) && HashMap.size(unchangedFiles) === this.#total
            ? Effect.succeed(this)
            : Effect.map(
                  Effect.forEach(
                      changed,
                      (file) =>
                          Effect.map(
                              read(file),
                              Option.map((text) => [file.stem, indexFile(file, text)] as const),
                          ),
                      { concurrency: 'unbounded' },
                  ),
                  (parsed) => new MemoryCorpus({ files: HashMap.setMany(unchangedFiles, Array.getSomes(parsed)) }),
              );
    }

    search(query: string) {
        const bounded = query.length <= LIMITS.chars ? query : `${query.slice(0, LIMITS.chars / 2)} ${query.slice(-LIMITS.chars / 2)}`;
        const informative = Math.floor(Math.sqrt(Math.max(1, this.#total)));
        const queryGroups = terms(this.#total === 0 ? '' : bounded).map((group) => {
            const indexed = group.flatMap(({ whole, parts }) => [whole, ...parts]).flatMap((term) => this.#postings.pipe(HashMap.get(term), Option.toArray));
            return [HashSet.fromIterable(group.map(Struct.get('whole'))), { group, hits: indexed.filter((stems) => HashSet.size(stems) <= informative).reduce(HashSet.union<string, string>, HashSet.empty<string>()) }] as const;
        });
        const last = Math.max(0, queryGroups.length - BM25.window);
        const windows = Array.makeBy(Math.ceil(last / BM25.stride) + 1, (index) => Math.min(index * BM25.stride, last)).map((start) => HashMap.toValues(HashMap.fromIterable(queryGroups.slice(start, start + BM25.window))));
        const curatedAtLeast = this.#total <= BM25.smallCorpus ? 2 : 1;
        const ranked = windows.flatMap((unique) => {
            const floor = Math.max(BM25.floor, Math.sqrt(unique.length) / 2);
            const { twice } = unique.reduce(({ once, twice: held }, { hits }) => ({ once: HashSet.union(once, hits), twice: HashSet.union(held, HashSet.intersection(once, hits)) }), { once: HashSet.empty<string>(), twice: HashSet.empty<string>() });
            return Array.fromIterable(twice)
                .flatMap((key) => this.files.pipe(HashMap.get(key), Option.toArray))
                .map((doc) => ({ doc, tally: this.#tally(doc, unique.map(Struct.get('group'))) }))
                .filter(({ tally }) => tally.hasTitleMatch >= curatedAtLeast && tally.score >= floor)
                .map(({ doc: { file, description }, tally: { score } }) => ({ file, description, score }));
        });
        const sorted = Array.sort(ranked, Order.Struct({ score: Order.flip(Order.Number), file: Order.Struct({ stem: Order.String }) }));
        return Array.dedupeWith(sorted, (left, right) => left.file.stem === right.file.stem).filter(({ score }) => score >= (sorted[0]?.score ?? 0) / 2);
    }

    #tally(doc: ReturnType<typeof indexFile>, groups: readonly ReturnType<typeof terms>[number][]) {
        const scored = groups.map((group) =>
            SCORE.combineAll(
                group.map(({ whole, parts }) => {
                    const base = this.#score(doc, whole);
                    const children = SCORE.combineAll(parts.map((part) => this.#score(doc, part)));
                    return { value: Math.max(base.value, children.value / Math.max(1, parts.length)) / group.length, hasTitleMatch: base.hasTitleMatch || children.hasTitleMatch };
                }),
            ),
        );
        const matched = scored.filter(({ value }) => value > 0);
        return { score: Number.sumAll(matched.map(Struct.get('value'))), hasTitleMatch: matched.filter(({ hasTitleMatch }) => hasTitleMatch).length };
    }

    #score(doc: ReturnType<typeof indexFile>, term: string) {
        const frequency = doc.frequencies.pipe(
            HashMap.get(term),
            Option.getOrElse(() => ZERO_COUNTS),
        );
        const spread = this.#postings.pipe(HashMap.get(term), Option.match({ onNone: () => this.#total, onSome: HashSet.size }));
        const rarity = this.#total <= 1 ? 1 : Math.log(this.#total / spread) / Math.log(this.#total);
        const weighted = Number.sumAll(FIELDS.map((field) => (BM25.weights[field] * frequency[field]) / (1 - BM25.b + (BM25.b * doc.lengths[field]) / this.#average[field])));
        return { value: rarity * (weighted / (weighted + BM25.k1)), hasTitleMatch: rarity >= 0.5 && (frequency.stem > 0 || frequency.description > 0) };
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { MemoryCorpus };
