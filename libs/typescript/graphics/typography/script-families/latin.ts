import { Array, Effect, Number, Option, Order, Record, Result, Struct, UndefinedOr } from 'effect';
import type { ScriptKerning } from '#/script-families/kerning';
import { Profile } from '#/shaping/profile';
import { ShapedText } from '#/shaping/shaped-text';
import { Span } from '#/text/span';

// --- [TYPES] ---------------------------------------------------------------------------

type Zone = readonly [low: number, high: number];
type Scales = readonly [left: number, right: number];
type Case = keyof typeof CASES;
type Edge = { readonly closed: readonly number[]; readonly extreme: number };
type EdgeOf = (profile: Profile, side: 'left' | 'right', zone: Zone) => Option.Option<Edge>;
type OffsetRow = { readonly first: string; readonly second: string; readonly offset: number };
type Sidebearing = (first: string, second: string, scales?: Scales) => Option.Option<number>;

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
const [GRID, SETTLE_LIMIT, GOLDEN] = [32, 256, (Math.sqrt(5) - 1) / 2] as const;
const [LETTER, UPPER] = [/\p{L}/u, /[\p{Lu}\p{Lt}]/u] as const;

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

// --- [COMPOSITION] ---------------------------------------------------------------------

const LatinKerning: ScriptKerning = {
    units: Span.graphemes,
    separators: /^$/u,
    calibrate: (face) =>
        Effect.sync(() => {
            const profiles = new Map<number, Map<string, Profile>>();
            const profile = (text: string, scale = 1) => profiles.getOrInsertComputed(scale, () => new Map()).getOrInsertComputed(text, () => Profile.of(ShapedText.of(face, ShapedText.Run.make({ text })), face, { scale }));
            const height = Record.map(CASES, (row) => Option.orElse(face.metrics[row.metric], () => face.height(row.height.codePointAt(0) ?? 0)));
            const zones = Record.map(CASES, ({ round }, kind) =>
                Option.map(height[kind], (top): Zone =>
                    Option.match(Option.liftPredicate([...profile(round).left.keys()], Array.isArrayNonEmpty), { onNone: () => [0, top], onSome: (bands) => [Math.min(0, Array.min(bands, Order.Number) / face.unitsPerEm), Math.max(top, Array.max(bands, Order.Number) / face.unitsPerEm)] }),
                ),
            );
            const kernings = new Map<string, Map<string, number>>();
            const readStated = (first: string, second: string) =>
                kernings.getOrInsertComputed(first, () => new Map()).getOrInsertComputed(second, () => ShapedText.measureKerning(face, ShapedText.Run.make({ text: `${first}${second}` }))(Span.make({ start: 0, end: first.length }), Span.make({ start: first.length, end: first.length + second.length })));
            const drawn = CANDIDATES.filter((character) => face.draws(character));
            const pairs = Array.cartesian(drawn, drawn).filter(([first, second]) => LETTER.test(`${first}${second}`));
            const kerned = pairs.filter(([first, second]) => readStated(first, second) !== 0);
            const standards = STANDARDS.filter(([first, second]) => face.draws(`${first}${second}`));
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
                Array.dedupeWith([...standards, ...kerned], ([a, b], [c, d]) => a === c && b === d),
                measure,
            );
            const unkerned = Array.filterMap(
                pairs.filter(([first, second]) => LETTER.test(first) && LETTER.test(second) && readStated(first, second) === 0 && !standards.some(([a, b]) => a === first && b === second)),
                measure,
            );
            const sidebearings = Record.map(CASES, (_, kind) => (depth: number): Sidebearing => {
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
            });
            const errors = new Map<number, { readonly error: number; readonly scale: number; readonly sidebearing: Record.ReadonlyRecord<Case, Sidebearing> }>();
            const fit = (depth: number, prior?: number) =>
                errors.getOrInsertComputed(depth, () => {
                    const sidebearing = Record.map(sidebearings, (at) => at(depth));
                    const interactions = Array.filterMap(rows, ({ first, second, kind, kerning, offset }) => Option.match(sidebearing[kind](first, second), { onNone: () => Result.failVoid, onSome: (sides) => Result.succeed({ kerning, interaction: sides - offset(depth) }) }));
                    const scale = prior ?? Option.match(Number.divide(Math.sumPrecise(interactions.map(({ kerning, interaction }) => kerning * interaction)), Math.sumPrecise(interactions.map(({ interaction }) => interaction ** 2))), { onNone: () => 0, onSome: Number.clamp({ minimum: 0, maximum: 1 }) });
                    const error = Option.getOrElse(Number.divide(Math.sumPrecise(interactions.map(({ kerning, interaction }) => (kerning - scale * interaction) ** 2)), interactions.length), () => 0);
                    return { error, scale, sidebearing };
                });
            const xHeight = Option.getOrElse(height.lower, () => 0);
            const refine = (low: number, high: number): number => {
                const [inner, outer] = [high - GOLDEN * (high - low), low + GOLDEN * (high - low)];
                return high - low <= 1 / face.unitsPerEm ? (low + high) / 2 : refine(...(fit(inner).error <= fit(outer).error ? ([low, outer] as const) : ([inner, high] as const)));
            };
            const depths = Array.makeBy(GRID + 1, (index) => (index * xHeight) / GRID);
            const solved = Option.match(Option.liftPredicate(kerned, Array.isArrayNonEmpty), {
                onNone: () => ({ depth: PRIOR.depth * xHeight, ...fit(PRIOR.depth * xHeight, PRIOR.scale), residual: PRIOR.residual }),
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
                fit: Option.some({ pairs: kerned.length, residual: solved.residual }),
                kern: ({ text, preceding, following, left, right, side, stated, scale }) => {
                    const [leading, trailing] = side === 'right' ? [preceding.span.slice(text), following.span.slice(text)] : [following.span.slice(text), preceding.span.slice(text)];
                    const scales: Scales = side === 'right' ? [scale, 1] : [1, scale];
                    const kind = caseOf(`${leading}${trailing}`);
                    return Option.filter(zones[kind], () => LETTER.test(`${leading}${trailing}`) && stated === 0 && !face.monospace).pipe(
                        Option.flatMap((zone) => Option.all([measureModel([leading, trailing], zone, scales), spacing([left, right], zone), solved.sidebearing[kind](leading, trailing, scales)])),
                        Option.map(([target, actual, sides]) => {
                            const kerning = Number.clamp(solved.scale * (target(solved.depth) + sides - actual(solved.depth, 0)), { minimum: floor - minGap(Profile.measureGaps(left, right, { following: side, rise: 0 })), maximum: 0 });
                            return { kerning: Math.abs(kerning) < solved.residual ? 0 : kerning, rise: 0 };
                        }),
                    );
                },
            };
        }),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { LatinKerning };
