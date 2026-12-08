import { Array, Data, Effect, Equal, Option, Order, Record, Result, Schema, Stream, Struct } from 'effect';
import { Feature } from 'harfbuzzjs';
import type { Justification } from '#/composition/justification';
import type { Face } from '#/font/face';
import { JoinKerning } from '#/kerning/joins';
import { Profile } from '#/kerning/profile';
import { ScriptKerning } from '#/kerning/rules';
import { ShapedText } from '#/shaping/shaped-text';
import { BidiInfo } from '#/text/bidi';
import { Direction } from '#/text/direction';
import { ScriptFamily } from '#/text/script-family';
import { Span } from '#/text/span';
import type { TextStyle } from '#/text/style';
import { Words } from '#/text/words';

// --- [TYPES] ---------------------------------------------------------------------------

type Calibration = Effect.Success<ReturnType<ScriptKerning['calibrate']>>;
type Pair = Parameters<Calibration['kern']>[0];
type Run = { readonly span: Span; readonly face: Face; readonly settings: TextStyle; readonly size: number };
type Placed = Pair['preceding'] & { readonly run: number; readonly item: Span; readonly level: number; readonly bidi: BidiInfo; readonly scriptFamily: Option.Option<ScriptFamily> };
type Facing = { readonly preceding: Placed; readonly following: Placed; readonly direction: Direction; readonly scriptFamily: ScriptFamily; readonly size: number };
type OwnedAt = { readonly at: number; readonly unit: Placed };

// --- [CONSTANTS] -----------------------------------------------------------------------

const CALIBRATIONS = new WeakMap<Face, Map<ScriptFamily, Calibration>>();
const CHUNKS = /\P{White_Space}+/gu;

// --- [MODELS] --------------------------------------------------------------------------

class OpticalKerning extends Schema.Class<OpticalKerning, { readonly brand: unique symbol }>('OpticalKerning')({
    joins: JoinKerning.pipe(Schema.withDecodingDefaultKey(Effect.succeed({})), Schema.withConstructorDefault(Effect.succeed(JoinKerning.make({})))),
}) {
    kerns(text: string, runs: Array.NonEmptyReadonlyArray<Run>) {
        return Stream.suspend(() => {
            const session = new Session({ text, runs, settings: this });
            const units = runs.flatMap((_, index) => session.units(index));
            const owners = new Map(units.flatMap((unit) => Array.range(unit.span.start, unit.span.end - 1).map((at) => [at, unit] as const)));
            const candidates = Array.filterMap(Array.window(units, 2), ([preceding, following]) => {
                const paired = Option.isSome(familyOf(preceding, following, text.slice(preceding.span.end, following.span.start)));
                const adjacent = preceding.level === following.level && following.bidi.levels.slice(preceding.span.end, following.span.start).every((level) => level === following.level);
                return paired ? Result.succeed({ following, adjacent, facing: session.facing(preceding, following, owners) }) : Result.failVoid;
            });
            const byRun = Map.groupBy(candidates, ({ following }) => following.run);
            return Stream.fromIterable(runs.keys()).pipe(Stream.mapEffect((index) => session.kernRun(index, byRun.get(index) ?? [])));
        });
    }
}
class Session extends Data.Class<{ readonly text: string; readonly runs: Array.NonEmptyReadonlyArray<Run>; readonly settings: OpticalKerning }> {
    readonly #bidi = new Map<Direction | undefined, BidiInfo>();
    readonly #rewrites = new Map<number, ReturnType<TextStyle['formatDigits']>>();
    readonly #visuals = new Map<BidiInfo, { readonly order: readonly number[]; readonly position: ReadonlyMap<number, number>; readonly nearest: Record<'left' | 'right', readonly Option.Option<OwnedAt>[]> }>();
    readonly #profiles = new Map<Placed, Map<number, Map<number, Profile>>>();
    readonly #seen = new Map<Face, Set<ScriptFamily>>();
    readonly #kernings = new Map<Span, Map<Span, (preceding: Span, following: Span) => number>>();
    readonly #words = Words.of(this.text, []);

    bidi(direction: TextStyle['direction']) {
        return this.#bidi.getOrInsertComputed(Option.getOrUndefined(direction), () => BidiInfo.of(this.text, direction));
    }
    rewritten(index: number) {
        return this.#rewrites.getOrInsertComputed(index, () => {
            const { span, settings } = Array.getUnsafe(this.runs, index);
            return settings.formatDigits(span.slice(this.text));
        });
    }
    units(index: number): readonly Placed[] {
        const run = Array.getUnsafe(this.runs, index);
        const bidi = this.bidi(run.settings.direction);
        const { offset } = this.rewritten(index);
        return bidi.runs(run.span).flatMap((split) => {
            const scriptFamily = ScriptFamily.of(split.span.slice(this.text));
            const clusters = new Set(this.shape(index, split.span, split.level).glyphs.map(Struct.get('cluster')));
            const covered = new Set(this.#words.numbers(split.span).flatMap(({ start, end }) => Array.range(start, end - 1)));
            const chunks = split.span
                .slice(this.text)
                .matchAll(CHUNKS)
                .map((found) => Span.make({ start: split.span.start + found.index, end: split.span.start + found.index + found[0].length }))
                .toArray();
            const spans = chunks.flatMap((word) =>
                Array.sortWith([...this.#words.numbers(word), ...Option.match(scriptFamily, { onNone: Array.empty, onSome: (each) => ScriptKerning[each].units(this.text, word) }).filter(({ start }) => !covered.has(start))], Struct.get('start'), Order.Number).map((span) => ({ span, word })),
            );
            const [, grouped] = Array.mapAccum(spans, { group: 0, end: -1 }, (open, { span, word }) => {
                const group = open.end === span.start && !clusters.has(offset(span.start - run.span.start)) ? open.group : open.group + 1;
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
                item: split.span,
                level: split.level,
                bidi,
                scriptFamily,
            }));
        });
    }
    visual(direction: TextStyle['direction'], owners: ReadonlyMap<number, Placed>) {
        const bidi = this.bidi(direction);
        return this.#visuals.getOrInsertComputed(bidi, () => {
            const order = bidi.visual(Span.of(this.text));
            const owned = order.map((logical, at) => Option.map(Option.fromUndefinedOr(owners.get(logical)), (unit): OwnedAt => ({ at, unit })));
            return { order, position: new Map(order.map((logical, at) => [logical, at] as const)), nearest: { left: carry(owned), right: carry(owned.toReversed()).toReversed() } };
        });
    }
    facing(preceding: Placed, following: Placed, owners: ReadonlyMap<number, Placed>): Option.Option<Facing> {
        const point = following.span.start;
        return Array.findFirst(this.runs.slice(preceding.run, following.run + 1), ({ span }) => span.contains(point - 1)).pipe(
            Option.flatMap(({ settings, size }) => {
                const { order, position, nearest } = this.visual(settings.direction, owners);
                const direction = this.bidi(settings.direction).directionAt(point - 1);
                return Option.fromUndefinedOr(position.get(point - 1)).pipe(
                    Option.flatMap((at) => Option.all({ near: Option.flatten(Array.get(nearest[Direction.toPhysical(direction, 'start')], at)), far: Option.flatten(Array.get(nearest[Direction.toPhysical(direction, 'end')], Direction.step(direction, at))) })),
                    Option.filter(({ near, far }) => near.unit.span.start < point && far.unit.span.start >= point),
                    Option.flatMap(({ near, far }) =>
                        Option.map(
                            familyOf(
                                near.unit,
                                far.unit,
                                Array.sort(order.slice(Math.min(near.at, far.at) + 1, Math.max(near.at, far.at)), Order.Number)
                                    .map((logical) => this.text.charAt(logical))
                                    .join(''),
                            ),
                            (scriptFamily) => ({ preceding: near.unit, following: far.unit, direction, scriptFamily, size }),
                        ),
                    ),
                );
            }),
        );
    }
    kernRun(index: number, candidates: readonly { readonly following: Placed; readonly adjacent: boolean; readonly facing: Option.Option<Facing> }[]) {
        const [faced, unfaced] = Array.partition(candidates, (candidate) => Option.match(candidate.facing, { onNone: () => Result.failVoid, onSome: (found) => Result.succeed({ ...found, point: candidate.following.span, adjacent: candidate.adjacent }) }));
        return Effect.forEach(faced, (pair) => this.kern(pair)).pipe(
            Effect.map((kerned) => ({ span: Array.getUnsafe(this.runs, index).span, rows: Array.getSomes(kerned.map(Struct.get('row'))), across: unfaced.length + kerned.filter(Struct.get('across')).length, calibrated: Array.getSomes(kerned.map(Struct.get('calibrated'))) })),
        );
    }
    kern({ preceding, following, direction, scriptFamily, size, point, adjacent }: Facing & { readonly point: Span; readonly adjacent: boolean }) {
        const seen = this.#seen.getOrInsertComputed(following.face, () => new Set());
        const fresh = !seen.has(scriptFamily);
        const calibration = Option.match(Option.fromUndefinedOr(CALIBRATIONS.get(following.face)?.get(scriptFamily)), {
            onSome: Effect.succeed,
            onNone: () => Effect.map(ScriptKerning[scriptFamily].calibrate(following.face), (calibrated) => CALIBRATIONS.getOrInsertComputed(following.face, () => new Map()).getOrInsertComputed(scriptFamily, () => calibrated)),
        });
        return Effect.map(calibration, (held) => {
            seen.add(scriptFamily);
            const bandsPerEm = Math.max(preceding.face.unitsPerEm, following.face.unitsPerEm);
            const scale = Array.getUnsafe(this.runs, preceding.run).size / Array.getUnsafe(this.runs, following.run).size;
            const [left, right] = Direction.toVisual(direction, this.profile(preceding, bandsPerEm, scale), this.profile(following, bandsPerEm, 1));
            const pair: Pair = { text: this.text, preceding, following, left, right, side: Direction.toPhysical(direction, 'end'), stated: adjacent && preceding.face === following.face && scale === 1 ? this.readStated(preceding, following) : 0, scale };
            const em = Array.getUnsafe(this.runs, following.run).size / size;
            const applied = preceding.run === following.run ? pair.stated : 0;
            const fitted = held.kern(pair, this.settings).pipe(
                Option.orElseSome(() => ({ kerning: pair.stated, rise: 0 })),
                Option.map(({ kerning, rise }) => ({ kerning: Math.max(kerning, -pair[Direction.toPhysical(direction, 'start')].advance), rise })),
                Option.filter(({ kerning, rise }) => Math.abs(kerning - applied) >= 1 / following.face.unitsPerEm || rise !== 0),
            );
            const across = Option.exists(fitted, ({ rise }) => rise !== 0 && following.span.start !== point.start);
            return {
                row: across ? Option.none() : Option.map(fitted, ({ kerning, rise }): Justification['run']['kerns'][number] => ({ index: point.start, length: point.length, kerning: kerning * em, stated: pair.stated * em, baselineShift: rise })),
                across,
                calibrated: fresh ? Option.map(held.fit, (fit) => ({ face: following.face, scriptFamily, ...fit })) : Option.none(),
            };
        });
    }
    readStated(preceding: Placed, following: Placed) {
        const [, placed] = Array.mapAccum(Array.range(preceding.run, following.run), 0, (at, index) => {
            const { span, settings } = Array.getUnsafe(this.runs, index);
            const { text, offset } = this.rewritten(index);
            return [at + text.length, { span, settings, at, text, offset }] as const;
        });
        const locate = (index: number, point: number) => {
            const { span, at, offset } = Array.getUnsafe(placed, index - preceding.run);
            return at + offset(point - span.start);
        };
        const kerning = this.#kernings
            .getOrInsertComputed(preceding.item, () => new Map())
            .getOrInsertComputed(following.item, () =>
                ShapedText.measureKerning(
                    following.face,
                    ShapedText.Run.make({
                        text: placed.map(Struct.get('text')).join(''),
                        item: Option.some(Span.make({ start: locate(preceding.run, preceding.item.start), end: locate(following.run, following.item.end) })),
                        direction: Option.some(Direction.ofLevel(following.level)),
                        features: placed.flatMap(({ text, settings, at }) => Record.collect(settings.features, (tag, value) => new Feature(tag, value, at, at + text.length))),
                    }),
                ),
            );
        return kerning(Span.make({ start: locate(preceding.run, preceding.span.start), end: locate(preceding.run, preceding.span.end) }), Span.make({ start: locate(following.run, following.span.start), end: locate(following.run, following.span.end) }));
    }
    profile(unit: Placed, bandsPerEm: number, scale: number) {
        return this.#profiles
            .getOrInsertComputed(unit, () => new Map())
            .getOrInsertComputed(bandsPerEm, () => new Map())
            .getOrInsertComputed(scale, () => Profile.of(this.shape(unit.run, unit.span, unit.level), unit.face, { bandsPerEm, scale }));
    }
    shape(index: number, span: Span, level: number) {
        const run = Array.getUnsafe(this.runs, index);
        return ShapedText.of(run.face, ShapedText.Run.make({ text: run.span.slice(this.text), item: Option.some(Span.make({ start: span.start - run.span.start, end: span.end - run.span.start })), direction: Option.some(Direction.ofLevel(level)) }), run.settings.character());
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const carry = (items: readonly Option.Option<OwnedAt>[]) =>
    Array.mapAccum(items, Option.none<OwnedAt>(), (last, held) => {
        const found = Option.orElse(held, () => last);
        return [found, found] as const;
    })[1];
const familyOf = (preceding: Placed, following: Placed, separator: string) =>
    Option.firstSomeOf([preceding.scriptFamily, following.scriptFamily]).pipe(Option.filter((family) => ScriptKerning[family].separators.test(separator) && (separator.length === 0 || Equal.equals(preceding.scriptFamily, following.scriptFamily))));

// --- [EXPORTS] -------------------------------------------------------------------------

export { OpticalKerning };
