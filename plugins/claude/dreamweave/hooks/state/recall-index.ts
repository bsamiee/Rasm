import { stopwords } from '@orama/stopwords/english';
import { Array, Context, Effect, FileSystem, HashMap, HashSet, Layer, Number, Option, Order, type Record, Ref, Result, Schema, Semaphore, Struct } from 'effect';
import { Yaml } from 'effect/encoding';
import { stem } from 'porter2';
import type { Memories } from '#/hooks/state/memories';

// --- [TYPES] ---------------------------------------------------------------------------

type TopicFile = Effect.Success<ReturnType<Memories['Service']['listFiles']>>[number];
type Counts = Record.ReadonlyRecord<keyof typeof BM25.weights, number>;
type Segment = { readonly whole: string; readonly parts: readonly string[] };
type Group = readonly Segment[];
type KeyedGroup = readonly [string, Group];
interface IndexedFile {
    readonly file: TopicFile;
    readonly description: string;
    readonly frequencies: HashMap.HashMap<string, Counts>;
    readonly lengths: Counts;
}
interface Corpus {
    readonly folder: string;
    readonly files: HashMap.HashMap<string, IndexedFile>;
    readonly postings: HashMap.HashMap<string, HashSet.HashSet<string>>;
    readonly lengths: Counts;
}
interface RankContext {
    readonly corpus: Corpus;
    readonly average: Counts;
    readonly total: number;
    readonly logTotal: number;
    readonly minCurated: number;
    readonly maxInformativeDf: number;
}
interface RankedMemory {
    readonly file: TopicFile;
    readonly description: string;
    readonly score: number;
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const BM25 = { k1: 1.2, b: 0.75, floor: 1.2, window: 16, stride: 4, smallCorpus: 8, weights: { stem: 3, description: 2, body: 1 } } as const;
const LIMITS = { bytes: 65_536, chars: 65_536, files: 2000, description: 150 } as const;
const STOPWORDS = HashSet.fromIterable(stopwords);
const MARKS = /\p{M}/gu;
const GROUP = /(?:[cCfFgG](?:\+\+|#))|[\p{L}\p{N}]+(?:[-'_./:][\p{L}\p{N}]+)*/gu;
const CONNECTOR = /[-_/:]|(?<!\p{N})\.|\.(?!\p{N})/u;
const CAMEL = /(?<=\p{Ll})(?=\p{Lu})|(?<=\p{Lu})(?=\p{Lu}\p{Ll}{2,})/u;
const SIGNIFICANT = /\p{L}|\p{N}\.\p{N}/u;
const LATIN_WORD = /^[a-z]+$/u;
const FRONTMATTER = /^\uFEFF?---\r?\n(?<yaml>[\s\S]*?)\r?\n---[ \t]*(?:\r?\n|$)/u;
const HEADING = /^#[ \t]+(?<heading>.+)$/mu;
const ZERO_COUNTS: Counts = { stem: 0, description: 0, body: 0 };

// --- [MODELS] --------------------------------------------------------------------------

class Frontmatter extends Schema.Opaque<Frontmatter>()(
    Schema.Struct({
        description: Schema.NullOr(Schema.String).pipe(Schema.withDecodingDefaultKey(Effect.succeed(null))),
    }),
) {}

// --- [OPERATIONS] ----------------------------------------------------------------------

const normalizeTerm = (word: string): string => (LATIN_WORD.test(word) ? stem(word) : word);

const nonBlank = (value: string) => Option.some(value.trim()).pipe(Option.filter((trimmed) => trimmed !== ''));

const countOf = (map: HashMap.HashMap<string, number>, term: string): number =>
    map.pipe(
        HashMap.get(term),
        Option.getOrElse(() => 0),
    );

const countField = (groups: readonly Group[]) => {
    const segments = groups.flat();
    const map = segments
        .flatMap(({ whole, parts }) => [whole, ...parts])
        .reduce(
            (counts, term) =>
                HashMap.modifyAt(counts, term, (prev) =>
                    prev.pipe(
                        Option.getOrElse(() => 0),
                        Number.increment,
                        Option.some,
                    ),
                ),
            HashMap.empty<string, number>(),
        );
    return { length: segments.length, map };
};

const buildCorpus = (folder: string, files: HashMap.HashMap<string, IndexedFile>): Corpus => {
    const entries = HashMap.toValues(files);
    const postings = entries.reduce((acc, { file, frequencies }) => [...HashMap.keys(frequencies)].reduce((inner, term) => HashMap.modifyAt(inner, term, (prev) => prev.pipe(Option.getOrElse(HashSet.empty), HashSet.add(file.stem), Option.some)), acc), HashMap.empty<string, HashSet.HashSet<string>>());
    const lengths = entries.reduce<Counts>((acc, { lengths: item }) => ({ stem: acc.stem + item.stem, description: acc.description + item.description, body: acc.body + item.body }), ZERO_COUNTS);
    return { folder, files, postings, lengths };
};

const scoreTerm = ({ corpus, average, total, logTotal }: RankContext, doc: IndexedFile, term: string) =>
    doc.frequencies.pipe(
        HashMap.get(term),
        Option.match({
            onNone: () => ({ value: 0, curated: false }),
            onSome: (tf) => {
                const df = corpus.postings.pipe(
                    HashMap.get(term),
                    Option.map(HashSet.size),
                    Option.getOrElse(() => 0),
                );
                const normalized = total <= 1 ? 1 : Math.log(total / df) / logTotal;
                const rarity = df === 0 ? 0 : normalized;
                const weighted =
                    (tf.stem === 0 ? 0 : (BM25.weights.stem * tf.stem) / (1 - BM25.b + (BM25.b * doc.lengths.stem) / average.stem)) +
                    (tf.description === 0 ? 0 : (BM25.weights.description * tf.description) / (1 - BM25.b + (BM25.b * doc.lengths.description) / average.description)) +
                    (tf.body === 0 ? 0 : (BM25.weights.body * tf.body) / (1 - BM25.b + (BM25.b * doc.lengths.body) / average.body));
                return { value: rarity * (weighted / (weighted + BM25.k1)), curated: rarity >= 0.5 && (tf.stem > 0 || tf.description > 0) };
            },
        }),
    );

// --- [SERVICES] ------------------------------------------------------------------------

class RecallIndex extends Context.Service<RecallIndex, { readonly refresh: (folder: string, files: readonly TopicFile[]) => Effect.Effect<Corpus> }>()('@rasm/dreamweave/hooks/state/recall-index/RecallIndex') {
    static readonly terms = (text: string): readonly Group[] =>
        [...text.normalize('NFKD').replaceAll(MARKS, '').replaceAll('’', "'").matchAll(GROUP)]
            .map(([group]) => {
                const raw = group.split(CONNECTOR);
                const standalone = raw.length === 1;
                return Array.getSomes(
                    raw.map((segment): Option.Option<Segment> => {
                        const rawLower = segment.toLowerCase();
                        const clean = rawLower.replaceAll("'", '');
                        const whole = !(standalone && HashSet.has(STOPWORDS, rawLower)) && clean.length >= 2 && SIGNIFICANT.test(clean) ? normalizeTerm(clean) : '';
                        const split = whole.length >= 2 ? segment.replaceAll("'", '').split(CAMEL) : Array.empty<string>();
                        const parts =
                            split.length <= 1
                                ? Array.empty<string>()
                                : Array.dedupe(
                                      split
                                          .map((part) => part.toLowerCase())
                                          .filter((part) => part.length >= 2 && SIGNIFICANT.test(part) && !HashSet.has(STOPWORDS, part))
                                          .map(normalizeTerm)
                                          .filter((part) => part.length >= 2 && part !== whole),
                                  );
                        return whole.length >= 2 ? Option.some({ whole, parts }) : Option.none();
                    }),
                );
            })
            .filter(Array.isReadonlyArrayNonEmpty);

    static readonly scoreWindow = (context: RankContext, slice: readonly KeyedGroup[]): readonly RankedMemory[] => {
        const unique = [...new Map(slice).values()];
        const floor = Math.max(BM25.floor, Math.sqrt(unique.length) / 2);
        const candidates = (unique.length < 2 ? Array.empty<Group>() : unique).reduce(
            ({ once, twice }, group) => {
                const hits = group
                    .flatMap(({ whole, parts }) => [whole, ...parts])
                    .reduce(
                        (stems, term) =>
                            context.corpus.postings.pipe(
                                HashMap.get(term),
                                Option.filter((found) => HashSet.size(found) <= context.maxInformativeDf),
                                Option.match({ onNone: () => stems, onSome: (found) => HashSet.union(stems, found) }),
                            ),
                        HashSet.empty<string>(),
                    );
                return { once: HashSet.union(once, hits), twice: HashSet.union(twice, HashSet.intersection(once, hits)) };
            },
            { once: HashSet.empty<string>(), twice: HashSet.empty<string>() },
        );
        const docs = Array.getSomes([...candidates.twice].map((candidate) => HashMap.get(context.corpus.files, candidate)));
        return Array.getSomes(
            docs.map((doc) => {
                const scored = unique.reduce(
                    (tally, group) => {
                        const segs = group.map(({ whole, parts }) => {
                            const base = scoreTerm(context, doc, whole);
                            const sub = parts.map((part) => scoreTerm(context, doc, part));
                            const subMean = Number.divide(
                                sub.reduce((sum, item) => sum + item.value, 0),
                                sub.length,
                            ).pipe(Option.getOrElse(() => 0));
                            return {
                                value: Math.max(base.value, subMean),
                                curated: base.curated || sub.some(Struct.get('curated')),
                            };
                        });
                        const groupScore = segs.reduce((sum, item) => sum + item.value, 0) / group.length;
                        return groupScore === 0 ? tally : { score: tally.score + groupScore, curated: tally.curated + (segs.some(Struct.get('curated')) ? 1 : 0) };
                    },
                    { score: 0, curated: 0 },
                );
                return scored.curated >= context.minCurated && scored.score >= floor ? Option.some({ file: doc.file, description: doc.description, score: scored.score }) : Option.none();
            }),
        );
    };

    static readonly rank = (corpus: Corpus, text: string): readonly RankedMemory[] => {
        const total = HashMap.size(corpus.files);
        const bounded = text.length <= LIMITS.chars ? text : `${text.slice(0, LIMITS.chars / 2)} ${text.slice(-LIMITS.chars / 2)}`;
        const groups = total === 0 ? Array.empty<Group>() : RecallIndex.terms(bounded);
        const context: RankContext = {
            corpus,
            total,
            logTotal: Math.log(Math.max(1, total)),
            minCurated: total <= BM25.smallCorpus ? 2 : 1,
            maxInformativeDf: total <= 1 ? 1 : Math.floor(Math.sqrt(total)),
            average: {
                stem: Math.max(1, corpus.lengths.stem / Math.max(1, total)),
                description: Math.max(1, corpus.lengths.description / Math.max(1, total)),
                body: Math.max(1, corpus.lengths.body / Math.max(1, total)),
            },
        };
        const keyed: readonly KeyedGroup[] =
            groups.length < 2
                ? Array.empty()
                : groups.map(
                      (group) =>
                          [
                              Array.dedupe(group.map(Struct.get('whole')))
                                  .toSorted()
                                  .join('\0'),
                              group,
                          ] as const,
                  );
        const lastStart = Math.max(0, keyed.length - BM25.window);
        const windowSlices =
            keyed.length <= BM25.window
                ? [keyed]
                : Array.makeBy(Math.ceil(lastStart / BM25.stride) + 1, (index) => {
                      const start = Math.min(index * BM25.stride, lastStart);
                      return keyed.slice(start, start + BM25.window);
                  });
        const windows = keyed.length < 2 ? Array.empty<readonly KeyedGroup[]>() : windowSlices;
        const best = windows.reduce(
            (acc, slice) =>
                RecallIndex.scoreWindow(context, slice).reduce(
                    (inner, hit) =>
                        inner.pipe(
                            HashMap.get(hit.file.stem),
                            Option.exists((prev) => prev.score >= hit.score),
                        )
                            ? inner
                            : HashMap.set(inner, hit.file.stem, hit),
                    acc,
                ),
            HashMap.empty<string, RankedMemory>(),
        );
        return best.pipe(
            HashMap.toValues,
            Array.sort(Order.Struct({ score: Order.flip(Order.Number), file: Order.Struct({ stem: Order.String }) })),
            Array.match({
                onEmpty: Array.empty,
                onNonEmpty: (all) => all.filter((hit) => hit.score >= all[0].score / 2),
            }),
        );
    };

    static readonly layer = Layer.effect(
        this,
        Effect.gen(function* () {
            const [fs, held, lock] = yield* Effect.all([FileSystem.FileSystem, Ref.make(Option.none<Corpus>()), Semaphore.make(1)]);
            return {
                refresh: Effect.fnUntraced(function* (folder: string, files: readonly TopicFile[]) {
                    const current = yield* Ref.get(held);
                    const matched = Option.filter(current, (corpus) => corpus.folder === folder);
                    const base = Option.getOrElse(matched, () => buildCorpus(folder, HashMap.empty()));
                    const sized = files.filter(({ size }) => size <= LIMITS.bytes);
                    const eligible = sized.length <= LIMITS.files ? sized : Array.take(Array.sort(sized, Order.Struct({ mtimeMs: Order.flip(Order.Number), name: Order.String })), LIMITS.files);
                    const listed = HashMap.fromIterable(eligible.map((file) => [file.stem, file] as const));
                    const unchanged = HashMap.filter(base.files, ({ file }) =>
                        listed.pipe(
                            HashMap.get(file.stem),
                            Option.exists((next) => next.size === file.size && next.mtimeMs === file.mtimeMs),
                        ),
                    );
                    const changed = eligible.filter((file) => !HashMap.has(unchanged, file.stem));
                    const dirty = Option.isNone(matched) || HashMap.size(unchanged) !== HashMap.size(base.files) || Array.isReadonlyArrayNonEmpty(changed);
                    return yield* dirty
                        ? Effect.forEach(
                              changed,
                              (file) =>
                                  fs.readFileString(file.fullPath).pipe(
                                      Effect.tapError((error) => Effect.logWarning('memory file unread', error)),
                                      Effect.option,
                                      Effect.map((raw): IndexedFile => {
                                          const text = raw.pipe(
                                              Option.filter((value) => !value.includes('\0')),
                                              Option.map((value) => value.slice(0, LIMITS.chars)),
                                              Option.getOrElse(() => ''),
                                          );
                                          const match = FRONTMATTER.exec(text);
                                          const body = match === null ? text : text.slice(match[0].length);
                                          const description = Option.fromUndefinedOr(match?.groups?.['yaml']).pipe(
                                              Option.flatMap((yaml) => Result.getSuccess(Yaml.parse(yaml))),
                                              Option.flatMap(Schema.decodeUnknownOption(Frontmatter)),
                                              Option.map(Struct.get('description')),
                                              Option.flatMap(Option.fromNullOr),
                                              Option.flatMap(nonBlank),
                                              Option.orElse(() => Option.fromUndefinedOr(HEADING.exec(body)?.groups?.['heading']).pipe(Option.flatMap(nonBlank))),
                                              Option.map((value) => value.replaceAll(/\s+/gu, ' ').slice(0, LIMITS.description).trimEnd()),
                                              Option.getOrElse(() => ''),
                                          );
                                          const stemCounts = countField(RecallIndex.terms(file.stem));
                                          const descCounts = countField(RecallIndex.terms(description));
                                          const bodyCounts = countField(RecallIndex.terms(body));
                                          const terms = Array.dedupe([...HashMap.keys(stemCounts.map), ...HashMap.keys(descCounts.map), ...HashMap.keys(bodyCounts.map)]);
                                          const frequencies = HashMap.fromIterable(terms.map((term) => [term, { stem: countOf(stemCounts.map, term), description: countOf(descCounts.map, term), body: countOf(bodyCounts.map, term) }] as const));
                                          return { file, description, frequencies, lengths: { stem: stemCounts.length, description: descCounts.length, body: bodyCounts.length } };
                                      }),
                                  ),
                              { concurrency: 'unbounded' },
                          ).pipe(
                              Effect.map((parsed) =>
                                  buildCorpus(
                                      folder,
                                      parsed.reduce((acc, doc) => HashMap.set(acc, doc.file.stem, doc), unchanged),
                                  ),
                              ),
                              Effect.tap((next) => Ref.set(held, Option.some(next))),
                          )
                        : Effect.succeed(base);
                }, Semaphore.withPermit(lock)),
            };
        }),
    );
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { RecallIndex };
