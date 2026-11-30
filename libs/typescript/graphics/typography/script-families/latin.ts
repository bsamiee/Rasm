import { Array, Effect, Option, Order, Record, Result, Struct, UndefinedOr } from 'effect';
import type { Face } from '#/font/face';
import { Layout } from '#/font/layout';
import type { Calibration, KerningBehavior } from '#/script-families/behavior';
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
const PRIOR = { depth: 0.58, scale: 0.63 } as const;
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
    const extreme = Math.max(...raw);
    return Option.liftPredicate({ closed: backward.toReversed(), extreme }, () => globalThis.Number.isFinite(extreme));
};
const spacing = (left: Profile, right: Profile, zone: Zone, edgeOf: typeof edge = edge) =>
    Option.map(Option.all([edgeOf(left, 'right', zone), edgeOf(right, 'left', zone)]), ([trailing, leading]) => {
        const nearest = Math.max(...Array.zipWith(leading.closed, trailing.closed, (facing, inked) => facing + inked));
        return (depth: number, kerning: number) => left.advance + kerning - Math.max(nearest, leading.extreme + trailing.extreme - depth);
    });
const reference = (unit: string) => Option.match(Option.fromNullishOr(LETTER.exec(unit)?.[0]), { onNone: () => unit, onSome: (letter) => (UPPER.test(letter) ? CASES.upper.reference : CASES.lower.reference) });
const caseOf = (text: string): keyof typeof CASES => (UPPER.test(text) ? 'upper' : 'lower');
const base = (unit: string) => unit.normalize('NFD').codePointAt(0) ?? 0;
const sidebearings = (offsets: readonly { readonly right: number; readonly left: number; readonly offset: number }[], resolution: number) => {
    const [byRight, byLeft] = [Map.groupBy(offsets, Struct.get('right')), Map.groupBy(offsets, Struct.get('left'))];
    const sweep = (sides: Map<number, typeof offsets>, partners: ReadonlyMap<number, number>, partner: (row: (typeof offsets)[number]) => number) => new Map(sides.entries().map(([side, facing]) => [side, Math.sumPrecise(facing.map((row) => row.offset - (partners.get(partner(row)) ?? 0))) / facing.length] as const));
    const settled = (left: ReadonlyMap<number, number>): readonly [ReadonlyMap<number, number>, ReadonlyMap<number, number>] => {
        const right = sweep(byRight, left, Struct.get('left'));
        const next = sweep(byLeft, right, Struct.get('right'));
        return next.entries().every(([side, value]) => Math.abs(value - (left.get(side) ?? 0)) < resolution) ? [right, next] : settled(next);
    };
    const [right, left] = settled(new Map());
    return (first: number, second: number) => (right.get(first) ?? 0) + (left.get(second) ?? 0);
};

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
    const pairs = Array.cartesian(drawn, drawn).filter(([first, second]) => LETTER.test(`${first}${second}`));
    const kerned = pairs.filter(([first, second]) => stated(first, second) !== 0);
    const standards = STANDARDS.filter(([first, second]) => face.draws(`${first}${second}`));
    const edges = new Map<Profile, Map<string, ReturnType<typeof edge>>>();
    const edgeOf: typeof edge = (unit, side, zone) => edges.getOrInsertComputed(unit, () => new Map()).getOrInsertComputed(`${side} ${zone.join(' ')}`, () => edge(unit, side, zone));
    const references = new Map<string, ReturnType<typeof spacing>>();
    const wanted = (first: string, second: string, zone: Zone) => {
        const [model, modelled] = [reference(first), reference(second)];
        return Option.map(
            references.getOrInsertComputed(`${model}\t${modelled}`, () => spacing(profile(model), profile(modelled), zone, edgeOf)),
            (at) => (depth: number) => at(depth, stated(model, modelled)),
        );
    };
    const measured = ([first, second]: readonly [string, string]) => {
        const kind = caseOf(`${first}${second}`);
        return Option.match(
            Option.flatMap(zones[kind], (zone) => Option.all([spacing(profile(first), profile(second), zone, edgeOf), wanted(first, second, zone)])),
            { onNone: () => Result.failVoid, onSome: ([actual, target]) => Result.succeed({ right: base(first), left: base(second), kind, kerning: stated(first, second), offset: (depth: number) => actual(depth, 0) - target(depth) }) },
        );
    };
    const rows = Array.filterMap(
        Array.dedupeWith([...standards, ...kerned], ([a, b], [c, d]) => a === c && b === d),
        measured,
    );
    const unkerned = Array.filterMap(
        pairs.filter(([first, second]) => LETTER.test(first) && LETTER.test(second) && stated(first, second) === 0 && !standards.some(([a, b]) => a === first && b === second)),
        measured,
    );
    const unkernedCases = Record.map(CASES, (_, kind) => unkerned.filter((row) => row.kind === kind));
    const errors = new Map<number, { readonly error: number; readonly scale: number; readonly sidebearing: Record.ReadonlyRecord<keyof typeof CASES, ReturnType<typeof sidebearings>> }>();
    const fitted = (depth: number, prior?: number) =>
        errors.getOrInsertComputed(depth, () => {
            const sidebearing = Record.map(unkernedCases, (offsets) =>
                sidebearings(
                    offsets.map(({ right, left, offset }) => ({ right, left, offset: offset(depth) })),
                    1 / face.unitsPerEm,
                ),
            );
            const interactions = rows.map(({ right, left, kind, kerning, offset }) => ({ kerning, interaction: sidebearing[kind](right, left) - offset(depth) }));
            const spread = Math.sumPrecise(interactions.map(({ interaction }) => interaction ** 2));
            const scale = prior ?? (spread === 0 ? 0 : Math.min(1, Math.max(0, Math.sumPrecise(interactions.map(({ kerning, interaction }) => kerning * interaction)) / spread)));
            return { error: interactions.length === 0 ? 0 : Math.sumPrecise(interactions.map(({ kerning, interaction }) => (kerning - scale * interaction) ** 2)) / interactions.length, scale, sidebearing };
        });
    const xHeight = Option.getOrElse(height.lower, () => 0);
    const refine = (low: number, high: number): number => {
        const [inner, outer] = [high - GOLDEN * (high - low), low + GOLDEN * (high - low)];
        const narrowed = (): readonly [number, number] => (fitted(inner).error <= fitted(outer).error ? [low, outer] : [inner, high]);
        return high - low <= 1 / face.unitsPerEm ? (low + high) / 2 : refine(...narrowed());
    };
    const depths = Array.makeBy(GRID + 1, (index) => (index * xHeight) / GRID);
    const depth = Option.match(Option.liftPredicate(kerned, Array.isArrayNonEmpty), {
        onNone: () => PRIOR.depth * xHeight,
        onSome: () => {
            const best = Array.min(
                Array.range(0, GRID),
                Order.mapInput(Order.Number, (index: number) => fitted(Array.getUnsafe(depths, index)).error),
            );
            return refine(Array.getUnsafe(depths, Math.max(0, best - 1)), Array.getUnsafe(depths, Math.min(GRID, best + 1)));
        },
    });
    const { error, scale, sidebearing } = Array.isArrayNonEmpty(kerned) ? fitted(depth) : fitted(depth, PRIOR.scale);
    const residual = Math.sqrt(error);
    const floor = Math.min(0, ...kerned.map(([first, second]) => Math.min(...Profile.gaps(profile(first), profile(second), { following: 'right', rise: 0 }).values()) + stated(first, second)));
    return {
        fit: Option.some({ pairs: kerned.length, residual }),
        kern: ({ text, preceding, following, left, right, side, stated: own }) => {
            const [leading, trailing] = side === 'right' ? [preceding.span.slice(text), following.span.slice(text)] : [following.span.slice(text), preceding.span.slice(text)];
            const kind = caseOf(`${leading}${trailing}`);
            return Option.filter(zones[kind], () => LETTER.test(`${leading}${trailing}`) && own === 0 && !face.monospace).pipe(
                Option.flatMap((zone) => Option.all([wanted(leading, trailing, zone), spacing(left, right, zone)])),
                Option.map(([target, actual]) => {
                    const touching = Math.min(...Profile.gaps(left, right, { following: side, rise: 0 }).values());
                    const kerning = Math.min(0, Math.max(scale * (target(depth) + sidebearing[kind](base(leading), base(trailing)) - actual(depth, 0)), floor - touching));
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
