import { Array, Data, Effect, Option, Order, Record, Result, Schema, Stream, Struct } from 'effect';
import { Feature } from 'harfbuzzjs';
import type { TypographyError } from '#/font/error';
import type { Face } from '#/font/face';
import { Layout } from '#/font/layout';
import { behaviors, kerningSettings } from '#/script-families/behavior';
import { ScriptFamily } from '#/script-families/script-family';
import { Levels } from '#/shaping/bidi';
import { Profile } from '#/shaping/profile';
import { numerals, Span, words } from '#/shaping/segmentation';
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
interface Unit {
    readonly span: Span;
    readonly word: Span;
    readonly face: Face;
}
interface Placed extends Unit {
    readonly run: number;
    readonly item: Span;
    readonly level: number;
    readonly levels: readonly number[];
    readonly scriptFamily: Option.Option<typeof ScriptFamily.Type>;
}
interface Pair {
    readonly text: string;
    readonly preceding: Unit;
    readonly following: Unit;
    readonly left: Profile;
    readonly right: Profile;
    readonly side: 'left' | 'right';
    readonly stated: number;
}
interface Calibration {
    readonly fit: Option.Option<{ readonly pairs: number; readonly residual: number }>;
    readonly kern: (pair: Pair, settings: Kerning) => Option.Option<{ readonly kerning: number; readonly rise: number }>;
}
interface KerningBehavior {
    readonly units: (text: string, word: Span) => readonly Span[];
    readonly separators: RegExp;
    readonly calibrated: (face: Face) => Effect.Effect<Calibration, TypographyError>;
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

// --- [MODELS] --------------------------------------------------------------------------

class Kerning extends Schema.Class<Kerning, { readonly brand: unique symbol }>('Kerning')(kerningSettings, {
    description:
        "Outline kerning of adjacent units, a pair across bidi levels fitted between the visual neighbours facing the gap its point opens, each row an advance on the character before its index in that character's em, unkerned Latin pairs tightened where their outlines leave more room than the face's own spacing of each side, calibrated from its standards, stated pairs, and unkerned pairs, Perso-Arabic joins nested by joining-group rows",
}) {
    kerns(text: string, runs: Array.NonEmptyReadonlyArray<Run>) {
        return Stream.suspend(() => {
            const session = new Session({ text, runs, settings: this });
            const units = runs.flatMap((_, index) => session.units(index));
            const owners = new Map(units.flatMap((unit) => Array.range(unit.span.start, unit.span.end - 1).map((at) => [at, unit] as const)));
            const candidates = Array.filterMap(Array.window(units, 2), ([preceding, following]) => {
                const separator = text.slice(preceding.span.end, following.span.start);
                const paired = Option.exists(Option.firstSomeOf([preceding.scriptFamily, following.scriptFamily]), (family) => behaviors[family].kerning.separators.test(separator));
                const adjacent = preceding.level === following.level && following.levels.slice(preceding.span.end, following.span.start).every((level) => level === following.level);
                return paired ? Result.succeed({ following, adjacent, facing: session.facing(preceding, following, owners) }) : Result.failVoid;
            });
            return Stream.fromIterable(runs.keys()).pipe(Stream.mapEffect((index) => session.kerned(index, candidates)));
        });
    }
}
class Session extends Data.Class<{ readonly text: string; readonly runs: Array.NonEmptyReadonlyArray<Run>; readonly settings: Kerning }> {
    readonly #levels = new Map<typeof Direction.Type | undefined, readonly number[]>();
    readonly #visuals = new Map<readonly number[], { readonly order: readonly number[]; readonly position: ReadonlyMap<number, number>; readonly nearest: Record<'left' | 'right', readonly Option.Option<{ readonly at: number; readonly unit: Placed }>[]> }>();
    readonly #outlines = new Map<Face, Map<number, ReturnType<typeof Profile.outline>>>();
    readonly #profiles = new Map<string, Profile>();
    readonly #calibrations = new Map<Face, Map<typeof ScriptFamily.Type, Calibration>>();
    readonly #kernings = new Map<string, ReturnType<typeof Layout.kerning>>();

    levels(direction: TextStyle['direction']) {
        return this.#levels.getOrInsertComputed(Option.getOrUndefined(direction), () => Levels.of(this.text, direction));
    }
    units(index: number): readonly Placed[] {
        const run = Array.getUnsafe(this.runs, index);
        const levels = this.levels(run.settings.direction);
        return Levels.runs(levels, run.span).flatMap(({ span: item, level }) => {
            const scriptFamily = ScriptFamily.of(item.slice(this.text));
            const clusters = new Set(this.shaped(index, item, level).glyphs.map(({ cluster }) => run.span.start + cluster));
            const covered = new Set(numerals(this.text, item).flatMap(({ start, end }) => Array.range(start, end - 1)));
            const spans = words(this.text, item).flatMap((word) => {
                const family = Option.match(scriptFamily, { onNone: Array.empty, onSome: (each) => behaviors[each].kerning.units(this.text, word) });
                return Array.sortWith([...numerals(this.text, word), ...family.filter(({ start }) => !covered.has(start))], Struct.get('start'), Order.Number).map((span) => ({ span, word }));
            });
            const [, grouped] = Array.mapAccum(spans, { group: 0, end: -1 }, (open, { span, word }) => {
                const group = open.end === span.start && !clusters.has(span.start) ? open.group : open.group + 1;
                return [
                    { group, end: span.end },
                    { group, span, word },
                ] as const;
            });
            return Record.values(Array.groupBy(grouped, ({ group }) => String(group))).map((joined) => ({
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
                        return Option.firstSomeOf([near.unit.scriptFamily, far.unit.scriptFamily]).pipe(
                            Option.filter((family) => behaviors[family].kerning.separators.test(separator)),
                            Option.map((scriptFamily) => ({ preceding: near.unit, following: far.unit, direction, scriptFamily, size })),
                        );
                    }),
                );
            }),
        );
    }
    kerned(index: number, candidates: readonly Candidate[]) {
        const [faced, unfaced] = Array.partition(
            candidates.filter(({ following }) => following.run === index),
            ({ following: { span: point }, adjacent, facing }) => Option.match(facing, { onNone: () => Result.failVoid, onSome: (found) => Result.succeed({ ...found, point, adjacent }) }),
        );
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
            onNone: () => Effect.map(behaviors[scriptFamily].kerning.calibrated(following.face), (held) => ({ held: this.#calibrations.getOrInsertComputed(following.face, () => new Map()).getOrInsertComputed(scriptFamily, () => held), fresh: true })),
        });
        return Effect.map(calibration, ({ held, fresh }) => {
            const pair = this.pair(preceding, following, direction, adjacent);
            const reach = (pair.side === 'right' ? pair.left : pair.right).advance;
            const em = Array.getUnsafe(this.runs, following.run).size / size;
            const fitted = held.kern(pair, this.settings).pipe(
                Option.map(({ kerning, rise }) => ({ kerning: Math.max(kerning, -reach), rise })),
                Option.filter(({ kerning, rise }) => Math.abs(kerning - pair.stated) >= 1 / following.face.unitsPerEm || rise !== 0),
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
        const [before, after] = [Array.getUnsafe(this.runs, preceding.run), Array.getUnsafe(this.runs, following.run)];
        const [left, right] = Direction.visual(direction, this.profile(preceding, bandsPerEm, before.size / after.size), this.profile(following, bandsPerEm, 1));
        return { text: this.text, preceding, following, left, right, side: Direction.physical(direction, 'end'), stated: adjacent && preceding.face === following.face && before.size === after.size ? this.stated(preceding, following) : 0 };
    }
    stated(preceding: Placed, following: Placed) {
        const { start } = Array.getUnsafe(this.runs, preceding.run).span;
        const within = (span: Span) => Span.make({ start: span.start - start, end: span.end - start });
        const kerning = this.#kernings.getOrInsertComputed(`${preceding.item.start} ${following.item.end}`, () => {
            const crossed = this.runs.slice(preceding.run, following.run + 1);
            return Layout.kerning(
                following.face,
                ShapedText.Run.make({
                    text: crossed.map(({ span, settings }) => settings.digits(span.slice(this.text))).join(''),
                    item: Option.some(within(Span.make({ start: preceding.item.start, end: following.item.end }))),
                    direction: Option.some(Levels.direction(following.level)),
                    features: crossed.flatMap(({ span, settings }) => Record.collect(settings.features, (tag, value) => new Feature(tag, value, span.start - start, span.end - start))),
                }),
            );
        });
        return kerning(within(preceding.span), within(following.span));
    }
    profile(unit: Placed, bandsPerEm: number, scale: number) {
        const { face } = unit;
        const outlines = this.#outlines.getOrInsertComputed(face, () => new Map());
        return this.#profiles.getOrInsertComputed(`${unit.run} ${unit.span.start} ${unit.span.end} ${bandsPerEm} ${scale}`, () =>
            Profile.of(this.shaped(unit.run, unit.span, unit.level), (glyph) => outlines.getOrInsertComputed(glyph, () => Profile.outline(face.font.glyphToJson(glyph))), {
                unitsPerEm: face.unitsPerEm,
                bandsPerEm,
                scale,
                slant: Math.tan((face.metrics.italicAngle * Math.PI) / 180),
            }),
        );
    }
    shaped(index: number, span: Span, level: number) {
        const { span: within, face, settings } = Array.getUnsafe(this.runs, index);
        return ShapedText.of(face, ShapedText.Run.make({ text: within.slice(this.text), item: Option.some(Span.make({ start: span.start - within.start, end: span.end - within.start })), direction: Option.some(Levels.direction(level)) }), settings);
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { type Calibration, Kerning, type KerningBehavior, type Pair };
