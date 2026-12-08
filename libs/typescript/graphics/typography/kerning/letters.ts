import { Array, Effect, Number, Option, Order, Record, Result, Struct, UndefinedOr } from 'effect';
import { ExemplarCharacters, Locale, Script, ScriptWithExtensions } from 'icu';
import { TypographyError } from '#/errors';
import type { Face } from '#/font/face';
import type { OpticalKerning } from '#/kerning/optical';
import { Profile } from '#/kerning/profile';
import { ShapedText } from '#/shaping/shaped-text';
import type { CharacterStyle } from '#/style/character';
import type { ScriptRun } from '#/text/script';
import { Span } from '#/text/span';

// --- [TYPES] ---------------------------------------------------------------------------

type Zone = readonly [low: number, high: number];
type Scales = readonly [left: number, right: number];
type Case = keyof typeof CASES;
type Edge = { readonly closed: readonly number[]; readonly extreme: number };
type EdgeOf = (profile: Profile, side: 'left' | 'right', zone: Zone) => Option.Option<Edge>;
type OffsetRow = { readonly first: string; readonly second: string; readonly offset: number };
type Sidebearing = (first: string, second: string, scales?: Scales) => Option.Option<number>;
type Pair = { readonly text: string; readonly preceding: { readonly span: Span }; readonly following: { readonly span: Span }; readonly left: Profile; readonly right: Profile; readonly side: 'left' | 'right'; readonly stated: number; readonly scale: number };
type Kerned = { readonly kerning: number; readonly rise: number };
type Context = { readonly face: Face; readonly script: ScriptRun['code']; readonly language: CharacterStyle['language'] };

// --- [CONSTANTS] -----------------------------------------------------------------------

const CASES = { lower: { reference: 'n', round: 'o', ink: 'x', metric: 'xHeight' }, upper: { reference: 'H', round: 'O', ink: 'H', metric: 'capHeight' } } as const;
const STANDARDS = Record.values(CASES).flatMap(({ reference, round }) => [[round, round] as const, [reference, round] as const, [round, reference] as const]);
const REFERENCES = Record.values(CASES).flatMap(({ reference, round }) => [reference, round]);
const UNSCALED: Scales = [1, 1];
const [GRID, SETTLE_LIMIT, GOLDEN] = [32, 256, (Math.sqrt(5) - 1) / 2] as const;
const [LETTER, UPPER, PUNCTUATION] = [/\p{L}/u, /[\p{Lu}\p{Lt}]/u, /^\p{P}$/u] as const;
const EXTENSIONS = new ScriptWithExtensions().asBorrowed;

// --- [OPERATIONS] ----------------------------------------------------------------------

const minGap = (gaps: ReadonlyMap<number, number>) => Array.match([...gaps.values()], { onEmpty: () => globalThis.Number.POSITIVE_INFINITY, onNonEmpty: Array.min(Order.Number) });
const closeStep = (values: readonly number[], step: number) =>
    Array.mapAccum(values, globalThis.Number.NEGATIVE_INFINITY, (previous, x) => {
        const reached = Math.max(x, previous - step);
        return [reached, reached] as const;
    })[1];
const edge: EdgeOf = (profile, side, zone) => {
    const sign = side === 'right' ? 1 : -1;
    const step = 1 / profile.bandsPerEm;
    const raw = Array.range(Math.floor(zone[0] * profile.bandsPerEm), Math.ceil(zone[1] * profile.bandsPerEm)).map((band) => UndefinedOr.match(profile[side].get(band), { onUndefined: () => globalThis.Number.NEGATIVE_INFINITY, onDefined: (x) => sign * x }));
    const extreme = Array.match(raw, { onEmpty: () => globalThis.Number.NEGATIVE_INFINITY, onNonEmpty: Array.max(Order.Number) });
    return Option.liftPredicate({ closed: closeStep(closeStep(raw, step).toReversed(), step).toReversed(), extreme }, () => globalThis.Number.isFinite(extreme));
};
const spacing = ([left, right]: readonly [Profile, Profile], zone: Zone, edgeOf: EdgeOf = edge) =>
    Option.map(Option.all([edgeOf(left, 'right', zone), edgeOf(right, 'left', zone)]), ([trailing, leading]) => {
        const nearest = Array.match(
            Array.zipWith(leading.closed, trailing.closed, (facing, inked) => facing + inked),
            { onEmpty: () => globalThis.Number.NEGATIVE_INFINITY, onNonEmpty: Array.max(Order.Number) },
        );
        return (depth: number, kerning: number) => left.advance + kerning - Math.max(nearest, leading.extreme + trailing.extreme - depth);
    });
const reference = (unit: string) => Option.match(Option.fromNullishOr(LETTER.exec(unit)?.[0]), { onNone: () => unit, onSome: (letter) => (UPPER.test(letter) ? CASES.upper.reference : CASES.lower.reference) });
const caseOf = (text: string): Case => (UPPER.test(text) ? 'upper' : 'lower');
const base = (unit: string) => unit.normalize('NFD').codePointAt(0) ?? 0;
const compareSide = (sides: ReadonlyMap<number, number>, unit: string) => (LETTER.test(unit) ? Option.map(Option.all([Option.fromUndefinedOr(sides.get(base(unit))), Option.fromUndefinedOr(sides.get(base(reference(unit))))]), ([side, model]) => side - model) : Option.some(0));
const sweep = (sides: Map<number, readonly OffsetRow[]>, partners: ReadonlyMap<number, number>, partner: (row: OffsetRow) => string) => new Map(sides.entries().map(([side, facing]) => [side, Math.sumPrecise(facing.map((row) => row.offset - (partners.get(base(partner(row))) ?? 0))) / facing.length] as const));
const height = (face: Face, { metric, ink }: (typeof CASES)[Case]) => Option.orElse(face.metrics[metric], () => face.height(ink.codePointAt(0) ?? 0));
const analyze = ({ face, script, language }: Context, xHeight: number) => {
    const extensions = Option.map(Option.fromNullishOr(Script.tryFromStr(script)), (decoded) => EXTENSIONS.getScriptExtensionsSet(decoded.toIntegerValue()));
    const mapped = Iterator.from(face.font.face.collectUnicodes())
        .map((codePoint) => String.fromCodePoint(codePoint))
        .toArray();
    const letters = mapped.filter((character) => LETTER.test(character) && character.normalize('NFD') === character && Option.exists(extensions, (set) => set.contains(character.codePointAt(0) ?? 0)));
    const locales = language.pipe(
        Option.map((tag) => new Intl.Locale(tag, { script })),
        Option.toArray,
        Array.append(new Intl.Locale('und', { script }).maximize()),
        Array.map((locale) => {
            const main = ExemplarCharacters.createMain(Locale.fromString(locale.toString()));
            return { locale, holds: (letter: string) => main.containsStr(letter) || main.containsStr(letter.toLocaleLowerCase(locale)) };
        }),
    );
    const exemplars = Option.getOrElse(
        Array.findFirst(locales, ({ holds }) => letters.some(holds)),
        () => Array.lastNonEmpty(locales),
    );
    const punctuation = ExemplarCharacters.createPunctuation(Locale.fromString(exemplars.locale.toString()));
    const characters = Array.union(REFERENCES, [...letters.filter(exemplars.holds), ...mapped.filter((character) => PUNCTUATION.test(character) && punctuation.containsStr(character))]);
    const profiles = new Map<number, Map<string, Profile>>();
    const profile = (text: string, scale = 1) => profiles.getOrInsertComputed(scale, () => new Map()).getOrInsertComputed(text, () => Profile.of(ShapedText.of(face, ShapedText.Run.make({ text })), face, { scale }));
    const zones = Record.map(CASES, (row) =>
        Option.map(height(face, row), (top): Zone =>
            Option.match(Option.liftPredicate([...profile(row.round).left.keys()], Array.isArrayNonEmpty), { onNone: () => [0, top], onSome: (bands) => [Math.min(0, Array.min(bands, Order.Number) / face.unitsPerEm), Math.max(top, Array.max(bands, Order.Number) / face.unitsPerEm)] }),
        ),
    );
    const kernings = new Map<string, Map<string, number>>();
    const readStated = (first: string, second: string) =>
        kernings.getOrInsertComputed(first, () => new Map()).getOrInsertComputed(second, () => ShapedText.measureKerning(face, ShapedText.Run.make({ text: `${first}${second}` }))(Span.make({ start: 0, end: first.length }), Span.make({ start: first.length, end: first.length + second.length })));
    const pairs = Array.cartesian(characters, characters).filter(([first, second]) => LETTER.test(`${first}${second}`));
    const kerned = pairs.filter(([first, second]) => readStated(first, second) !== 0);
    const edges = new Map<Profile, Map<'left' | 'right', Map<Zone, Option.Option<Edge>>>>();
    const edgeOf: EdgeOf = (unit, side, zone) =>
        edges
            .getOrInsertComputed(unit, () => new Map())
            .getOrInsertComputed(side, () => new Map())
            .getOrInsertComputed(zone, () => edge(unit, side, zone));
    const references = new Map<Profile, Map<Profile, Option.Option<(depth: number, kerning: number) => number>>>();
    const measureModel = ([first, second]: readonly [string, string], zone: Zone, [leftScale, rightScale]: Scales = UNSCALED) => {
        const [model, modelled] = [reference(first), reference(second)];
        const [left, right] = [profile(model, leftScale), profile(modelled, rightScale)];
        const spaced = references.getOrInsertComputed(left, () => new Map()).getOrInsertComputed(right, () => spacing([left, right], zone, edgeOf));
        return Option.map(spaced, (at) => (depth: number) => at(depth, readStated(model, modelled)));
    };
    const measure = ([first, second]: readonly [string, string]) => {
        const kind = caseOf(`${first}${second}`);
        return zones[kind].pipe(
            Option.flatMap((zone) => Option.all([spacing([profile(first), profile(second)], zone, edgeOf), measureModel([first, second], zone)])),
            Option.match({ onNone: () => Result.failVoid, onSome: ([actual, target]) => Result.succeed({ first, second, kind, kerning: readStated(first, second), offset: (depth: number) => actual(depth, 0) - target(depth) }) }),
        );
    };
    const rows = Array.filterMap(
        Array.dedupeWith([...STANDARDS, ...kerned], ([a, b], [c, d]) => a === c && b === d),
        measure,
    );
    const unkerned = Array.filterMap(
        pairs.filter(([first, second]) => LETTER.test(first) && LETTER.test(second) && readStated(first, second) === 0 && !STANDARDS.some(([a, b]) => a === first && b === second)),
        measure,
    );
    const solvedSides = new Map<number, Record.ReadonlyRecord<Case, Sidebearing>>();
    const sidebearing = (depth: number) =>
        solvedSides.getOrInsertComputed(depth, () =>
            Record.map(CASES, (_, kind): Sidebearing => {
                const offsets = unkerned.filter((row) => row.kind === kind).map((row) => ({ ...row, offset: row.offset(depth) }));
                const [byRight, byLeft] = [Map.groupBy(offsets, ({ first }) => base(first)), Map.groupBy(offsets, ({ second }) => base(second))];
                const settle = (left: ReadonlyMap<number, number>, step = 0): readonly [ReadonlyMap<number, number>, ReadonlyMap<number, number>] => {
                    const right = sweep(byRight, left, Struct.get('second'));
                    const next = sweep(byLeft, right, Struct.get('first'));
                    const stopped = step >= SETTLE_LIMIT || next.values().some((value) => !globalThis.Number.isFinite(value)) || next.entries().every(([side, value]) => Math.abs(value - (left.get(side) ?? 0)) < 1 / face.unitsPerEm);
                    return stopped ? [right, next] : settle(next, step + 1);
                };
                const [right, left] = settle(new Map());
                return (first, second, [leftScale, rightScale] = UNSCALED) =>
                    Option.map(
                        Option.all([
                            compareSide(right, first),
                            compareSide(left, second),
                            LETTER.test(first) && LETTER.test(second) ? Option.zipWith(Option.fromUndefinedOr(right.get(base(reference(first)))), Option.fromUndefinedOr(left.get(base(reference(second)))), (model, modelled) => model + modelled) : Option.some(0),
                        ]),
                        ([trailing, leading, model]) => leftScale * trailing + rightScale * leading + model,
                    );
            }),
        );
    const fit = (depth: number) => {
        const interactions = Array.filterMap(rows, ({ first, second, kind, kerning, offset }) => Option.match(sidebearing(depth)[kind](first, second), { onNone: () => Result.failVoid, onSome: (sides) => Result.succeed({ kerning, interaction: sides - offset(depth) }) }));
        const scale = Option.match(Number.divide(Math.sumPrecise(interactions.map(({ kerning, interaction }) => kerning * interaction)), Math.sumPrecise(interactions.map(({ interaction }) => interaction ** 2))), { onNone: () => 0, onSome: Number.clamp({ minimum: 0, maximum: 1 }) });
        return { scale, error: Option.getOrElse(Number.divide(Math.sumPrecise(interactions.map(({ kerning, interaction }) => (kerning - scale * interaction) ** 2)), interactions.length), () => 0) };
    };
    const errors = new Map<number, ReturnType<typeof fit>>();
    const fitted = (depth: number) => errors.getOrInsertComputed(depth, () => fit(depth));
    const refine = (low: number, high: number): number => {
        const [inner, outer] = [high - GOLDEN * (high - low), low + GOLDEN * (high - low)];
        return high - low <= 1 / face.unitsPerEm ? (low + high) / 2 : refine(...(fitted(inner).error <= fitted(outer).error ? ([low, outer] as const) : ([inner, high] as const)));
    };
    const depths = Array.makeBy(GRID + 1, (index) => (index * xHeight) / GRID);
    const own = Option.map(Option.liftPredicate(kerned, Array.isArrayNonEmpty), () => {
        const best = Array.min(
            Array.range(0, GRID),
            Order.mapInput(Order.Number, (index: number) => fitted(Array.getUnsafe(depths, index)).error),
        );
        const depth = refine(Array.getUnsafe(depths, Math.max(0, best - 1)), Array.getUnsafe(depths, Math.min(GRID, best + 1)));
        const { scale, error } = fitted(depth);
        return { depth, scale, residual: Math.sqrt(error) };
    });
    const floor = Array.min([0, ...kerned.map(([first, second]) => minGap(Profile.measureGaps(profile(first), profile(second), { following: 'right', rise: 0 })) + readStated(first, second))], Order.Number);
    return {
        language: exemplars.locale.toString(),
        pairs: kerned.length,
        own,
        kern: (solved: Option.Option.Value<typeof own>) => {
            const { depth } = solved;
            const sides = sidebearing(depth);
            return ({ text, preceding, following, left, right, side, stated, scale }: Pair): Option.Option<Kerned> => {
                const [leading, trailing] = side === 'right' ? [preceding.span.slice(text), following.span.slice(text)] : [following.span.slice(text), preceding.span.slice(text)];
                const scales: Scales = side === 'right' ? [scale, 1] : [1, scale];
                const kind = caseOf(`${leading}${trailing}`);
                return Option.filter(zones[kind], () => LETTER.test(`${leading}${trailing}`) && stated === 0).pipe(
                    Option.flatMap((zone) => Option.all([measureModel([leading, trailing], zone, scales), spacing([left, right], zone), sides[kind](leading, trailing, scales)])),
                    Option.map(([target, actual, sidebearings]) => {
                        const kerning = Number.clamp(solved.scale * (target(depth) + sidebearings - actual(depth, 0)), { minimum: floor - minGap(Profile.measureGaps(left, right, { following: side, rise: 0 })), maximum: 0 });
                        return { kerning: Math.abs(kerning) < solved.residual ? 0 : kerning, rise: 0 };
                    }),
                );
            };
        },
    };
};
const ANALYSES = new WeakMap<Face, Map<ScriptRun['code'], Map<string | undefined, ReturnType<typeof analyze>>>>();

// --- [COMPOSITION] ---------------------------------------------------------------------

const LetterKerning = {
    units: Span.graphemes,
    separators: /^$/u,
    calibrate: ({
        face,
        script,
        language,
        settings,
    }: Context & { readonly settings: Pick<OpticalKerning, 'prior'> }): Effect.Effect<{ readonly fit: Option.Option<{ readonly language: string; readonly pairs: number } & Option.Option.Value<OpticalKerning['prior']>>; readonly kern: (pair: Pair) => Option.Option<Kerned> }, TypographyError> =>
        face.monospace
            ? Effect.succeed({ fit: Option.none(), kern: () => Option.none() })
            : Effect.gen(function* () {
                  yield* Effect.when(TypographyError.unsupported(`optical kerning references of ${face.name()}`), Effect.succeed(!REFERENCES.every((letter) => face.covers(letter))));
                  const xHeight = yield* Effect.fromOption(height(face, CASES.lower), () => TypographyError.unsupported(`x-height of ${face.name()}`));
                  const analysis = ANALYSES.getOrInsertComputed(face, () => new Map())
                      .getOrInsertComputed(script, () => new Map())
                      .getOrInsertComputed(Option.getOrUndefined(language), () => analyze({ face, script, language }, xHeight));
                  const solved = yield* Effect.fromOption(
                      Option.orElse(analysis.own, () => Option.map(settings.prior, (prior) => ({ ...prior, depth: prior.depth * xHeight }))),
                      () => TypographyError.unsupported(`kerned pairs of ${face.name()}`),
                  );
                  return { fit: Option.some({ language: analysis.language, pairs: analysis.pairs, ...solved, depth: solved.depth / xHeight }), kern: analysis.kern(solved) };
              }),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { LetterKerning };
