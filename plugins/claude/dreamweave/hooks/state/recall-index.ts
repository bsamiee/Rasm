import { stopwords } from '@orama/stopwords/english';
import { Array, Context, Effect, FileSystem, Function, HashMap, HashSet, Number, Option, Order, Record, Ref, Result, Schema, Semaphore, Struct } from 'effect';
import { Yaml } from 'effect/encoding';
import { stem } from 'porter2';
import type { Memories } from '#/hooks/state/memories';

// --- [TYPES] ---------------------------------------------------------------------------

type TopicFile = Effect.Success<ReturnType<Memories['Service']['listFiles']>>[number];
type Counts = Record.ReadonlyRecord<keyof typeof BM25.weights, number>;
type Group = readonly { readonly whole: string; readonly parts: readonly string[] }[];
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

// --- [CONSTANTS] -----------------------------------------------------------------------

const BM25 = { k1: 1.2, b: 0.75, floor: 1.2, window: 16, stride: 4, smallCorpus: 8, weights: { stem: 3, description: 2, body: 1 } } as const;
const FIELDS = Struct.keys(BM25.weights);
const LIMITS = { bytes: 65_536, chars: 65_536, files: 2000, description: 150 } as const;
const STOPWORDS = HashSet.fromIterable(stopwords);
const MARKS = /\p{M}/gu;
const GROUP = /(?:[cCfFgG](?:\+\+|#))|[\p{L}\p{N}]+(?:[-'_./:][\p{L}\p{N}]+)*/gu;
const CONNECTOR = /[-_/:]|(?<!\p{N})\.|\.(?!\p{N})/u;
const CAMEL = /(?<=\p{Ll})(?=\p{Lu})|(?<=\p{Lu})(?=\p{Lu}\p{Ll}{2})/u;
const SIGNIFICANT = /\p{L}|\p{N}\.\p{N}/u;
const LATIN_WORD = /^[a-z]+$/u;
const FRONTMATTER = /^\uFEFF?---\r?\n(?<yaml>[\s\S]*?)\r?\n---[ \t]*(?:\r?\n|$)/u;
const HEADING = /^#[ \t]+(?<heading>\S.*)$/mu;
const ZERO_COUNTS = Record.map(BM25.weights, () => 0);
const NO_SCORE = { value: 0, curated: false };

// --- [MODELS] --------------------------------------------------------------------------

class Frontmatter extends Schema.Opaque<Frontmatter>()(
    Schema.Struct({
        description: Schema.NullOr(Schema.String).pipe(Schema.withDecodingDefaultKey(Effect.succeed(null))),
    }),
) {}

const decodeFrontmatter = Schema.decodeUnknownOption(Frontmatter);

// --- [OPERATIONS] ----------------------------------------------------------------------

const normalizeTerm = (word: string): string => (LATIN_WORD.test(word) ? stem(word) : word);

const nonBlank = (value: string) => Option.some(value.trim()).pipe(Option.filter((trimmed) => trimmed !== ''));

const buildCorpus = (folder: string, files: HashMap.HashMap<string, IndexedFile>): Corpus =>
    HashMap.reduce(files, { folder, files, postings: HashMap.empty<string, HashSet.HashSet<string>>(), lengths: ZERO_COUNTS }, (corpus, { file, frequencies, lengths }) => ({
        ...corpus,
        postings: Iterator.from(HashMap.keys(frequencies)).reduce((held, term) => HashMap.modifyAt(held, term, (previous) => previous.pipe(Option.getOrElse(HashSet.empty), HashSet.add(file.stem), Option.some)), corpus.postings),
        lengths: Record.map(corpus.lengths, (count, field) => count + lengths[field]),
    }));

const scoreTerm = (context: RankContext, doc: IndexedFile, term: string | Group[number]): { readonly value: number; readonly curated: boolean } =>
    typeof term === 'string'
        ? doc.frequencies.pipe(
              HashMap.get(term),
              Option.match({
                  onNone: () => NO_SCORE,
                  onSome: (tf) => {
                      const { corpus, average, total, logTotal } = context;
                      const rarity = corpus.postings.pipe(HashMap.get(term), Option.match({ onNone: () => 0, onSome: (indexed) => (total <= 1 ? 1 : Math.log(total / HashSet.size(indexed)) / logTotal) }));
                      const weighted = FIELDS.reduce((sum, field) => (tf[field] === 0 ? sum : sum + (BM25.weights[field] * tf[field]) / (1 - BM25.b + (BM25.b * doc.lengths[field]) / average[field])), 0);
                      return { value: rarity * (weighted / (weighted + BM25.k1)), curated: rarity >= 0.5 && (tf.stem > 0 || tf.description > 0) };
                  },
              }),
          )
        : Function.pipe(
              {
                  base: scoreTerm(context, doc, term.whole),
                  children: term.parts.reduce((previous, part) => {
                      const next = scoreTerm(context, doc, part);
                      return { value: previous.value + next.value, curated: previous.curated || next.curated };
                  }, NO_SCORE),
              },
              ({ base, children }) => ({
                  value: Math.max(base.value, Number.divide(children.value, term.parts.length).pipe(Option.getOrElse(() => 0))),
                  curated: base.curated || children.curated,
              }),
          );

const terms = (text: string): readonly Group[] =>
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

// --- [SERVICES] ------------------------------------------------------------------------

class RecallIndex extends Context.Service<RecallIndex>()('@rasm/dreamweave/hooks/state/recall-index/RecallIndex', {
    make: Effect.gen(function* () {
        const [fs, held, lock] = yield* Effect.all([FileSystem.FileSystem, Ref.make(Option.none<Corpus>()), Semaphore.make(1)]);
        const refresh = Effect.fnUntraced(function* (folder: string, files: readonly TopicFile[]) {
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
                                      Option.flatMap(decodeFrontmatter),
                                      Option.map(Struct.get('description')),
                                      Option.flatMap(Option.fromNullOr),
                                      Option.flatMap(nonBlank),
                                      Option.orElse(() => Option.fromUndefinedOr(HEADING.exec(body)?.groups?.['heading']).pipe(Option.flatMap(nonBlank))),
                                      Option.map((value) => value.replaceAll(/\s+/gu, ' ').slice(0, LIMITS.description).trimEnd()),
                                      Option.getOrElse(() => ''),
                                  );
                                  const fields = Record.map({ stem: file.stem, description, body }, (value) =>
                                      terms(value)
                                          .flat()
                                          .reduce(
                                              ({ length, map }, { whole, parts }) => ({
                                                  length: length + 1,
                                                  map: [whole, ...parts].reduce((counts, term) => HashMap.modifyAt(counts, term, (count) => Option.some(Option.getOrElse(count, () => 0) + 1)), map),
                                              }),
                                              { length: 0, map: HashMap.empty<string, number>() },
                                          ),
                                  );
                                  const vocabulary = new Set(
                                      Record.values(fields)
                                          .values()
                                          .flatMap(({ map }) => HashMap.keys(map)),
                                  );
                                  const frequencies = HashMap.fromIterable(
                                      vocabulary.values().map(
                                          (term) =>
                                              [
                                                  term,
                                                  Record.map(fields, ({ map }) =>
                                                      map.pipe(
                                                          HashMap.get(term),
                                                          Option.getOrElse(() => 0),
                                                      ),
                                                  ),
                                              ] as const,
                                      ),
                                  );
                                  return { file, description, frequencies, lengths: Record.map(fields, Struct.get('length')) };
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
        }, Semaphore.withPermit(lock));
        return {
            search: Effect.fnUntraced(function* (folder: string, { files, query }: { readonly files: readonly TopicFile[]; readonly query: string }) {
                const corpus = yield* refresh(folder, files);
                const total = HashMap.size(corpus.files);
                const bounded = query.length <= LIMITS.chars ? query : `${query.slice(0, LIMITS.chars / 2)} ${query.slice(-LIMITS.chars / 2)}`;
                const groups = total === 0 ? Array.empty<Group>() : terms(bounded);
                const positiveTotal = Math.max(1, total);
                const context: RankContext = {
                    corpus,
                    total,
                    logTotal: Math.log(positiveTotal),
                    minCurated: total <= BM25.smallCorpus ? 2 : 1,
                    maxInformativeDf: total <= 1 ? 1 : Math.floor(Math.sqrt(total)),
                    average: Record.map(corpus.lengths, (count) => Math.max(1, count / positiveTotal)),
                };
                const keyed = groups.map(
                    (group) =>
                        [
                            HashSet.fromIterable(group.map(Struct.get('whole'))),
                            {
                                group,
                                hits: group
                                    .flatMap(({ whole, parts }) => [whole, ...parts])
                                    .reduce(
                                        (matched, term) =>
                                            corpus.postings.pipe(
                                                HashMap.get(term),
                                                Option.match({
                                                    onNone: () => matched,
                                                    onSome: (indexed) => (HashSet.size(indexed) > context.maxInformativeDf ? matched : HashSet.union(matched, indexed)),
                                                }),
                                            ),
                                        HashSet.empty<string>(),
                                    ),
                            },
                        ] as const,
                );
                const lastStart = Math.max(0, keyed.length - BM25.window);
                const starts = Array.makeBy(Math.ceil(lastStart / BM25.stride) + 1, (index) => Math.min(index * BM25.stride, lastStart));
                const candidates = starts.values().flatMap((start) => {
                    const unique = HashMap.toValues(HashMap.fromIterable(keyed.slice(start, start + BM25.window)));
                    const floor = Math.max(BM25.floor, Math.sqrt(unique.length) / 2);
                    const matched = unique.reduce(({ once, twice }, { hits }) => ({ once: HashSet.union(once, hits), twice: HashSet.union(twice, HashSet.intersection(once, hits)) }), { once: HashSet.empty<string>(), twice: HashSet.empty<string>() });
                    return Iterator.from(matched.twice).flatMap((key) =>
                        corpus.files.pipe(
                            HashMap.get(key),
                            Option.map((doc) => ({ doc, unique, floor })),
                            Option.toArray,
                        ),
                    );
                });
                const best = candidates.reduce((ranked, { doc, unique, floor }) => {
                    const { score, curated } = unique.reduce(
                        (tally, { group }) => {
                            const segments = group.reduce((previous, segment) => {
                                const next = scoreTerm(context, doc, segment);
                                return { value: previous.value + next.value, curated: previous.curated || next.curated };
                            }, NO_SCORE);
                            return segments.value === 0 ? tally : { score: tally.score + segments.value / group.length, curated: tally.curated + (segments.curated ? 1 : 0) };
                        },
                        { score: 0, curated: 0 },
                    );
                    const { file, description } = doc;
                    const stronger = !ranked.pipe(
                        HashMap.get(file.stem),
                        Option.exists((previous) => previous.score >= score),
                    );
                    return curated >= context.minCurated && score >= floor && stronger ? HashMap.set(ranked, file.stem, { file, description, score }) : ranked;
                }, HashMap.empty<string, Pick<IndexedFile, 'file' | 'description'> & { readonly score: number }>());
                return best.pipe(HashMap.toValues, Array.sort(Order.Struct({ score: Order.flip(Order.Number), file: Order.Struct({ stem: Order.String }) })), Array.match({ onEmpty: Array.empty, onNonEmpty: (all) => all.filter((hit) => hit.score >= all[0].score / 2) }));
            }),
        } as const;
    }),
}) {}

// --- [EXPORTS] -------------------------------------------------------------------------

export { RecallIndex };
