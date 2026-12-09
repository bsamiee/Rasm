import { Array, Effect, MutableHashMap, Number, Option, Order, Record, Result, Struct, UndefinedOr } from 'effect';
import { Script, ScriptWithExtensions } from 'icu';
import { TypographyError } from '#/errors';
import { CharacterSets } from '#/font/character-sets';
import type { Face } from '#/font/face';
import { Variations } from '#/font/variations';
import type { OpticalKerning } from '#/kerning/optical';
import { Profile } from '#/kerning/profile';
import { ShapedText } from '#/shaping/shaped-text';
import type { CharacterStyle } from '#/style/character';
import { BidiInfo } from '#/text/bidi';
import { Direction } from '#/text/direction';
import type { ScriptRun } from '#/text/script';
import { Span } from '#/text/span';

// --- [TYPES] ---------------------------------------------------------------------------

type Zone = readonly [low: number, high: number];
type Scales = readonly [left: number, right: number];
type Case = keyof typeof CASES;
type Units = readonly [left: string, right: string];
type Sidebearing = (left: string, right: string, scales?: Scales) => Option.Option<number>;
type Context = { readonly face: Face; readonly synthesis: typeof Face.Synthesis.Type; readonly style: CharacterStyle; readonly script: ScriptRun['code'] };
type Shaping = ReturnType<typeof Variations.font>;

// --- [CONSTANTS] -----------------------------------------------------------------------

const CASES = { lower: { reference: 'n', round: 'o', ink: 'x', metric: 'xHeight' }, upper: { reference: 'H', round: 'O', ink: 'H', metric: 'capHeight' } } as const;
const STANDARDS = Record.values(CASES).flatMap(({ reference, round }) => [[round, round] as const, [reference, round] as const, [round, reference] as const]);
const REFERENCES = Record.values(CASES).flatMap(({ reference, round }) => [reference, round]);
const UNSCALED: Scales = [1, 1];
const [GRID, SETTLE_LIMIT, GOLDEN] = [32, 256, (Math.sqrt(5) - 1) / 2] as const;
const [LETTER, UPPER, PUNCTUATION] = [/\p{L}/u, /[\p{Lu}\p{Lt}]/u, /^\p{P}$/u] as const;
const EXTENSIONS = new ScriptWithExtensions().asBorrowed;

// --- [OPERATIONS] ----------------------------------------------------------------------

const closeStep = (values: readonly number[], step: number) =>
    Array.mapAccum(values, globalThis.Number.NEGATIVE_INFINITY, (previous, x) => {
        const reached = Math.max(x, previous - step);
        return [reached, reached] as const;
    })[1];
const edge = (profile: Profile, side: 'left' | 'right', zone: Zone) =>
    EDGES.getOrInsertComputed(profile, () => new Map())
        .getOrInsertComputed(zone, () => new Map())
        .getOrInsertComputed(side, () => {
            const sign = side === 'right' ? 1 : -1;
            const raw = Array.range(Math.floor(zone[0] * profile.bandsPerEm), Math.ceil(zone[1] * profile.bandsPerEm)).map((band) => UndefinedOr.match(profile[side].get(band), { onUndefined: () => globalThis.Number.NEGATIVE_INFINITY, onDefined: (x) => sign * x }));
            const extreme = Number.ReducerMax.combineAll(raw);
            return Option.liftPredicate({ closed: closeStep(closeStep(raw, 1 / profile.bandsPerEm).toReversed(), 1 / profile.bandsPerEm).toReversed(), extreme }, () => globalThis.Number.isFinite(extreme));
        });
const EDGES = new WeakMap<Profile, Map<Zone, Map<'left' | 'right', Option.Option<{ readonly closed: readonly number[]; readonly extreme: number }>>>>();
const spacing = ([left, right]: readonly [Profile, Profile], zone: Zone) =>
    Option.map(Option.all([edge(left, 'right', zone), edge(right, 'left', zone)]), ([trailing, leading]) => {
        const nearest = Number.ReducerMax.combineAll(Array.zipWith(leading.closed, trailing.closed, (facing, inked) => facing + inked));
        return (depth: number, kerning: number) => left.advance + kerning - Math.max(nearest, leading.extreme + trailing.extreme - depth);
    });
const caseOf = (text: string): Case => (UPPER.test(text) ? 'upper' : 'lower');
const reference = (unit: string) => (LETTER.test(unit) ? CASES[caseOf(unit)].reference : unit);
const base = (unit: string) => unit.normalize('NFD').codePointAt(0) ?? 0;
const compareSide = (sides: ReadonlyMap<number, number>, unit: string) => (LETTER.test(unit) ? Option.map(Option.all([Option.fromUndefinedOr(sides.get(base(unit))), Option.fromUndefinedOr(sides.get(base(reference(unit))))]), ([side, model]) => side - model) : Option.some(0));
const sweep = (sides: Map<number, readonly { readonly units: Units; readonly offset: number }[]>, partners: ReadonlyMap<number, number>, partner: (units: Units) => string) =>
    new Map(sides.entries().map(([side, facing]) => [side, Math.sumPrecise(facing.map(({ units, offset }) => offset - (partners.get(base(partner(units))) ?? 0))) / facing.length] as const));
const height = (face: Face, font: Shaping, { metric, ink }: (typeof CASES)[Case]) => Option.orElse(font.metrics[metric], () => face.height(ink.codePointAt(0) ?? 0));
const member = (sets: Option.Option<CharacterSets['sets']>, kind: string) => (character: string) =>
    sets.pipe(
        Option.flatMap(Record.get(kind)),
        Option.exists((set) => set.has(character)),
    );
const analyze = Effect.fnUntraced(function* ({ face, font, style, script }: Context & { readonly font: Shaping }, xHeight: number) {
    const extensions = Option.map(Option.fromNullishOr(Script.tryFromStr(script)), (decoded) => EXTENSIONS.getScriptExtensionsSet(decoded.toIntegerValue()));
    const mapped = Iterator.from(face.codePoints)
        .map((codePoint) => String.fromCodePoint(codePoint))
        .toArray();
    const letters = mapped.filter((character) => LETTER.test(character) && character.normalize('NFD') === character && Option.exists(extensions, (set) => set.contains(character.codePointAt(0) ?? 0)));
    const tags = style.language.pipe(
        Option.map((tag) => new Intl.Locale(tag, { script }).toString()),
        Option.toArray,
        Array.append(new Intl.Locale('und', { script }).maximize().toString()),
    );
    const found = yield* Effect.findFirstFilter(tags, (tag) =>
        CharacterSets.exemplars(tag).pipe(
            Effect.map(Struct.get('sets')),
            Effect.option,
            Effect.map((sets) => (letters.some(member(sets, 'main')) ? Result.succeed({ language: tag, sets }) : Result.failVoid)),
        ),
    );
    const { language, sets } = Option.getOrElse(found, () => ({ language: Array.lastNonEmpty(tags), sets: Option.none() }));
    const characters = Array.union(REFERENCES, [...letters.filter(member(sets, 'main')), ...mapped.filter((character) => PUNCTUATION.test(character) && member(sets, 'punctuation')(character))]);
    const profiles = new Map<number, Map<string, Profile>>();
    const profile = (text: string, scale = 1) => profiles.getOrInsertComputed(scale, () => new Map()).getOrInsertComputed(text, () => Profile.of(ShapedText.of(font, ShapedText.Run.make({ text }), style), font, { scale }));
    const zones = Record.map(CASES, (row) =>
        Option.map(height(face, font, row), (top): Zone => {
            const { left, bandsPerEm } = profile(row.round);
            const ems = [...left.keys()].map((band) => band / bandsPerEm);
            return [Math.min(0, ...ems), Math.max(top, ...ems)];
        }),
    );
    const kernings = new Map<string, Map<string, number>>();
    const readStated = (first: string, second: string) =>
        kernings.getOrInsertComputed(first, () => new Map()).getOrInsertComputed(second, () => ShapedText.measureKerning(font, ShapedText.Run.make({ text: `${first}${second}` }), style)(Span.make({ start: 0, end: first.length }), Span.make({ start: first.length, end: first.length + second.length })) / style.size);
    const measure = (units: Units, actual: readonly [Profile, Profile], [leftScale, rightScale]: Scales = UNSCALED) => {
        const kind = caseOf(units.join(''));
        const [model, modelled] = [reference(units[0]), reference(units[1])];
        return zones[kind].pipe(
            Option.flatMap((zone) => Option.all([spacing(actual, zone), spacing([profile(model, leftScale), profile(modelled, rightScale)], zone)])),
            Option.map(([spaced, target]) => ({ kind, offset: (depth: number) => spaced(depth, 0) - target(depth, readStated(model, modelled)) })),
        );
    };
    const pairs = Array.cartesian(characters, characters)
        .filter((units) => LETTER.test(units.join('')))
        .map((units) => ({ units, stated: readStated(...Direction.toVisual(BidiInfo.base(units.join('')), ...units)) }));
    const [rows, loose] = Array.partition(
        Array.filterMap(pairs, ({ units, stated }) => Option.match(measure(units, [profile(units[0]), profile(units[1])]), { onNone: () => Result.failVoid, onSome: ({ kind, offset }) => Result.succeed({ units, kind, stated, offset }) })),
        (row) => (row.stated !== 0 || STANDARDS.some(([left, right]) => left === row.units[0] && right === row.units[1]) ? Result.succeed(row) : Result.fail(row)),
    );
    const unkerned = loose.filter(({ units }) => units.every((unit) => LETTER.test(unit)));
    const kerned = pairs.filter(({ stated }) => stated !== 0);
    const solvedSides = new Map<number, Record.ReadonlyRecord<Case, Sidebearing>>();
    const sidebearing = (depth: number) =>
        solvedSides.getOrInsertComputed(depth, () =>
            Record.map(CASES, (_, kind): Sidebearing => {
                const offsets = unkerned.filter((row) => row.kind === kind).map((row) => ({ units: row.units, offset: row.offset(depth) }));
                const [byRight, byLeft] = [Map.groupBy(offsets, ({ units }) => base(units[0])), Map.groupBy(offsets, ({ units }) => base(units[1]))];
                const settle = (lefts: ReadonlyMap<number, number>, step = 0): readonly [ReadonlyMap<number, number>, ReadonlyMap<number, number>] => {
                    const rights = sweep(byRight, lefts, ([, right]) => right);
                    const next = sweep(byLeft, rights, ([left]) => left);
                    return step >= SETTLE_LIMIT || next.entries().every(([side, value]) => Math.abs(value - (lefts.get(side) ?? 0)) < 1 / face.unitsPerEm) ? [rights, next] : settle(next, step + 1);
                };
                const [rights, lefts] = settle(new Map());
                return (left, right, [leftScale, rightScale] = UNSCALED) =>
                    Option.map(
                        Option.all([
                            compareSide(rights, left),
                            compareSide(lefts, right),
                            LETTER.test(left) && LETTER.test(right) ? Option.zipWith(Option.fromUndefinedOr(rights.get(base(reference(left)))), Option.fromUndefinedOr(lefts.get(base(reference(right)))), (model, modelled) => model + modelled) : Option.some(0),
                        ]),
                        ([trailing, leading, model]) => leftScale * trailing + rightScale * leading + model,
                    );
            }),
        );
    const fits = new Map<number, { readonly scale: number; readonly error: number }>();
    const fitted = (depth: number) =>
        fits.getOrInsertComputed(depth, () => {
            const interactions = Array.filterMap(rows, ({ units, kind, stated, offset }) => Option.match(sidebearing(depth)[kind](...units), { onNone: () => Result.failVoid, onSome: (sides) => Result.succeed({ stated, interaction: sides - offset(depth) }) }));
            const scale = Option.match(Number.divide(Math.sumPrecise(interactions.map(({ stated, interaction }) => stated * interaction)), Math.sumPrecise(interactions.map(({ interaction }) => interaction ** 2))), { onNone: () => 0, onSome: Number.clamp({ minimum: 0, maximum: 1 }) });
            return { scale, error: Option.getOrElse(Number.divide(Math.sumPrecise(interactions.map(({ stated, interaction }) => (stated - scale * interaction) ** 2)), interactions.length), () => 0) };
        });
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
    const floor = Number.ReducerMin.combineAll([0, ...kerned.map(({ units: [left, right], stated }) => Number.ReducerMin.combineAll(Profile.measureGaps(profile(left), profile(right), { following: 'right', rise: 0 }).values()) + stated)]);
    return {
        language,
        pairs: kerned.length,
        own,
        kern: (solved: Option.Option.Value<typeof own>) => {
            const sides = sidebearing(solved.depth);
            return (pair: { readonly text: string; readonly preceding: { readonly span: Span }; readonly following: { readonly span: Span }; readonly left: Profile; readonly right: Profile; readonly side: 'left' | 'right'; readonly stated: number; readonly scale: number }) =>
                Option.all([Array.last(Span.graphemes(pair.text, pair.preceding.span)), Array.head(Span.graphemes(pair.text, pair.following.span))]).pipe(
                    Option.map(([last, first]) => (pair.side === 'right' ? { units: [last.slice(pair.text), first.slice(pair.text)] as const, scales: [pair.scale, 1] as const } : { units: [first.slice(pair.text), last.slice(pair.text)] as const, scales: [1, pair.scale] as const })),
                    Option.filter(({ units }) => pair.stated === 0 && LETTER.test(units.join(''))),
                    Option.flatMap(({ units, scales }) =>
                        Option.flatMap(measure(units, [pair.left, pair.right], scales), ({ kind, offset }) =>
                            Option.map(sides[kind](...units, scales), (sidebearings) => {
                                const kerning = Number.clamp(solved.scale * (sidebearings - offset(solved.depth)), { minimum: floor - Number.ReducerMin.combineAll(Profile.measureGaps(pair.left, pair.right, { following: pair.side, rise: 0 }).values()), maximum: 0 });
                                return { kerning: Math.abs(kerning) < solved.residual ? 0 : kerning, rise: 0 };
                            }),
                        ),
                    ),
                );
        },
    };
});
const ANALYSES = new WeakMap<Face, MutableHashMap.MutableHashMap<Omit<Context, 'face'>, Effect.Success<ReturnType<typeof analyze>>>>();

// --- [COMPOSITION] ---------------------------------------------------------------------

const LetterKerning = {
    units: Span.graphemes,
    separators: /^$/u,
    calibrate: ({ settings, face, ...subject }: Context & { readonly settings: Pick<OpticalKerning, 'prior'> }) =>
        face.monospace
            ? Effect.succeed({ fit: Option.none(), kern: () => Option.none() })
            : Effect.gen(function* () {
                  yield* Effect.when(TypographyError.of({ _tag: 'Unsupported' }, `optical kerning references of ${face.name()}`), Effect.succeed(!REFERENCES.every((letter) => face.covers(letter))));
                  const font = Variations.font(face, subject.style, subject.synthesis);
                  const xHeight = yield* Effect.fromOption(height(face, font, CASES.lower), () => TypographyError.of({ _tag: 'Unsupported' }, `x-height of ${face.name()}`));
                  const analyses = ANALYSES.getOrInsertComputed(face, MutableHashMap.empty);
                  const analysis = yield* analyses.pipe(
                      MutableHashMap.get(subject),
                      Option.match({
                          onSome: Effect.succeed,
                          onNone: () => Effect.tap(analyze({ face, font, ...subject }, xHeight), (made) => Effect.sync(() => MutableHashMap.set(analyses, subject, made))),
                      }),
                  );
                  const solved = yield* Effect.fromOption(
                      Option.orElse(analysis.own, () => Option.map(settings.prior, (prior) => ({ ...prior, depth: prior.depth * xHeight }))),
                      () => TypographyError.of({ _tag: 'Unsupported' }, `kerned pairs of ${face.name()}`),
                  );
                  return { fit: Option.some({ language: analysis.language, pairs: analysis.pairs, ...solved, depth: solved.depth / xHeight }), kern: analysis.kern(solved) };
              }),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { LetterKerning };
