import { Array, Effect, Option, Order, Record, Result, UndefinedOr } from 'effect';
import type { Calibration, KerningBehavior } from '#/composition/kerning';
import type { Face } from '#/font/face';
import { Layout } from '#/font/layout';
import { Profile } from '#/shaping/profile';
import { graphemes, Span } from '#/shaping/segmentation';
import { ShapedText } from '#/shaping/shaped-text';

// --- [TYPES] ---------------------------------------------------------------------------

type Zone = readonly [low: number, high: number];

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
const CANDIDATES = [...Array.range(0x21, 0x7e), ...Array.range(0x20_18, 0x20_1f)].map((point) => String.fromCodePoint(point)).filter((character) => /[\p{L}\p{P}]/u.test(character));
const PRIOR = { depth: 0.34, blend: 0.3 } as const;
const GRID = 32;
const GOLDEN = (Math.sqrt(5) - 1) / 2;
const LETTER = /\p{L}/u;
const UPPER = /[\p{Lu}\p{Lt}]/u;

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [MEASURES]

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
    const closed = backward.toReversed();
    const extreme = Math.max(...raw);
    const ascending = Array.sort(closed, Order.Number);
    const above = Array.scanRight(ascending, 0, (sum, x) => sum + x);
    const means = new Map<number, number>();
    const mean = (depth: number) =>
        means.getOrInsertComputed(depth, () => {
            const floor = extreme - depth;
            const below = Option.getOrElse(
                Array.findFirstIndex(ascending, (x) => x >= floor),
                () => ascending.length,
            );
            return (floor * below + Array.getUnsafe(above, below)) / ascending.length;
        });
    return Option.liftPredicate({ closed, extreme, mean }, () => globalThis.Number.isFinite(extreme));
};
const spacing = (left: Profile, right: Profile, zone: Zone, edgeOf: typeof edge = edge) =>
    Option.map(Option.all([edgeOf(left, 'right', zone), edgeOf(right, 'left', zone)]), ([trailing, leading]) => {
        const nearest = Math.max(...Array.zipWith(leading.closed, trailing.closed, (facing, inked) => facing + inked));
        return (depth: number, kerning: number) => ({ mean: left.advance + kerning - leading.mean(depth) - trailing.mean(depth), min: left.advance + kerning - Math.max(nearest, leading.extreme + trailing.extreme - depth) });
    });
const measured = ({ mean, min }: { readonly mean: number; readonly min: number }, blend: number) => (1 - blend) * mean + blend * min;
const reference = (unit: string) => Option.match(Option.fromNullishOr(LETTER.exec(unit)?.[0]), { onNone: () => unit, onSome: (letter) => (UPPER.test(letter) ? CASES.upper.reference : CASES.lower.reference) });
const caseOf = (text: string) => (UPPER.test(text) ? 'upper' : 'lower');

// --- [CALIBRATION]

const calibrated = (face: Face): Calibration => {
    const outlines = new Map<number, ReturnType<typeof Profile.outline>>();
    const profiles = new Map<string, Profile>();
    const profile = (text: string) =>
        profiles.getOrInsertComputed(text, () =>
            Profile.of(ShapedText.of(face, ShapedText.Run.make({ text })), (glyph) => outlines.getOrInsertComputed(glyph, () => Profile.outline(face.font.glyphToJson(glyph))), {
                unitsPerEm: face.unitsPerEm,
                slant: Math.tan((face.metrics.italicAngle * Math.PI) / 180),
            }),
        );
    const extent = (text: string) => Option.map(Option.liftPredicate([...profile(text).left.keys()], Array.isArrayNonEmpty), (bands) => [Array.min(bands, Order.Number) / face.unitsPerEm, Array.max(bands, Order.Number) / face.unitsPerEm] as const);
    const height = Record.map(CASES, ({ height: letter, metric }) => Option.orElse(face.metrics[metric], () => face.height(letter.codePointAt(0) ?? 0)));
    const zones = Record.map(CASES, ({ round }, kind): Option.Option<Zone> => Option.map(height[kind], (top) => Option.match(extent(round), { onNone: () => [0, top] as const, onSome: ([bottom, peak]) => [Math.min(0, bottom), Math.max(top, peak)] as const })));
    const kernings = new Map<string, number>();
    const stated = (first: string, second: string) => kernings.getOrInsertComputed(`${first}\t${second}`, () => Layout.kerning(face, ShapedText.Run.make({ text: `${first}${second}` }))(Span.make({ start: 0, end: first.length }), Span.make({ start: first.length, end: first.length + second.length })));
    const drawn = CANDIDATES.filter((character) => face.draws(character));
    const kerned = Array.cartesian(drawn, drawn).filter(([first, second]) => LETTER.test(`${first}${second}`) && stated(first, second) !== 0);
    const edges = new Map<Profile, Map<string, ReturnType<typeof edge>>>();
    const edgeOf: typeof edge = (unit, side, zone) => edges.getOrInsertComputed(unit, () => new Map()).getOrInsertComputed(`${side} ${zone.join(' ')}`, () => edge(unit, side, zone));
    const rows = Array.filterMap(
        Array.dedupeWith([...STANDARDS.filter(([first, second]) => face.draws(`${first}${second}`)), ...kerned], ([a, b], [c, d]) => a === c && b === d),
        ([first, second]) => {
            const [model, modelled] = [reference(first), reference(second)];
            return Option.match(
                Option.flatMap(zones[caseOf(`${first}${second}`)], (zone) => Option.all([spacing(profile(first), profile(second), zone, edgeOf), spacing(profile(model), profile(modelled), zone, edgeOf)])),
                { onNone: () => Result.failVoid, onSome: ([actual, wanted]) => Result.succeed({ actual, wanted, kerning: stated(first, second), modelKerning: stated(model, modelled) }) },
            );
        },
    );
    const errors = new Map<number, { readonly error: number; readonly blend: number }>();
    const fitted = (depth: number, prior?: number) =>
        errors.getOrInsertComputed(depth, () => {
            const residuals = rows.map(({ actual, wanted, kerning, modelKerning }) => {
                const [own, model] = [actual(depth, kerning), wanted(depth, modelKerning)];
                return { mean: own.mean - model.mean, min: own.min - model.min };
            });
            const spread = Math.sumPrecise(residuals.map(({ mean, min }) => (min - mean) ** 2));
            const blend = prior ?? (spread === 0 ? 0 : Math.min(1, Math.max(0, -Math.sumPrecise(residuals.map(({ mean, min }) => mean * (min - mean))) / spread)));
            return { error: residuals.length === 0 ? 0 : Math.sumPrecise(residuals.map(({ mean, min }) => (mean + blend * (min - mean)) ** 2)) / residuals.length, blend };
        });
    const xHeight = Option.getOrElse(height.lower, () => 0);
    const refine = (low: number, high: number): number => {
        const [inner, outer] = [high - GOLDEN * (high - low), low + GOLDEN * (high - low)];
        const narrowed = (): readonly [number, number] => (fitted(inner).error <= fitted(outer).error ? [low, outer] : [inner, high]);
        return high - low <= 1 / face.unitsPerEm ? (low + high) / 2 : refine(...narrowed());
    };
    const depths = Array.makeBy(GRID + 1, (index) => (index * xHeight) / GRID);
    const best = Array.min(
        Array.range(0, GRID),
        Order.mapInput(Order.Number, (index: number) => fitted(Array.getUnsafe(depths, index)).error),
    );
    const depth = Array.isArrayNonEmpty(kerned) ? refine(Array.getUnsafe(depths, Math.max(0, best - 1)), Array.getUnsafe(depths, Math.min(GRID, best + 1))) : PRIOR.depth * xHeight;
    const { error, blend } = Array.isArrayNonEmpty(kerned) ? fitted(depth) : fitted(depth, PRIOR.blend);
    const residual = Math.sqrt(error);
    const floor = Math.min(0, ...kerned.map(([first, second]) => Math.min(...Profile.gaps(profile(first), profile(second), { following: 'right', rise: 0 }).values()) + stated(first, second)));
    const targets = new Map<string, Option.Option<number>>();
    const target = (model: string, modelled: string, zone: Zone) => targets.getOrInsertComputed(`${model}\t${modelled}`, () => Option.map(spacing(profile(model), profile(modelled), zone, edgeOf), (wanted) => measured(wanted(depth, stated(model, modelled)), blend)));
    return {
        fit: Option.some({ pairs: kerned.length, residual }),
        kern: ({ text, preceding, following, left, right, side, stated: own }) => {
            const [leading, trailing] = side === 'right' ? [preceding.span.slice(text), following.span.slice(text)] : [following.span.slice(text), preceding.span.slice(text)];
            return Option.filter(zones[caseOf(`${leading}${trailing}`)], () => LETTER.test(`${leading}${trailing}`) && own === 0 && !face.monospace).pipe(
                Option.flatMap((zone) => Option.all([target(reference(leading), reference(trailing), zone), spacing(left, right, zone)])),
                Option.map(([wanted, actual]) => {
                    const touching = Math.min(...Profile.gaps(left, right, { following: side, rise: 0 }).values());
                    const kerning = Math.min(0, Math.max(wanted - measured(actual(depth, 0), blend), floor - touching));
                    return { kerning: Math.abs(kerning) < residual ? 0 : kerning, rise: 0 };
                }),
            );
        },
    };
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const latinKerning: KerningBehavior = { units: graphemes, separators: /^$/u, calibrated: (face) => Effect.sync(() => calibrated(face)) };

// --- [EXPORTS] -------------------------------------------------------------------------

export { latinKerning };
