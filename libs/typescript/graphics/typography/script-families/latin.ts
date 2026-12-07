import { Array, Effect, Number, Option, Order, Record, Result, UndefinedOr } from 'effect';
import type { Face } from '#/font/face';
import type { ScriptKerning } from '#/script-families/kerning';
import { Profile } from '#/shaping/profile';
import { ShapedText } from '#/shaping/shaped-text';
import { Span } from '#/text/span';

// --- [TYPES] ---------------------------------------------------------------------------

type Calibration = Effect.Success<ReturnType<ScriptKerning['calibrate']>>;
type Zone = readonly [low: number, high: number];
type Scales = readonly [left: number, right: number];

// --- [CONSTANTS] -----------------------------------------------------------------------

const STANDARDS = [
    ['o', 'o'],
    ['n', 'o'],
    ['o', 'n'],
    ['O', 'O'],
    ['H', 'O'],
    ['O', 'H'],
] as const;
const CASES = { lower: { reference: 'n', round: 'o', height: 'x', metric: 'xHeight' }, upper: { reference: 'H', round: 'O', height: 'H', metric: 'capHeight' } } as const;
const CANDIDATES = [...Array.range(0x21, 0x7e), ...Array.range(0xc0, 0x1_7f), ...Array.range(0x20_18, 0x20_1f)].map((point) => String.fromCodePoint(point)).filter((character) => /[\p{L}\p{P}]/u.test(character) && character.normalize('NFD') === character);
const PRIOR = { depth: 0.56, scale: 0.62, residual: 0.032 } as const;
const UNSCALED: Scales = [1, 1];
const GRID = 32;
const GOLDEN = (Math.sqrt(5) - 1) / 2;
const LETTER = /\p{L}/u;
const UPPER = /[\p{Lu}\p{Lt}]/u;

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [MEASURES]

const minGap = (gaps: ReadonlyMap<number, number>) => Array.match([...gaps.values()], { onEmpty: () => globalThis.Number.POSITIVE_INFINITY, onNonEmpty: Array.min(Order.Number) });
const edge = (profile: Profile, side: 'left' | 'right', zone: Zone) => {
    const sign = side === 'right' ? 1 : -1;
    const step = 1 / profile.bandsPerEm;
    const raw = Array.range(Math.floor(zone[0] * profile.bandsPerEm), Math.ceil(zone[1] * profile.bandsPerEm)).map((band) => UndefinedOr.match(profile[side].get(band), { onUndefined: () => globalThis.Number.NEGATIVE_INFINITY, onDefined: (x) => sign * x }));
    const [, forward] = Array.mapAccum(raw, globalThis.Number.NEGATIVE_INFINITY, (previous, x) => {
        const reached = Math.max(x, previous - step);
        return [reached, reached];
    });
    const [, backward] = Array.mapAccum(forward.toReversed(), globalThis.Number.NEGATIVE_INFINITY, (previous, x) => {
        const reached = Math.max(x, previous - step);
        return [reached, reached];
    });
    const extreme = Array.match(raw, { onEmpty: () => globalThis.Number.NEGATIVE_INFINITY, onNonEmpty: Array.max(Order.Number) });
    return Option.liftPredicate({ closed: backward.toReversed(), extreme }, () => globalThis.Number.isFinite(extreme));
};
const spacing = (left: Profile, right: Profile, zone: Zone, edgeOf: typeof edge = edge) =>
    Option.map(Option.all([edgeOf(left, 'right', zone), edgeOf(right, 'left', zone)]), ([trailing, leading]) => {
        const nearest = Array.match(
            Array.zipWith(leading.closed, trailing.closed, (facing, inked) => facing + inked),
            { onEmpty: () => globalThis.Number.NEGATIVE_INFINITY, onNonEmpty: Array.max(Order.Number) },
        );
        return (depth: number, kerning: number) => left.advance + kerning - Math.max(nearest, leading.extreme + trailing.extreme - depth);
    });
const reference = (unit: string) => Option.match(Option.fromNullishOr(LETTER.exec(unit)?.[0]), { onNone: () => unit, onSome: (letter) => (UPPER.test(letter) ? CASES.upper.reference : CASES.lower.reference) });
const caseOf = (text: string): keyof typeof CASES => (UPPER.test(text) ? 'upper' : 'lower');
const base = (unit: string) => unit.normalize('NFD').codePointAt(0) ?? 0;
const compareSide = (sides: ReadonlyMap<number, number>, unit: string) => (LETTER.test(unit) ? Option.map(Option.all([Option.fromUndefinedOr(sides.get(base(unit))), Option.fromUndefinedOr(sides.get(base(reference(unit))))]), ([side, model]) => side - model) : Option.some(0));
const sidebearings = (offsets: readonly { readonly first: string; readonly second: string; readonly offset: number }[], resolution: number) => {
    const [byRight, byLeft] = [Map.groupBy(offsets, ({ first }) => base(first)), Map.groupBy(offsets, ({ second }) => base(second))];
    const sweep = (sides: Map<number, typeof offsets>, partners: ReadonlyMap<number, number>, partner: (row: (typeof offsets)[number]) => string) =>
        new Map(sides.entries().map(([side, facing]) => [side, Math.sumPrecise(facing.map((row) => row.offset - (partners.get(base(partner(row))) ?? 0))) / facing.length] as const));
    const settle = (left: ReadonlyMap<number, number>): readonly [ReadonlyMap<number, number>, ReadonlyMap<number, number>] => {
        const right = sweep(byRight, left, ({ second }) => second);
        const next = sweep(byLeft, right, ({ first }) => first);
        return next.entries().every(([side, value]) => Math.abs(value - (left.get(side) ?? 0)) < resolution) ? [right, next] : settle(next);
    };
    const [right, left] = settle(new Map());
    return (first: string, second: string, [leftScale, rightScale]: Scales = UNSCALED) =>
        Option.map(
            Option.all([compareSide(right, first), compareSide(left, second), LETTER.test(first) && LETTER.test(second) ? Option.zipWith(Option.fromUndefinedOr(right.get(base(reference(first)))), Option.fromUndefinedOr(left.get(base(reference(second)))), (model, modelled) => model + modelled) : Option.some(0)]),
            ([trailing, leading, model]) => leftScale * trailing + rightScale * leading + model,
        );
};

// --- [CALIBRATION]

const calibrate = (face: Face): Calibration => {
    const profiles = new Map<string, Profile>();
    const profile = (text: string, scale = 1) => profiles.getOrInsertComputed(`${scale}\t${text}`, () => Profile.of(ShapedText.of(face, ShapedText.Run.make({ text })), face, { scale }));
    const extent = (text: string) => Option.map(Option.liftPredicate([...profile(text).left.keys()], Array.isArrayNonEmpty), (bands) => [Array.min(bands, Order.Number) / face.unitsPerEm, Array.max(bands, Order.Number) / face.unitsPerEm] as const);
    const height = Record.map(CASES, ({ height: letter, metric }) => Option.orElse(face.metrics[metric], () => face.height(letter.codePointAt(0) ?? 0)));
    const zones = Record.map(CASES, ({ round }, kind): Option.Option<Zone> => Option.map(height[kind], (top) => Option.match(extent(round), { onNone: () => [0, top] as const, onSome: ([bottom, peak]) => [Math.min(0, bottom), Math.max(top, peak)] as const })));
    const kernings = new Map<string, number>();
    const readStated = (first: string, second: string) => kernings.getOrInsertComputed(`${first}\t${second}`, () => ShapedText.measureKerning(face, ShapedText.Run.make({ text: `${first}${second}` }))(Span.make({ start: 0, end: first.length }), Span.make({ start: first.length, end: first.length + second.length })));
    const drawn = CANDIDATES.filter((character) => face.draws(character));
    const pairs = Array.cartesian(drawn, drawn).filter(([first, second]) => LETTER.test(`${first}${second}`));
    const kerned = pairs.filter(([first, second]) => readStated(first, second) !== 0);
    const standards = STANDARDS.filter(([first, second]) => face.draws(`${first}${second}`));
    const edges = new Map<Profile, Map<string, ReturnType<typeof edge>>>();
    const edgeOf: typeof edge = (unit, side, zone) => edges.getOrInsertComputed(unit, () => new Map()).getOrInsertComputed(`${side} ${zone.join(' ')}`, () => edge(unit, side, zone));
    const references = new Map<string, ReturnType<typeof spacing>>();
    const measureModel = (first: string, second: string, zone: Zone, [leftScale, rightScale]: Scales = UNSCALED) => {
        const [model, modelled] = [reference(first), reference(second)];
        return Option.map(
            references.getOrInsertComputed(`${model}\t${modelled}\t${leftScale}\t${rightScale}`, () => spacing(profile(model, leftScale), profile(modelled, rightScale), zone, edgeOf)),
            (at) => (depth: number) => at(depth, readStated(model, modelled)),
        );
    };
    const measure = ([first, second]: readonly [string, string]) => {
        const kind = caseOf(`${first}${second}`);
        return zones[kind].pipe(
            Option.flatMap((zone) => Option.all([spacing(profile(first), profile(second), zone, edgeOf), measureModel(first, second, zone)])),
            Option.match({ onNone: () => Result.failVoid, onSome: ([actual, target]) => Result.succeed({ first, second, kind, kerning: readStated(first, second), offset: (depth: number) => actual(depth, 0) - target(depth) }) }),
        );
    };
    const rows = Array.filterMap(
        Array.dedupeWith([...standards, ...kerned], ([a, b], [c, d]) => a === c && b === d),
        measure,
    );
    const unkerned = Array.filterMap(
        pairs.filter(([first, second]) => LETTER.test(first) && LETTER.test(second) && readStated(first, second) === 0 && !standards.some(([a, b]) => a === first && b === second)),
        measure,
    );
    const unkernedCases = Record.map(CASES, (_, kind) => unkerned.filter((row) => row.kind === kind));
    const errors = new Map<number, { readonly error: number; readonly scale: number; readonly sidebearing: Record.ReadonlyRecord<keyof typeof CASES, ReturnType<typeof sidebearings>> }>();
    const fit = (depth: number, prior?: number) =>
        errors.getOrInsertComputed(depth, () => {
            const sidebearing = Record.map(unkernedCases, (offsets) =>
                sidebearings(
                    offsets.map(({ first, second, offset }) => ({ first, second, offset: offset(depth) })),
                    1 / face.unitsPerEm,
                ),
            );
            const interactions = Array.filterMap(rows, ({ first, second, kind, kerning, offset }) => Option.match(sidebearing[kind](first, second), { onNone: () => Result.failVoid, onSome: (sides) => Result.succeed({ kerning, interaction: sides - offset(depth) }) }));
            const spread = Math.sumPrecise(interactions.map(({ interaction }) => interaction ** 2));
            const scale = prior ?? Option.match(Number.divide(Math.sumPrecise(interactions.map(({ kerning, interaction }) => kerning * interaction)), spread), { onNone: () => 0, onSome: Number.clamp({ minimum: 0, maximum: 1 }) });
            const error = Option.getOrElse(Number.divide(Math.sumPrecise(interactions.map(({ kerning, interaction }) => (kerning - scale * interaction) ** 2)), interactions.length), () => 0);
            return { error, scale, sidebearing };
        });
    const xHeight = Option.getOrElse(height.lower, () => 0);
    const refine = (low: number, high: number): number => {
        const [inner, outer] = [high - GOLDEN * (high - low), low + GOLDEN * (high - low)];
        const narrow = (): readonly [number, number] => (fit(inner).error <= fit(outer).error ? [low, outer] : [inner, high]);
        return high - low <= 1 / face.unitsPerEm ? (low + high) / 2 : refine(...narrow());
    };
    const depths = Array.makeBy(GRID + 1, (index) => (index * xHeight) / GRID);
    const { depth, scale, sidebearing, residual } = Option.match(Option.liftPredicate(kerned, Array.isArrayNonEmpty), {
        onNone: () => {
            const prior = PRIOR.depth * xHeight;
            return { depth: prior, ...fit(prior, PRIOR.scale), residual: PRIOR.residual };
        },
        onSome: () => {
            const best = Array.min(
                Array.range(0, GRID),
                Order.mapInput(Order.Number, (index: number) => fit(Array.getUnsafe(depths, index)).error),
            );
            const refined = refine(Array.getUnsafe(depths, Math.max(0, best - 1)), Array.getUnsafe(depths, Math.min(GRID, best + 1)));
            const fitted = fit(refined);
            return { depth: refined, ...fitted, residual: Math.sqrt(fitted.error) };
        },
    });
    const floor = Array.min([0, ...kerned.map(([first, second]) => minGap(Profile.measureGaps(profile(first), profile(second), { following: 'right', rise: 0 })) + readStated(first, second))], Order.Number);
    return {
        fit: Option.some({ pairs: kerned.length, residual }),
        kern: ({ text, preceding, following, left, right, side, stated: own, scale: ratio }) => {
            const [leading, trailing] = side === 'right' ? [preceding.span.slice(text), following.span.slice(text)] : [following.span.slice(text), preceding.span.slice(text)];
            const scales: Scales = side === 'right' ? [ratio, 1] : [1, ratio];
            const kind = caseOf(`${leading}${trailing}`);
            return Option.filter(zones[kind], () => LETTER.test(`${leading}${trailing}`) && own === 0 && !face.monospace).pipe(
                Option.flatMap((zone) => Option.all([measureModel(leading, trailing, zone, scales), spacing(left, right, zone), sidebearing[kind](leading, trailing, scales)])),
                Option.map(([target, actual, sides]) => {
                    const touching = minGap(Profile.measureGaps(left, right, { following: side, rise: 0 }));
                    const kerning = Number.clamp(scale * (target(depth) + sides - actual(depth, 0)), { minimum: floor - touching, maximum: 0 });
                    return { kerning: Math.abs(kerning) < residual ? 0 : kerning, rise: 0 };
                }),
            );
        },
    };
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const LatinKerning: ScriptKerning = { units: Span.graphemes, separators: /^$/u, calibrate: (face) => Effect.sync(() => calibrate(face)) };

// --- [EXPORTS] -------------------------------------------------------------------------

export { LatinKerning };
