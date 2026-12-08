import { Array, Data, Effect, Equal, Option, Order, Record, Result, Schema, Stream, Struct } from 'effect';
import { Feature } from 'harfbuzzjs';
import type { TypographyError } from '#/errors';
import type { Face } from '#/font/face';
import { JoinKerning } from '#/kerning/joins';
import { LetterKerning } from '#/kerning/letters';
import { Profile } from '#/kerning/profile';
import { ShapedText } from '#/shaping/shaped-text';
import { CharacterStyle } from '#/style/character';
import type { BidiInfo } from '#/text/bidi';
import { Direction } from '#/text/direction';
import { ScriptRun } from '#/text/script';
import { Span } from '#/text/span';
import { Words } from '#/text/words';

// --- [TYPES] ---------------------------------------------------------------------------

type Run = { readonly span: Span; readonly face: Face; readonly style: CharacterStyle };
type Placed = { readonly span: Span; readonly word: Span; readonly face: Face; readonly run: number; readonly item: Span; readonly level: number; readonly script: Option.Option<ScriptRun> };
type Pair = { readonly text: string; readonly preceding: Placed; readonly following: Placed; readonly left: Profile; readonly right: Profile; readonly side: 'left' | 'right'; readonly stated: number; readonly scale: number };
type Calibrated = {
    readonly fit: Option.Option<{ readonly language: string; readonly pairs: number } & Prior>;
    readonly kern: (pair: Pair) => Option.Option<{ readonly kerning: number; readonly rise: number }>;
};
type Rule = {
    readonly units: (text: string, chunk: Span) => readonly Span[];
    readonly separators: RegExp;
    readonly calibrate: (context: { readonly face: Face; readonly script: ScriptRun['code']; readonly language: CharacterStyle['language']; readonly settings: OpticalKerning }) => Effect.Effect<Calibrated, TypographyError>;
};
type Chosen = { readonly rule: Rule; readonly unit: Placed; readonly script: ScriptRun };
type Facing = { readonly preceding: Placed; readonly following: Placed; readonly direction: Direction; readonly chosen: Chosen; readonly size: number };
type OwnedAt = { readonly at: number; readonly unit: Placed };

// --- [CONSTANTS] -----------------------------------------------------------------------

const [CHUNKS, LETTER] = [/\P{White_Space}+/gu, /\p{L}/u] as const;
const RULES: Record<ScriptRun['spacing'], Option.Option<Rule>> = { other: Option.some(LetterKerning), cursive: Option.some(JoinKerning.kerning), block: Option.none(), clustered: Option.none() };

// --- [MODELS] --------------------------------------------------------------------------

class Prior extends Schema.Opaque<Prior>()(
    Schema.Struct({
        depth: Schema.Finite.check(Schema.isBetween({ minimum: 0, maximum: 1 })).annotate({ description: 'Ink depth each gap reads, fraction of x-height' }),
        scale: Schema.Finite.check(Schema.isBetween({ minimum: 0, maximum: 1 })).annotate({ description: 'Share of the outline correction applied' }),
        residual: Schema.Finite.check(Schema.isGreaterThanOrEqualTo(0)).annotate({ description: 'Em below which a correction rounds to zero' }),
    }).annotate({ description: 'Fit another face calibrated, read by a face with no kerned pairs' }),
) {}

class OpticalKerning extends Schema.Class<OpticalKerning, { readonly brand: unique symbol }>('OpticalKerning')({
    joins: JoinKerning.pipe(Schema.withDecodingDefaultKey(Effect.succeed({})), Schema.withConstructorDefault(Effect.succeed(JoinKerning.make({})))),
    prior: Schema.OptionFromOptionalKey(Prior).pipe(Schema.withConstructorDefault(Effect.succeedNone)),
}) {
    kerns(bidi: BidiInfo, runs: Array.NonEmptyReadonlyArray<Run>) {
        return Stream.suspend(() => {
            const session = new Session({ text: bidi.text, bidi, runs, settings: this });
            const units = runs.flatMap((_, index) => session.units(index));
            const owners = new Map(units.flatMap((unit) => Array.range(unit.span.start, unit.span.end - 1).map((at) => [at, unit] as const)));
            const candidates = Array.filterMap(Array.window(units, 2), ([preceding, following]) => {
                const paired = Option.isSome(choose(preceding, following, bidi.text.slice(preceding.span.end, following.span.start)));
                const adjacent = preceding.level === following.level && bidi.levels.slice(preceding.span.end, following.span.start).every((level) => level === following.level);
                return paired ? Result.succeed({ following, adjacent, facing: session.facing(preceding, following, owners) }) : Result.failVoid;
            });
            const byRun = Map.groupBy(candidates, ({ following }) => following.run);
            return Stream.fromIterable(runs.keys()).pipe(Stream.mapEffect((index) => session.kernRun(index, byRun.get(index) ?? [])));
        });
    }
}
class Session extends Data.Class<{ readonly text: string; readonly bidi: BidiInfo; readonly runs: Array.NonEmptyReadonlyArray<Run>; readonly settings: OpticalKerning }> {
    readonly #styles = this.runs.map(({ style }) => ({ em: CharacterStyle.make({ ...style, size: 1, tracking: 0 }), stated: CharacterStyle.make({ language: style.language }) }));
    readonly #rewrites = new Map<number, ReturnType<CharacterStyle['formatDigits']>>();
    readonly #visuals = new Map<ReadonlyMap<number, Placed>, { readonly order: readonly number[]; readonly position: ReadonlyMap<number, number>; readonly nearest: Record<'left' | 'right', readonly Option.Option<OwnedAt>[]> }>();
    readonly #profiles = new Map<Placed, Map<number, Map<number, Profile>>>();
    readonly #calibrations = new Map<Face, Map<ScriptRun['code'], Map<string | undefined, Calibrated>>>();
    readonly #kernings = new Map<Span, Map<Span, (preceding: Span, following: Span) => number>>();
    readonly #scripts = ScriptRun.of(this.text);
    readonly #words = Words.of(
        this.text,
        this.runs.map(({ span, style }) => ({ span, language: style.language })),
    );

    rewritten(index: number) {
        return this.#rewrites.getOrInsertComputed(index, () => {
            const { span, style } = Array.getUnsafe(this.runs, index);
            return style.formatDigits(span.slice(this.text));
        });
    }
    units(index: number): readonly Placed[] {
        const run = Array.getUnsafe(this.runs, index);
        const items = this.bidi
            .runs(run.span)
            .flatMap(({ span, level }) => Array.filterMap(this.#scripts, (script) => (script.span.overlaps(span) ? Result.succeed({ item: Span.make({ start: Math.max(script.span.start, span.start), end: Math.min(script.span.end, span.end) }), level, resolved: script }) : Result.failVoid)));
        return run.style.kerning === 'optical' ? items.flatMap((item) => this.place(index, item)) : [];
    }
    place(index: number, { item, level, resolved }: Pick<Placed, 'item' | 'level'> & { readonly resolved: ScriptRun }): readonly Placed[] {
        const run = Array.getUnsafe(this.runs, index);
        const { offset } = this.rewritten(index);
        const clusters = new Set(this.shape({ run: index, span: item, level }, run.style).glyphs.map(Struct.get('cluster')));
        const covered = new Set(this.#words.numbers(item).flatMap(({ start, end }) => Array.range(start, end - 1)));
        const script = Option.liftPredicate(resolved, () => LETTER.test(item.slice(this.text)));
        const units = Option.match(
            Option.flatMap(script, ({ spacing }) => RULES[spacing]),
            { onNone: () => () => [], onSome: (rule) => (word: Span) => rule.units(this.text, word) },
        );
        const spans = item
            .slice(this.text)
            .matchAll(CHUNKS)
            .map((found) => Span.make({ start: item.start + found.index, end: item.start + found.index + found[0].length }))
            .toArray()
            .flatMap((word) => Array.sortWith([...this.#words.numbers(word), ...units(word).filter(({ start }) => !covered.has(start))], Struct.get('start'), Order.Number).map((span) => ({ span, word })));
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
            item,
            level,
            script,
        }));
    }
    visual(owners: ReadonlyMap<number, Placed>) {
        return this.#visuals.getOrInsertComputed(owners, () => {
            const order = this.bidi.visual(Span.of(this.text));
            const owned = order.map((logical, at) => Option.map(Option.fromUndefinedOr(owners.get(logical)), (unit): OwnedAt => ({ at, unit })));
            return { order, position: new Map(order.map((logical, at) => [logical, at] as const)), nearest: { left: carry(owned), right: carry(owned.toReversed()).toReversed() } };
        });
    }
    facing(preceding: Placed, following: Placed, owners: ReadonlyMap<number, Placed>): Option.Option<Facing> {
        const point = following.span.start;
        const { order, position, nearest } = this.visual(owners);
        const direction = this.bidi.directionAt(point - 1);
        const end = Direction.toPhysical(direction, 'end');
        return Option.all({ held: Array.findFirst(this.runs.slice(preceding.run, following.run + 1), ({ span }) => span.contains(point - 1)), at: Option.fromUndefinedOr(position.get(point - 1)) }).pipe(
            Option.flatMap(({ held, at }) =>
                Option.all({ near: Option.flatten(Array.get(nearest[Direction.toPhysical(direction, 'start')], at)), far: Option.flatten(Array.get(nearest[end], { left: at - 1, right: at + 1 }[end])) }).pipe(
                    Option.filter(({ near, far }) => near.unit.span.start < point && far.unit.span.start >= point),
                    Option.flatMap(({ near, far }) =>
                        Option.map(
                            choose(
                                near.unit,
                                far.unit,
                                Array.sort(order.slice(Math.min(near.at, far.at) + 1, Math.max(near.at, far.at)), Order.Number)
                                    .map((logical) => this.text.charAt(logical))
                                    .join(''),
                            ),
                            (chosen) => ({ preceding: near.unit, following: far.unit, direction, chosen, size: held.style.size }),
                        ),
                    ),
                ),
            ),
        );
    }
    kernRun(index: number, candidates: readonly { readonly following: Placed; readonly adjacent: boolean; readonly facing: Option.Option<Facing> }[]) {
        const [faced, unfaced] = Array.partition(candidates, (candidate) => Option.match(candidate.facing, { onNone: () => Result.failVoid, onSome: (found) => Result.succeed({ ...found, point: candidate.following.span, adjacent: candidate.adjacent }) }));
        return Effect.forEach(faced, (pair) => this.kern(pair)).pipe(
            Effect.map((kerned) => ({ span: Array.getUnsafe(this.runs, index).span, rows: Array.getSomes(kerned.map(Struct.get('row'))), across: unfaced.length + kerned.filter(Struct.get('across')).length, calibrated: Array.getSomes(kerned.map(Struct.get('calibrated'))) })),
        );
    }
    calibration({ rule, unit, script }: Chosen, face: Face) {
        const { language } = Array.getUnsafe(this.runs, unit.run).style;
        const held = this.#calibrations.getOrInsertComputed(face, () => new Map()).getOrInsertComputed(script.code, () => new Map());
        return Option.match(Option.fromUndefinedOr(held.get(Option.getOrUndefined(language))), {
            onSome: (calibrated) => Effect.succeed({ calibrated, fresh: false }),
            onNone: () => Effect.map(rule.calibrate({ face, script: script.code, language, settings: this.settings }), (calibrated) => ({ calibrated: held.getOrInsertComputed(Option.getOrUndefined(language), () => calibrated), fresh: true })),
        });
    }
    kern({ preceding, following, direction, chosen, size, point, adjacent }: Facing & { readonly point: Span; readonly adjacent: boolean }) {
        return Effect.map(this.calibration(chosen, following.face), ({ calibrated, fresh }) => {
            const bandsPerEm = Math.max(preceding.face.unitsPerEm, following.face.unitsPerEm);
            const scale = Array.getUnsafe(this.runs, preceding.run).style.size / Array.getUnsafe(this.runs, following.run).style.size;
            const [left, right] = Direction.toVisual(direction, this.profile(preceding, bandsPerEm, scale), this.profile(following, bandsPerEm, 1));
            const pair: Pair = { text: this.text, preceding, following, left, right, side: Direction.toPhysical(direction, 'end'), stated: adjacent && preceding.face === following.face && scale === 1 ? this.readStated(preceding, following) : 0, scale };
            const em = Array.getUnsafe(this.runs, following.run).style.size / size;
            const applied = preceding.run === following.run ? pair.stated : 0;
            const fitted = calibrated.kern(pair).pipe(
                Option.orElseSome(() => ({ kerning: pair.stated, rise: 0 })),
                Option.map(({ kerning, rise }) => ({ kerning: Math.max(kerning, -pair[Direction.toPhysical(direction, 'start')].advance), rise })),
                Option.filter(({ kerning, rise }) => Math.abs(kerning - applied) >= 1 / following.face.unitsPerEm || rise !== 0),
            );
            const across = Option.exists(fitted, ({ rise }) => rise !== 0 && following.span.start !== point.start);
            return {
                row: across ? Option.none() : Option.map(fitted, ({ kerning, rise }): (typeof ShapedText.Run.Type)['kerns'][number] => ({ index: point.start, length: point.length, kerning: kerning * em, stated: pair.stated * em, baselineShift: rise })),
                across,
                calibrated: fresh ? Option.map(calibrated.fit, (fit) => ({ face: following.face, script: chosen.script.code, ...fit })) : Option.none(),
            };
        });
    }
    readStated(preceding: Placed, following: Placed) {
        const [, placed] = Array.mapAccum(Array.range(preceding.run, following.run), 0, (at, index) => {
            const { span, style } = Array.getUnsafe(this.runs, index);
            const { text, offset } = this.rewritten(index);
            return [at + text.length, { span, style, at, text, offset }] as const;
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
                        features: placed.flatMap(({ text, style, at }) => Record.collect(style.features, (tag, value) => new Feature(tag, value, at, at + text.length))),
                    }),
                    Array.getUnsafe(this.#styles, following.run).stated,
                ),
            );
        return kerning(Span.make({ start: locate(preceding.run, preceding.span.start), end: locate(preceding.run, preceding.span.end) }), Span.make({ start: locate(following.run, following.span.start), end: locate(following.run, following.span.end) }));
    }
    profile(unit: Placed, bandsPerEm: number, scale: number) {
        return this.#profiles
            .getOrInsertComputed(unit, () => new Map())
            .getOrInsertComputed(bandsPerEm, () => new Map())
            .getOrInsertComputed(scale, () => Profile.of(this.shape(unit, Array.getUnsafe(this.#styles, unit.run).em), unit.face, { bandsPerEm, scale }));
    }
    shape({ run: index, span, level }: Pick<Placed, 'run' | 'span' | 'level'>, style: CharacterStyle) {
        const run = Array.getUnsafe(this.runs, index);
        return ShapedText.of(run.face, ShapedText.Run.make({ text: run.span.slice(this.text), item: Option.some(Span.make({ start: span.start - run.span.start, end: span.end - run.span.start })), direction: Option.some(Direction.ofLevel(level)) }), style);
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const carry = (items: readonly Option.Option<OwnedAt>[]) =>
    Array.mapAccum(items, Option.none<OwnedAt>(), (last, held) => {
        const found = Option.orElse(held, () => last);
        return [found, found] as const;
    })[1];
const choose = (preceding: Placed, following: Placed, separator: string): Option.Option<Chosen> =>
    Option.firstSomeOf([preceding, following].map((unit) => Option.flatMap(unit.script, (script) => Option.map(RULES[script.spacing], (rule) => ({ rule, unit, script }))))).pipe(
        Option.filter(({ rule }) => rule.separators.test(separator) && (separator.length === 0 || preceding.script.pipe(Option.map(Struct.get('code')), Equal.equals(Option.map(following.script, Struct.get('code')))))),
    );

// --- [EXPORTS] -------------------------------------------------------------------------

export { OpticalKerning };
