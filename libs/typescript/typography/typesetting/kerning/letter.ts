import { Script, ScriptWithExtensions } from '@rasm/icu/icu4x';
import { Array, Cache, Duration, Effect, Exit, Filter, Function, Iterable, Number, Option, Order, Record, Result, Struct, UndefinedOr } from 'effect';
import { TypesettingError } from '#/errors';
import { CharacterSets } from '#/font/character-sets';
import type { FontFace } from '#/font/face';
import type { FontInstance } from '#/font/instance';
import { KerningProfile } from '#/kerning/profile';
import type { CharacterStyle } from '#/style/character';
import { BidiLevels } from '#/text/bidi-levels';
import { TextDirection } from '#/text/direction';
import { Span } from '#/text/span';

// --- [VALUES] --------------------------------------------------------------------------

const CASES = { lower: { reference: 'n', round: 'o', ink: 0x78, metric: 'xHeight' }, upper: { reference: 'H', round: 'O', ink: 0x48, metric: 'capHeight' } } as const;
const STANDARDS = new Set(Record.values(CASES).flatMap(({ reference, round }) => [`${round}${round}`, `${reference}${round}`, `${round}${reference}`]));
const REFERENCES = Record.values(CASES).flatMap(({ reference, round }) => [reference, round]);
const GOLDEN = (Math.sqrt(5) - 1) / 2;
const LETTER = /\p{L}/v;
const UPPER = /[\p{Lt}\p{Lu}]/v;
const PUNCTUATION = /^\p{P}$/v;
const EXTENSIONS = new ScriptWithExtensions().asBorrowed;

// --- [TYPES] ---------------------------------------------------------------------------

type Zone = readonly [low: number, high: number];
type Unit = { readonly text: string; readonly profile: KerningProfile; readonly scale: number };
type Context = Pick<FontInstance, 'character' | 'synthesis'> & { readonly script: string };

// --- [OPERATIONS] ----------------------------------------------------------------------

const EDGES = Record.map({ left: -1, right: 1 }, (outward, side) =>
    Function.memoize((profile: KerningProfile) =>
        Function.memoize((zone: Zone) => {
            const { combineAll, initialValue } = Number.ReducerMax;
            const recede = (reached: number, x: number) => Math.max(x, reached - 1 / profile.bandsPerEm);
            const raw = Array.range(Math.floor(zone[0] * profile.bandsPerEm), Math.ceil(zone[1] * profile.bandsPerEm)).map((band) => UndefinedOr.map(profile[side].get(band), Number.multiply(outward)) ?? initialValue);
            return Option.map(Option.liftPredicate(combineAll(raw), globalThis.Number.isFinite), (extreme) => ({ extreme, closed: Array.scanRight(Array.scan(raw, initialValue, recede), initialValue, recede) }));
        }),
    ),
);
const spacing = (left: KerningProfile, right: KerningProfile, zone: Zone) =>
    Option.zipWith(EDGES.right(left)(zone), EDGES.left(right)(zone), (trailing, leading) => {
        const nearest = Number.ReducerMax.combineAll(Array.zipWith(leading.closed, trailing.closed, Number.sum));
        return (depth: number, kerning = 0) => left.advance + kerning - Math.max(nearest, leading.extreme + trailing.extreme - depth);
    });
const caseOf = (text: string): keyof typeof CASES => (UPPER.test(text) ? 'upper' : 'lower');
const reference = (text: string) => (LETTER.test(text) ? CASES[caseOf(text)].reference : text);
const base = (text: string) => text.normalize('NFD').codePointAt(0) ?? 0;
const bearing = (sides: ReadonlyMap<number, number>, { text, scale }: Unit) => (LETTER.test(text) ? Option.zipWith(Option.fromUndefinedOr(sides.get(base(text))), Option.fromUndefinedOr(sides.get(base(reference(text)))), (side, model) => ({ shift: scale * (side - model), model })) : Option.some({ shift: 0, model: 0 }));
const sweep = (sides: ReadonlyMap<number, readonly Record.ReadonlyRecord<'left' | 'right' | 'offset', number>[]>, partners: ReadonlyMap<number, number>, partner: 'left' | 'right') =>
    new Map(sides.entries().map(([side, rows]) => [side, Math.sumPrecise(rows.map((row) => row.offset - (partners.get(row[partner]) ?? 0))) / rows.length] as const));
const analyze = Effect.fnUntraced(function* (font: FontInstance, script: string) {
    const { face, character: style } = font;
    yield* REFERENCES.every((letter) => face.covers(letter)) ? Effect.void : TypesettingError.of({ _tag: 'Unsupported' }, `optical kerning references of ${face.name()}`);
    const heights = Record.map(CASES, ({ metric, ink }) => Option.orElse(font.metrics[metric], () => font.height(ink)));
    const xHeight = yield* Effect.fromOption(heights.lower, () => TypesettingError.of({ _tag: 'Unsupported' }, `x-height of ${face.name()}`));
    const extensions = Option.map(Option.fromNullishOr(Script.tryFromStr(script)), (decoded) => EXTENSIONS.getScriptExtensionsSet(decoded.toIntegerValue()));
    const mapped = Iterator.from(face.handle.collectUnicodes())
        .map((codePoint) => String.fromCodePoint(codePoint))
        .toArray();
    const candidates = { main: mapped.filter((character) => LETTER.test(character) && character.normalize('NFD') === character && Option.exists(extensions, (set) => set.contains(character.codePointAt(0) ?? 0))), punctuation: mapped.filter((character) => PUNCTUATION.test(character)) };
    const tags = style.language.pipe(
        Option.map((tag) => new Intl.Locale(tag, { script }).toString()),
        Option.toArray,
        Array.append(new Intl.Locale('und', { script }).maximize().toString()),
    );
    const exemplars = yield* Effect.findFirstFilter(tags, (language) =>
        CharacterSets.exemplars(language).pipe(
            Effect.map(({ sets }) => ({ language, ...Record.map(candidates, (characters, kind) => characters.filter((character) => Option.exists(Record.get(sets, kind), (set) => set.has(character)))) })),
            Effect.result,
            Effect.map(Result.filterOrFail(({ main }) => Array.isReadonlyArrayNonEmpty(main), Function.constVoid)),
        ),
    );
    const { language, main, punctuation } = Option.getOrElse(exemplars, () => ({ language: Array.lastNonEmpty(tags), main: [], punctuation: [] }));
    const profiles = new Map<number, Map<string, KerningProfile>>();
    const profile = (text: string, scale = 1) => profiles.getOrInsertComputed(scale, () => new Map()).getOrInsertComputed(text, () => KerningProfile.of(font.shape(text), { scale }));
    const zones = Record.map(CASES, ({ round }, kind) =>
        Option.map(heights[kind], (top): Zone => {
            const { left, bandsPerEm } = profile(round);
            return [Math.min(0, Number.ReducerMin.combineAll(left.keys()) / bandsPerEm), Math.max(top, Number.ReducerMax.combineAll(left.keys()) / bandsPerEm)];
        }),
    );
    const kernings = new Map<string, Map<string, number>>();
    const readStated = (first: string, second: string) => kernings.getOrInsertComputed(first, () => new Map()).getOrInsertComputed(second, () => font.kerning(`${first}${second}`)(Span.between(0, first.length), Span.between(first.length, first.length + second.length)) / style.size);
    const measure = (left: Unit, right: Unit) => {
        const kind = caseOf(`${left.text}${right.text}`);
        const model = reference(left.text);
        const modelled = reference(right.text);
        return zones[kind].pipe(
            Option.flatMap((zone) => Option.all([spacing(left.profile, right.profile, zone), spacing(profile(model, left.scale), profile(modelled, right.scale), zone)])),
            Option.map(([pairSpacing, targetSpacing]) => ({ kind, offset: (depth: number) => pairSpacing(depth) - targetSpacing(depth, readStated(model, modelled)) })),
        );
    };
    const units = Array.union(REFERENCES, [...main, ...punctuation]).map((text): Unit => ({ text, profile: profile(text), scale: 1 }));
    const pairs = Array.filterMap(Array.cartesian(units, units), ([left, right]) =>
        Result.map(
            Result.liftPredicate(`${left.text}${right.text}`, (text) => LETTER.test(text), Function.constVoid),
            (text) => ({ left, right, text, metricsKerning: readStated(...TextDirection.toVisual(BidiLevels.of(text).base(), left.text, right.text)) }),
        ),
    );
    const [rows, loose] = Array.partition(
        Array.getSomes(pairs.map((pair) => Option.map(measure(pair.left, pair.right), Struct.assign(pair)))),
        Filter.fromPredicate(({ metricsKerning, text }) => metricsKerning !== 0 || STANDARDS.has(text)),
    );
    const unkerned = Map.groupBy(
        loose.filter(({ left, right }) => LETTER.test(left.text) && LETTER.test(right.text)).map(({ left, right, kind, offset }) => ({ left: base(left.text), right: base(right.text), kind, offset })),
        Struct.get('kind'),
    );
    const kerned = pairs.filter(({ metricsKerning }) => metricsKerning !== 0);
    const resolution = 1 / face.unitsPerEm;
    const fit = (depth: number) => {
        const sides = Record.map(CASES, (_, kind) => {
            const offsets = (unkerned.get(kind) ?? []).map(({ left, right, offset }) => ({ left, right, offset: offset(depth) }));
            const byLeft = Map.groupBy(offsets, Struct.get('left'));
            const byRight = Map.groupBy(offsets, Struct.get('right'));
            const estimates = Iterable.unfold(new Map<number, number>(), (lefts) => {
                const rights = sweep(byLeft, lefts, 'right');
                const next = sweep(byRight, rights, 'left');
                const settled = next.entries().every(([side, value]) => Math.abs(value - (lefts.get(side) ?? 0)) < resolution);
                return Option.some([{ rights, lefts: next, settled }, next] as const);
            });
            const { rights, lefts } = Option.getOrThrow(Iterable.findFirst(estimates, Struct.get('settled')));
            return (left: Unit, right: Unit) => Option.zipWith(bearing(rights, left), bearing(lefts, right), (trailing, leading) => trailing.shift + leading.shift + (LETTER.test(left.text) && LETTER.test(right.text) ? trailing.model + leading.model : 0));
        });
        const interactions = Array.getSomes(rows.map(({ left, right, kind, metricsKerning, offset }) => Option.map(sides[kind](left, right), (sidebearings) => ({ metricsKerning, interaction: sidebearings - offset(depth) }))));
        const scale = Option.match(Number.divide(Math.sumPrecise(interactions.map(({ metricsKerning, interaction }) => metricsKerning * interaction)), Math.sumPrecise(interactions.map(({ interaction }) => interaction ** 2))), { onNone: () => 0, onSome: Number.clamp({ minimum: 0, maximum: 1 }) });
        return { sides, scale, error: Option.getOrElse(Number.divide(Math.sumPrecise(interactions.map(({ metricsKerning, interaction }) => (metricsKerning - scale * interaction) ** 2)), interactions.length), () => 0) };
    };
    const fits = new Map<number, ReturnType<typeof fit>>();
    const fitAt = (depth: number) => fits.getOrInsertComputed(depth, fit);
    const refine = (low: number, high: number): number => {
        const inner = high - GOLDEN * (high - low);
        const outer = low + GOLDEN * (high - low);
        return high - low <= resolution ? (low + high) / 2 : refine(...(fitAt(inner).error <= fitAt(outer).error ? ([low, outer] as const) : ([inner, high] as const)));
    };
    const own = Option.map(Array.head(kerned), () => {
        const intervals = Math.max(1, Math.ceil(Math.sqrt(xHeight / resolution)));
        const depthAt = (index: number) => (index * xHeight) / intervals;
        const best = Array.min(
            Array.range(0, intervals),
            Order.mapInput(Order.Number, (index: number) => fitAt(depthAt(index)).error),
        );
        const depth = refine(depthAt(Math.max(0, best - 1)), depthAt(Math.min(intervals, best + 1)));
        const { scale, error } = fitAt(depth);
        return { depth, scale, residual: Math.sqrt(error) };
    });
    const floor = Number.ReducerMin.combineAll([0, ...kerned.map(({ left, right, metricsKerning }) => Number.ReducerMin.combineAll(KerningProfile.measureGaps(left.profile, right.profile, { following: 'right', rise: 0 }).values()) + metricsKerning)]);
    return {
        xHeight,
        language,
        pairs: kerned.length,
        own,
        kern: (solved: Option.Option.Value<typeof own>) => {
            const { sides } = fitAt(solved.depth);
            return (pair: { readonly text: string; readonly preceding: { readonly span: Span }; readonly following: { readonly span: Span }; readonly left: KerningProfile; readonly right: KerningProfile; readonly side: 'left' | 'right'; readonly metricsKerning: number; readonly scale: number }) =>
                Option.all([Array.last(Span.graphemes(pair.text, pair.preceding.span)), Array.head(Span.graphemes(pair.text, pair.following.span))]).pipe(
                    Option.map(([last, first]) => Record.map(Struct.pick(pair, ['left', 'right']), (facing, side): Unit => ({ profile: facing, ...(side === pair.side ? { text: first.slice(pair.text), scale: 1 } : { text: last.slice(pair.text), scale: pair.scale }) }))),
                    Option.filter(({ left, right }) => pair.metricsKerning === 0 && LETTER.test(`${left.text}${right.text}`)),
                    Option.flatMap(({ left, right }) =>
                        Option.flatMap(measure(left, right), ({ kind, offset }) =>
                            Option.map(sides[kind](left, right), (sidebearings) => {
                                const kerning = Number.clamp(solved.scale * (sidebearings - offset(solved.depth)), { minimum: floor - Number.ReducerMin.combineAll(KerningProfile.measureGaps(pair.left, pair.right, { following: pair.side, rise: 0 }).values()), maximum: 0 });
                                return { kerning: Math.abs(kerning) < solved.residual ? 0 : kerning, rise: 0 };
                            }),
                        ),
                    ),
                );
        },
    };
});

const ANALYSES = Function.memoize((face: FontFace) => Effect.runSync(Cache.makeWith(({ character, synthesis, script }: Context) => analyze(face.at(character, synthesis), script), { capacity: Infinity, timeToLive: (exit) => (Exit.isSuccess(exit) ? Duration.infinity : Duration.zero) })));
const solve = Effect.fnUntraced(function* ({ face, prior, ...subject }: Context & Extract<CharacterStyle['kerning'], { readonly _tag: 'Optical' }> & { readonly face: FontFace }) {
    const { xHeight, language, pairs, own, kern } = yield* Cache.get(ANALYSES(face), Struct.pick(subject, ['character', 'synthesis', 'script']));
    const scaledPrior = Option.map(prior, (fit) => ({ ...fit, depth: fit.depth * xHeight }));
    const solved = yield* Effect.fromOption(
        Option.orElse(own, () => scaledPrior),
        () => TypesettingError.of({ _tag: 'Unsupported' }, `kerned pairs of ${face.name()}`),
    );
    return { fit: Option.some({ language, pairs, ...solved, depth: solved.depth / xHeight }), kern: kern(solved) };
});

const LetterKerning = { units: Span.graphemes, separators: /^$/v, calibrate: (context: Parameters<typeof solve>[0]) => (context.face.monospace ? Effect.succeed({ fit: Option.none(), kern: () => Option.none() }) : solve(context)) };

// --- [EXPORTS] -------------------------------------------------------------------------

export { LetterKerning };
