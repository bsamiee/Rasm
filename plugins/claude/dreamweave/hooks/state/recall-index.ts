import { stopwords } from '@orama/stopwords/english';
import { Array, Boolean, Cause, Context, Effect, FileSystem, HashMap, HashSet, Number, Option, Order, Record, Result, Schema, Struct, SynchronizedRef } from 'effect';
import { Yaml } from 'effect/encoding';
import { stem } from 'porter2';
import type { Memories } from '#/hooks/state/memories';

// --- [TYPES] ---------------------------------------------------------------------------

type TopicFile = Effect.Success<ReturnType<Memories['Service']['listFiles']>>[number];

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
const SCORE = Struct.makeReducer({ value: Number.ReducerSum, curated: Boolean.ReducerOr });

// --- [MODELS] --------------------------------------------------------------------------

const decodeFrontmatter = Schema.decodeUnknownOption(Schema.Struct({ description: Schema.Trim.check(Schema.isNonEmpty()) }));

// --- [OPERATIONS] ----------------------------------------------------------------------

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

const indexFile = (file: TopicFile, raw: string) => {
    const text = raw.includes('\0') ? '' : raw.slice(0, LIMITS.chars);
    const match = FRONTMATTER.exec(text);
    const body = match === null ? text : text.slice(match[0].length);
    const description = Option.fromUndefinedOr(match?.groups?.['yaml'])
        .pipe(
            Option.flatMap((yaml) => Result.getSuccess(Yaml.parse(yaml))),
            Option.flatMap(decodeFrontmatter),
            Option.map(Struct.get('description')),
            Option.getOrElse(() => HEADING.exec(body)?.groups?.['heading']?.trim() ?? ''),
        )
        .replaceAll(/\s+/gu, ' ')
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

const buildCorpus = (folder: string, files: HashMap.HashMap<string, ReturnType<typeof indexFile>>) => {
    const { postings, lengths } = HashMap.reduce(files, { postings: HashMap.empty<string, HashSet.HashSet<string>>(), lengths: ZERO_COUNTS }, (corpus, doc) => ({
        postings: Iterator.from(HashMap.keys(doc.frequencies)).reduce((held, term) => HashMap.modifyAt(held, term, (previous) => previous.pipe(Option.getOrElse(HashSet.empty), HashSet.add(doc.file.stem), Option.some)), corpus.postings),
        lengths: Record.map(corpus.lengths, (count, field) => count + doc.lengths[field]),
    }));
    const total = HashMap.size(files);
    const positiveTotal = Math.max(1, total);
    const logTotal = Math.log(positiveTotal);
    const average = Record.map(lengths, (count) => Math.max(1, count / positiveTotal));
    const minCurated = total <= BM25.smallCorpus ? 2 : 1;
    const maxInformativeDf = Math.floor(Math.sqrt(positiveTotal));
    const scoreTerm = (doc: ReturnType<typeof indexFile>, term: string) =>
        doc.frequencies.pipe(
            HashMap.get(term),
            Option.match({
                onNone: () => SCORE.initialValue,
                onSome: (tf) => {
                    const rarity = postings.pipe(HashMap.get(term), Option.match({ onNone: () => 0, onSome: (indexed) => (total <= 1 ? 1 : Math.log(total / HashSet.size(indexed)) / logTotal) }));
                    const weighted = FIELDS.reduce((sum, field) => (tf[field] === 0 ? sum : sum + (BM25.weights[field] * tf[field]) / (1 - BM25.b + (BM25.b * doc.lengths[field]) / average[field])), 0);
                    return { value: rarity * (weighted / (weighted + BM25.k1)), curated: rarity >= 0.5 && (tf.stem > 0 || tf.description > 0) };
                },
            }),
        );
    return {
        folder,
        files,
        search: (query: string) => {
            const bounded = query.length <= LIMITS.chars ? query : `${query.slice(0, LIMITS.chars / 2)} ${query.slice(-LIMITS.chars / 2)}`;
            const keyed = terms(total === 0 ? '' : bounded).map(
                (group) =>
                    [
                        HashSet.fromIterable(group.map(Struct.get('whole'))),
                        {
                            group,
                            hits: group
                                .flatMap(({ whole, parts }) => [whole, ...parts])
                                .reduce(
                                    (matched, term) =>
                                        postings.pipe(
                                            HashMap.get(term),
                                            Option.match({
                                                onNone: () => matched,
                                                onSome: (indexed) => (HashSet.size(indexed) > maxInformativeDf ? matched : HashSet.union(matched, indexed)),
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
                    files.pipe(
                        HashMap.get(key),
                        Option.map((doc) => ({ doc, unique, floor })),
                        Option.toArray,
                    ),
                );
            });
            const best = candidates.reduce((ranked, { doc, unique, floor }) => {
                const { score, curated } = unique.reduce(
                    (tally, { group }) => {
                        const segments = SCORE.combineAll(
                            group.values().map(({ whole, parts }) => {
                                const base = scoreTerm(doc, whole);
                                const children = SCORE.combineAll(parts.values().map((part) => scoreTerm(doc, part)));
                                return { value: Math.max(base.value, children.value / Math.max(1, parts.length)), curated: base.curated || children.curated };
                            }),
                        );
                        return segments.value === 0 ? tally : { score: tally.score + segments.value / group.length, curated: tally.curated + (segments.curated ? 1 : 0) };
                    },
                    { score: 0, curated: 0 },
                );
                const { file, description } = doc;
                const stronger = !ranked.pipe(
                    HashMap.get(file.stem),
                    Option.exists((previous) => previous.score >= score),
                );
                return curated >= minCurated && score >= floor && stronger ? HashMap.set(ranked, file.stem, { file, description, score }) : ranked;
            }, HashMap.empty<string, Pick<ReturnType<typeof indexFile>, 'file' | 'description'> & { readonly score: number }>());
            return best.pipe(HashMap.toValues, Array.sort(Order.Struct({ score: Order.flip(Order.Number), file: Order.Struct({ stem: Order.String }) })), Array.match({ onEmpty: Array.empty, onNonEmpty: (all) => all.filter((hit) => hit.score >= all[0].score / 2) }));
        },
    };
};

// --- [SERVICES] ------------------------------------------------------------------------

class RecallIndex extends Context.Service<RecallIndex>()('@rasm/dreamweave/hooks/state/recall-index/RecallIndex', {
    make: Effect.gen(function* () {
        const [fs, held] = yield* Effect.all([FileSystem.FileSystem, SynchronizedRef.make(Option.none<ReturnType<typeof buildCorpus>>())]);
        return {
            search: (folder: string, { files, query }: { readonly files: readonly TopicFile[]; readonly query: string }) =>
                SynchronizedRef.modifyEffect(held, (current) => {
                    const base = current.pipe(
                        Option.filter((corpus) => corpus.folder === folder),
                        Option.getOrElse(() => buildCorpus(folder, HashMap.empty())),
                    );
                    const sized = files.filter(({ size }) => size <= LIMITS.bytes);
                    const eligible = sized.length <= LIMITS.files ? sized : Array.take(Array.sort(sized, Order.Struct({ mtimeMs: Order.flip(Order.Number), name: Order.String })), LIMITS.files);
                    const listed = HashMap.fromIterable(eligible.values().map((file) => [file.stem, file] as const));
                    const unchanged = HashMap.filter(base.files, ({ file }) =>
                        listed.pipe(
                            HashMap.get(file.stem),
                            Option.exists((next) => next.size === file.size && next.mtimeMs === file.mtimeMs),
                        ),
                    );
                    const changed = eligible.filter((file) => !HashMap.has(unchanged, file.stem));
                    const next =
                        changed.length === 0 && HashMap.size(unchanged) === HashMap.size(base.files)
                            ? Effect.succeed(base)
                            : Effect.filterMapEffect(changed, (file) =>
                                  fs.readFileString(file.fullPath).pipe(
                                      Effect.tapError((error) => Effect.logWarning('memory file unread', Cause.fail(error))),
                                      Effect.map((raw) => [file.stem, indexFile(file, raw)] as const),
                                      Effect.result,
                                  ),
                              ).pipe(Effect.map((parsed) => buildCorpus(folder, HashMap.setMany(unchanged, parsed))));
                    return Effect.map(next, (corpus) => [corpus, Option.some(corpus)] as const);
                }).pipe(Effect.map((corpus) => corpus.search(query))),
        } as const;
    }),
}) {}

// --- [EXPORTS] -------------------------------------------------------------------------

export { RecallIndex };
