import { Array, Data, Effect, Equal, Option, Order, Record, Result, Schema, Stream, Struct } from 'effect';
import { Feature } from 'harfbuzzjs';
import type { Face } from '#/font/face';
import { behaviors, type Calibration, kerningSettings, type Pair, type Unit } from '#/script-families/behavior';
import { ScriptFamily } from '#/script-families/script-family';
import { Levels } from '#/shaping/bidi';
import { Profile } from '#/shaping/profile';
import { Span } from '#/shaping/segmentation';
import { ShapedText } from '#/shaping/shaped-text';
import { Direction } from '#/style/direction';
import type { TextStyle } from '#/style/text';

// --- [TYPES] ---------------------------------------------------------------------------

interface Run {
    readonly span: Span;
    readonly face: Face;
    readonly settings: TextStyle;
    readonly size: number;
}
interface Placed extends Unit {
    readonly run: number;
    readonly item: Span;
    readonly level: number;
    readonly levels: readonly number[];
    readonly scriptFamily: Option.Option<typeof ScriptFamily.Type>;
}
interface Facing {
    readonly preceding: Placed;
    readonly following: Placed;
    readonly direction: typeof Direction.Type;
    readonly scriptFamily: typeof ScriptFamily.Type;
    readonly size: number;
}
interface Candidate {
    readonly following: Placed;
    readonly adjacent: boolean;
    readonly facing: Option.Option<Facing>;
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const CALIBRATIONS = new WeakMap<Face, Map<typeof ScriptFamily.Type, Calibration>>();

// --- [MODELS] --------------------------------------------------------------------------

class Kerning extends Schema.Class<Kerning, { readonly brand: unique symbol }>('Kerning')(kerningSettings, {
    description:
        "Outline kerning of adjacent units, each script family fitting its own pairs, a pair across a separator kerned only between two units of the family whose separators admit it, a pair across bidi levels fitted between the visual neighbours facing the gap its point opens, each row an advance on the character before its index in that character's em",
}) {
    kerns(text: string, runs: Array.NonEmptyReadonlyArray<Run>) {
        return Stream.suspend(() => {
            const session = new Session({ text, runs, settings: this });
            const units = runs.flatMap((_, index) => session.units(index));
            const owners = new Map(units.flatMap((unit) => Array.range(unit.span.start, unit.span.end - 1).map((at) => [at, unit] as const)));
            const candidates = Array.filterMap(Array.window(units, 2), ([preceding, following]) => {
                const paired = Option.isSome(familyOf(preceding, following, text.slice(preceding.span.end, following.span.start)));
                const adjacent = preceding.level === following.level && following.levels.slice(preceding.span.end, following.span.start).every((level) => level === following.level);
                return paired ? Result.succeed({ following, adjacent, facing: session.facing(preceding, following, owners) }) : Result.failVoid;
            });
            const byRun = Map.groupBy(candidates, ({ following }) => following.run);
            return Stream.fromIterable(runs.keys()).pipe(Stream.mapEffect((index) => session.kernRun(index, byRun.get(index) ?? [])));
        });
    }
}
class Session extends Data.Class<{ readonly text: string; readonly runs: Array.NonEmptyReadonlyArray<Run>; readonly settings: Kerning }> {
    readonly #levels = new Map<typeof Direction.Type | undefined, readonly number[]>();
    readonly #offsets = new Map<number, readonly number[]>();
    readonly #visuals = new Map<readonly number[], { readonly order: readonly number[]; readonly position: ReadonlyMap<number, number>; readonly nearest: Record<'left' | 'right', readonly Option.Option<{ readonly at: number; readonly unit: Placed }>[]> }>();
    readonly #outlines = new Map<Face, Map<number, ReturnType<typeof Profile.outline>>>();
    readonly #profiles = new Map<string, Profile>();
    readonly #calibrations = new Map<Face, Map<typeof ScriptFamily.Type, Calibration>>();
    readonly #kernings = new Map<string, ReturnType<typeof ShapedText.kerning>>();

    levels(direction: TextStyle['direction']) {
        return this.#levels.getOrInsertComputed(Option.getOrUndefined(direction), () => Levels.of(this.text, direction));
    }
    offsets(index: number) {
        return this.#offsets.getOrInsertComputed(index, () => {
            const { span, settings } = Array.getUnsafe(this.runs, index);
            const [end, starts] = Array.mapAccum(Array.fromIterable(span.slice(this.text)), 0, (at, character) => [at + settings.digits(character).length, Array.replicate(at, character.length)] as const);
            return [...starts.flat(), end];
        });
    }
    units(index: number): readonly Placed[] {
        const run = Array.getUnsafe(this.runs, index);
        const levels = this.levels(run.settings.direction);
        const offsets = this.offsets(index);
        return Levels.runs(levels, run.span).flatMap(({ span: item, level }) => {
            const scriptFamily = ScriptFamily.of(item.slice(this.text));
            const clusters = new Set(this.shape(index, item, level).glyphs.map(Struct.get('cluster')));
            const covered = new Set(Span.numerals(this.text, item).flatMap(({ start, end }) => Array.range(start, end - 1)));
            const spans = Span.words(this.text, item).flatMap((word) => {
                const family = Option.match(scriptFamily, { onNone: Array.empty, onSome: (each) => behaviors[each].kerning.units(this.text, word) });
                return Array.sortWith([...Span.numerals(this.text, word), ...family.filter(({ start }) => !covered.has(start))], Struct.get('start'), Order.Number).map((span) => ({ span, word }));
            });
            const [, grouped] = Array.mapAccum(spans, { group: 0, end: -1 }, (open, { span, word }) => {
                const group = open.end === span.start && !clusters.has(Array.getUnsafe(offsets, span.start - run.span.start)) ? open.group : open.group + 1;
                return [
                    { group, end: span.end },
                    { group, span, word },
                ] as const;
            });
            return Array.match(grouped, { onEmpty: Array.empty, onNonEmpty: Array.groupWith((left, right) => left.group === right.group) }).map((joined) => ({
                span: Span.make({ start: Array.headNonEmpty(joined).span.start, end: Array.lastNonEmpty(joined).span.end }),
                word: Array.headNonEmpty(joined).word,
                face: run.face,
                run: index,
                item,
                level,
                levels,
                scriptFamily,
            }));
        });
    }
    visual(direction: TextStyle['direction'], owners: ReadonlyMap<number, Placed>) {
        const levels = this.levels(direction);
        return this.#visuals.getOrInsertComputed(levels, () => {
            const order = Levels.order(levels);
            const owned = order.map((logical, at) => Option.map(Option.fromUndefinedOr(owners.get(logical)), (unit) => ({ at, unit })));
            const unowned: (typeof owned)[number] = Option.none();
            const [, left] = Array.mapAccum(owned, unowned, (last, held) => {
                const found = Option.orElse(held, () => last);
                return [found, found] as const;
            });
            const [, right] = Array.mapAccum(owned.toReversed(), unowned, (next, held) => {
                const found = Option.orElse(held, () => next);
                return [found, found] as const;
            });
            return { order, position: new Map(order.map((logical, at) => [logical, at] as const)), nearest: { left, right: right.toReversed() } };
        });
    }
    facing(preceding: Placed, following: Placed, owners: ReadonlyMap<number, Placed>): Option.Option<Facing> {
        const point = following.span.start;
        return Array.findFirst(this.runs.slice(preceding.run, following.run + 1), ({ span }) => span.contains(point - 1)).pipe(
            Option.flatMap(({ settings, size }) => {
                const { order, position, nearest } = this.visual(settings.direction, owners);
                const direction = Levels.direction(Array.getUnsafe(this.levels(settings.direction), point - 1));
                const trailing = Direction.physical(direction, 'end');
                return Option.fromUndefinedOr(position.get(point - 1)).pipe(
                    Option.flatMap((at) => Option.all({ near: Option.flatten(Array.get(nearest[Direction.physical(direction, 'start')], at)), far: Option.flatten(Array.get(nearest[trailing], trailing === 'right' ? at + 1 : at - 1)) })),
                    Option.filter(({ near, far }) => near.unit.span.start < point && far.unit.span.start >= point),
                    Option.flatMap(({ near, far }) => {
                        const separator = Array.sort(order.slice(Math.min(near.at, far.at) + 1, Math.max(near.at, far.at)), Order.Number)
                            .map((logical) => this.text.charAt(logical))
                            .join('');
                        return Option.map(familyOf(near.unit, far.unit, separator), (scriptFamily) => ({ preceding: near.unit, following: far.unit, direction, scriptFamily, size }));
                    }),
                );
            }),
        );
    }
    kernRun(index: number, candidates: readonly Candidate[]) {
        const [faced, unfaced] = Array.partition(candidates, ({ following: { span: point }, adjacent, facing }) => Option.match(facing, { onNone: () => Result.failVoid, onSome: (found) => Result.succeed({ ...found, point, adjacent }) }));
        return Effect.forEach(faced, (pair) => this.kern(pair)).pipe(
            Effect.map((kerned) => ({
                span: Array.getUnsafe(this.runs, index).span,
                rows: Array.getSomes(kerned.map(Struct.get('row'))),
                across: unfaced.length + kerned.filter(Struct.get('across')).length,
                calibrated: Array.getSomes(kerned.map(Struct.get('calibrated'))),
            })),
        );
    }
    kern({ preceding, following, direction, scriptFamily, size, point, adjacent }: Facing & { readonly point: Span; readonly adjacent: boolean }) {
        const known = Option.fromUndefinedOr(this.#calibrations.get(following.face)?.get(scriptFamily));
        const calibration = Option.match(known, {
            onSome: (held) => Effect.succeed({ held, fresh: false }),
            onNone: () => Effect.map(calibrationOf(following.face, scriptFamily), (held) => ({ held: this.#calibrations.getOrInsertComputed(following.face, () => new Map()).getOrInsertComputed(scriptFamily, () => held), fresh: true })),
        });
        return Effect.map(calibration, ({ held, fresh }) => {
            const pair = this.pair(preceding, following, direction, adjacent);
            const reach = (pair.side === 'right' ? pair.left : pair.right).advance;
            const em = Array.getUnsafe(this.runs, following.run).size / size;
            const applied = preceding.run === following.run ? pair.stated : 0;
            const fitted = held.kern(pair, this.settings).pipe(
                Option.orElseSome(() => ({ kerning: pair.stated, rise: 0 })),
                Option.map(({ kerning, rise }) => ({ kerning: Math.max(kerning, -reach), rise })),
                Option.filter(({ kerning, rise }) => Math.abs(kerning - applied) >= 1 / following.face.unitsPerEm || rise !== 0),
            );
            const across = Option.exists(fitted, ({ rise }) => rise !== 0 && following.span.start !== point.start);
            return {
                row: across ? Option.none() : Option.map(fitted, ({ kerning, rise }) => ({ index: point.start, length: point.length, kerning: kerning * em, stated: pair.stated * em, baselineShift: rise }) satisfies (typeof ShapedText.Run.Type)['kerns'][number]),
                across,
                calibrated: Option.map(
                    Option.filter(held.fit, () => fresh),
                    (fit) => ({ face: following.face, scriptFamily, ...fit }),
                ),
            };
        });
    }
    pair(preceding: Placed, following: Placed, direction: typeof Direction.Type, adjacent: boolean): Pair {
        const bandsPerEm = Math.max(preceding.face.unitsPerEm, following.face.unitsPerEm);
        const scale = Array.getUnsafe(this.runs, preceding.run).size / Array.getUnsafe(this.runs, following.run).size;
        const [left, right] = Direction.visual(direction, this.profile(preceding, bandsPerEm, scale), this.profile(following, bandsPerEm, 1));
        return { text: this.text, preceding, following, left, right, side: Direction.physical(direction, 'end'), stated: adjacent && preceding.face === following.face && scale === 1 ? this.readStated(preceding, following) : 0, scale };
    }
    readStated(preceding: Placed, following: Placed) {
        const [, placed] = Array.mapAccum(Array.range(preceding.run, following.run), 0, (at, index) => {
            const { span, settings } = Array.getUnsafe(this.runs, index);
            const offsets = this.offsets(index);
            return [at + Array.getUnsafe(offsets, span.length), { span, settings, at, offsets }] as const;
        });
        const locate = (index: number, point: number) => {
            const { span, at, offsets } = Array.getUnsafe(placed, index - preceding.run);
            return at + Array.getUnsafe(offsets, point - span.start);
        };
        const kerning = this.#kernings.getOrInsertComputed(`${preceding.item.start} ${following.item.end}`, () =>
            ShapedText.kerning(
                following.face,
                ShapedText.Run.make({
                    text: placed.map(({ span, settings }) => settings.digits(span.slice(this.text))).join(''),
                    item: Option.some(Span.make({ start: locate(preceding.run, preceding.item.start), end: locate(following.run, following.item.end) })),
                    direction: Option.some(Levels.direction(following.level)),
                    features: placed.flatMap(({ span, settings, at, offsets }) => Record.collect(settings.features, (tag, value) => new Feature(tag, value, at, at + Array.getUnsafe(offsets, span.length)))),
                }),
            ),
        );
        return kerning(Span.make({ start: locate(preceding.run, preceding.span.start), end: locate(preceding.run, preceding.span.end) }), Span.make({ start: locate(following.run, following.span.start), end: locate(following.run, following.span.end) }));
    }
    profile(unit: Placed, bandsPerEm: number, scale: number) {
        const { face } = unit;
        const outlines = this.#outlines.getOrInsertComputed(face, () => new Map());
        return this.#profiles.getOrInsertComputed(`${unit.run} ${unit.span.start} ${unit.span.end} ${bandsPerEm} ${scale}`, () =>
            Profile.of(this.shape(unit.run, unit.span, unit.level), (glyph) => outlines.getOrInsertComputed(glyph, () => Profile.outline(face.font.glyphToJson(glyph))), {
                unitsPerEm: face.unitsPerEm,
                bandsPerEm,
                scale,
                slant: Math.tan((face.metrics.italicAngle * Math.PI) / 180),
            }),
        );
    }
    shape(index: number, span: Span, level: number) {
        const { span: within, face, settings } = Array.getUnsafe(this.runs, index);
        return ShapedText.of(face, ShapedText.Run.make({ text: within.slice(this.text), item: Option.some(Span.make({ start: span.start - within.start, end: span.end - within.start })), direction: Option.some(Levels.direction(level)) }), settings);
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const calibrationOf = (face: Face, family: typeof ScriptFamily.Type) =>
    Option.match(Option.fromUndefinedOr(CALIBRATIONS.get(face)?.get(family)), {
        onSome: Effect.succeed,
        onNone: () => Effect.map(behaviors[family].kerning.calibrate(face), (held) => CALIBRATIONS.getOrInsertComputed(face, () => new Map()).getOrInsertComputed(family, () => held)),
    });
const familyOf = (preceding: Placed, following: Placed, separator: string) =>
    Option.firstSomeOf([preceding.scriptFamily, following.scriptFamily]).pipe(Option.filter((family) => behaviors[family].kerning.separators.test(separator) && (separator.length === 0 || Equal.equals(preceding.scriptFamily, following.scriptFamily))));

// --- [EXPORTS] -------------------------------------------------------------------------

export { Kerning };
