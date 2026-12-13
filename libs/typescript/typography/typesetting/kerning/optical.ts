import { Array, Data, Effect, Filter, Function, MutableHashMap, Option, Order, Record, Result, Schema, Stream, Struct, UndefinedOr } from 'effect';
import { Feature } from 'harfbuzzjs';
import type { DataProvider } from 'icu';
import type { TypographyError } from '#/errors';
import type { Face } from '#/font/face';
import { Variations } from '#/font/variations';
import { JoinKerning } from '#/kerning/joins';
import { LetterKerning } from '#/kerning/letters';
import { Profile } from '#/kerning/profile';
import { ShapedText } from '#/shaping/shaped-text';
import { CharacterStyle } from '#/style/character';
import type { BidiInfo } from '#/text/bidi';
import { TextDirection } from '#/text/direction';
import { ScriptRun } from '#/text/script';
import { Span } from '#/text/span';
import { Words } from '#/text/words';

// --- [TYPES] ---------------------------------------------------------------------------

type Run = { readonly span: Span; readonly face: Face; readonly synthesis: typeof Face.Synthesis.Type; readonly style: CharacterStyle };
type Subject = Pick<Run, 'face' | 'synthesis' | 'style'> & { readonly script: ScriptRun['code'] };
type Placed = { readonly span: Span; readonly word: Span; readonly face: Face; readonly run: number; readonly item: ScriptRun; readonly level: number; readonly script: Option.Option<ScriptRun>; readonly cut: boolean };
type Calibrated = {
    readonly fit: Option.Option<{ readonly language: string; readonly pairs: number } & Prior>;
    readonly kern: (pair: { readonly text: string; readonly preceding: Placed; readonly following: Placed; readonly left: Profile; readonly right: Profile; readonly side: 'left' | 'right'; readonly stated: number; readonly scale: number }) => Option.Option<{ readonly kerning: number; readonly rise: number }>;
};
type Rule = {
    readonly units: (text: string, word: Span) => readonly Span[];
    readonly separators: RegExp;
    readonly calibrate: (context: Subject & { readonly settings: OpticalKerning }) => Effect.Effect<Calibrated, TypographyError>;
};
type Chosen = { readonly rule: Rule; readonly unit: Placed; readonly script: ScriptRun };
type Facing = { readonly preceding: Placed; readonly following: Placed; readonly point: Span; readonly direction: TextDirection; readonly chosen: Chosen };

// --- [CONSTANTS] -----------------------------------------------------------------------

const CHUNKS = /\P{White_Space}+/gu;
const LETTER = /\p{L}/u;
const RULES: Record<ScriptRun['spacing'], Option.Option<Rule>> = { other: Option.some(LetterKerning), cursive: Option.some(JoinKerning.kerning), block: Option.none(), clustered: Option.none() };

// --- [MODELS] --------------------------------------------------------------------------

class Prior extends Schema.Opaque<Prior>()(
    Schema.Struct({
        depth: Schema.Finite.check(Schema.isBetween({ minimum: 0, maximum: 1 })),
        scale: Schema.Finite.check(Schema.isBetween({ minimum: 0, maximum: 1 })),
        residual: Schema.Finite.check(Schema.isGreaterThanOrEqualTo(0)),
    }),
) {}

class OpticalKerning extends Schema.Class<OpticalKerning, { readonly brand: unique symbol }>('OpticalKerning')({
    joins: JoinKerning.pipe(Schema.withDecodingDefaultKey(Effect.succeed({})), Schema.withConstructorDefault(Effect.succeed(JoinKerning.make({})))),
    prior: Schema.OptionFromOptionalKey(Prior).pipe(Schema.withConstructorDefault(Effect.succeedNone)),
}) {
    kerns(bidi: BidiInfo, runs: Array.NonEmptyReadonlyArray<Run>, dictionaries?: Option.Option<DataProvider>) {
        return Stream.unwrap(
            UndefinedOr.match(dictionaries, { onUndefined: () => Words.dictionaries(bidi.text), onDefined: Effect.succeed }).pipe(
                Effect.map((loaded) => {
                    const session = new Session({ bidi, runs, settings: this, dictionaries: loaded });
                    return Stream.fromIterable(runs.keys()).pipe(Stream.mapEffect((index) => session.kernRun(index)));
                }),
            ),
        );
    }
}
class Session extends Data.Class<{ readonly bidi: BidiInfo; readonly runs: Array.NonEmptyReadonlyArray<Run>; readonly settings: OpticalKerning; readonly dictionaries: Option.Option<DataProvider> }> {
    readonly #shaping = this.runs.map(({ face, synthesis, style }) => {
        const set = CharacterStyle.make({ ...style, numberingSystem: Option.none() });
        return { font: Variations.font(face, style, synthesis), set, em: CharacterStyle.make({ ...set, tracking: 0 }) };
    });
    readonly #words = Words.of(
        this.bidi.text,
        this.runs.map(({ span, style }) => ({ span, language: style.language })),
        this.dictionaries,
    );
    readonly #chunks = this.bidi.text
        .matchAll(CHUNKS)
        .map((found) => Span.make({ start: found.index, end: found.index + found[0].length }))
        .toArray();
    readonly #profiles = new Map<Placed, Map<number, Map<number, Profile>>>();
    readonly #calibrations = new Map<Face, MutableHashMap.MutableHashMap<Omit<Subject, 'face'>, Calibrated>>();
    readonly #kernings = new Map<ScriptRun, Map<ScriptRun, (preceding: Span, following: Span) => number>>();
    readonly #units = this.runs.flatMap((run, index) => (run.style.kerning === 'optical' ? ScriptRun.of(this.bidi.text, run.span).flatMap((script) => this.bidi.runs(script.span).flatMap(({ span, level }) => this.place(index, ScriptRun.make({ ...script, span }), level))) : []));
    readonly #order = this.bidi.visual(Span.of(this.bidi.text));
    readonly #position = Array.sortWith(
        this.#order.map((logical, at) => ({ logical, at })),
        Struct.get('logical'),
        Order.Number,
    ).map(Struct.get('at'));
    readonly #extents = Array.sortWith(
        this.#units.map((unit) => {
            const positions = Array.map(Array.range(unit.span.start, unit.span.end - 1), (at) => Array.getUnsafe(this.#position, at));
            return { unit, low: Array.min(positions, Order.Number), high: Array.max(positions, Order.Number) };
        }),
        Struct.get('low'),
        Order.Number,
    );
    readonly #candidates = Map.groupBy(
        Array.filterMap(
            Array.window(this.#units, 2),
            Filter.fromPredicateOption(([preceding, following]) =>
                (following.cut ? Option.none() : choose(preceding, following, this.bidi.text.slice(preceding.span.end, following.span.start))).pipe(
                    Option.flatMap(() => Array.findFirstIndex(this.runs, ({ span }) => span.contains(following.span.start - 1))),
                    Option.map((held) => ({ held, facing: this.facing(following.span) })),
                ),
            ),
        ),
        Struct.get('held'),
    );

    place(index: number, item: ScriptRun, level: number): readonly Placed[] {
        const { face } = Array.getUnsafe(this.runs, index);
        const clusters = new Set(this.shape({ run: index, span: item.span, item, level }, Array.getUnsafe(this.#shaping, index).set).glyphs.map(Struct.get('cluster')));
        const script = LETTER.test(item.span.slice(this.bidi.text)) ? Option.some(item) : Option.none();
        const rule = Option.flatMap(script, ({ spacing }) => RULES[spacing]);
        const pieces = this.#chunks
            .filter((word) => word.overlaps(item.span))
            .flatMap((word) => {
                const numbers = this.#words.numbers(word);
                return Array.sortWith(
                    [
                        ...numbers,
                        ...Option.toArray(rule)
                            .flatMap((found) => found.units(this.bidi.text, word))
                            .filter(({ start }) => !numbers.some((number) => number.contains(start))),
                    ],
                    Struct.get('start'),
                    Order.Number,
                )
                    .filter((span) => span.overlaps(item.span))
                    .map((span) => ({ span: Span.make({ start: Math.max(span.start, item.span.start), end: Math.min(span.end, item.span.end) }), word, cut: span.start < item.span.start }));
            });
        const [, grouped] = Array.mapAccum(pieces, { group: 0, end: -1 }, (open, piece) => {
            const group = open.end === piece.span.start && !clusters.has(piece.span.start) ? open.group : open.group + 1;
            return [
                { group, end: piece.span.end },
                { ...piece, group },
            ] as const;
        });
        return Array.match(grouped, { onEmpty: Array.empty, onNonEmpty: Array.groupWith((left, right) => left.group === right.group) }).map((joined) => ({
            ...Struct.pick(Array.headNonEmpty(joined), ['word', 'cut']),
            span: Span.make({ start: Array.headNonEmpty(joined).span.start, end: Array.lastNonEmpty(joined).span.end }),
            face,
            run: index,
            item,
            level,
            script,
        }));
    }
    facing(point: Span): Option.Option<Facing> {
        const direction = this.bidi.directionAt(point.start - 1);
        return Array.get(this.#position, point.start - 1).pipe(
            Option.map((at) => ({ left: at - 1, right: at })[TextDirection.toPhysical(direction, 'end')]),
            Option.flatMap((gap) => Option.all([Array.findLast(this.#extents, ({ low }) => low <= gap), Array.findFirst(this.#extents, ({ high }) => high > gap)])),
            Option.flatMap(([left, right]) => {
                const [preceding, following] = TextDirection.toVisual(direction, left.unit, right.unit);
                return (
                    preceding.span.start < point.start && following.span.start >= point.start
                        ? choose(
                              preceding,
                              following,
                              Array.sort(this.#order.slice(left.high + 1, right.low), Order.Number)
                                  .map((logical) => this.bidi.text.charAt(logical))
                                  .join(''),
                          )
                        : Option.none()
                ).pipe(Option.map((chosen) => ({ preceding, following, point, direction, chosen })));
            }),
        );
    }
    kernRun(index: number) {
        const { span, style } = Array.getUnsafe(this.runs, index);
        const candidates = this.#candidates.get(index) ?? [];
        const faced = Array.filterMap(candidates, ({ facing }) => Result.fromOption(facing, Function.constVoid));
        return Effect.forEach(faced, (facing) => this.kern(facing, style.size)).pipe(
            Effect.map((kerned) => ({
                span,
                rows: Array.filterMap(kerned, ({ row }) => Result.fromOption(row, Function.constVoid)),
                across: candidates.length - faced.length + kerned.filter(Struct.get('across')).length,
                calibrated: Array.filterMap(kerned, ({ calibrated }) => Result.fromOption(calibrated, Function.constVoid)),
            })),
        );
    }
    calibration({ rule, unit, script }: Chosen) {
        const subject: Omit<Subject, 'face'> = { synthesis: Array.getUnsafe(this.runs, unit.run).synthesis, style: Array.getUnsafe(this.#shaping, unit.run).em, script: script.code };
        const calibrations = this.#calibrations.getOrInsertComputed(unit.face, MutableHashMap.empty);
        return calibrations.pipe(
            MutableHashMap.get(subject),
            Option.match({
                onSome: (calibrated) => Effect.succeed({ calibrated, fresh: false }),
                onNone: () =>
                    Effect.map(rule.calibrate({ ...subject, face: unit.face, settings: this.settings }), (calibrated) => {
                        MutableHashMap.set(calibrations, subject, calibrated);
                        return { calibrated, fresh: true };
                    }),
            }),
        );
    }
    kern({ preceding, following, point, direction, chosen }: Facing, size: number) {
        return Effect.map(this.calibration(chosen), ({ calibrated, fresh }) => {
            const bandsPerEm = Math.max(preceding.face.unitsPerEm, following.face.unitsPerEm);
            const scale = Array.getUnsafe(this.runs, preceding.run).style.size / Array.getUnsafe(this.runs, following.run).style.size;
            const profiles = { preceding: this.profile(preceding, bandsPerEm, scale), following: this.profile(following, bandsPerEm, 1) };
            const [left, right] = TextDirection.toVisual(direction, profiles.preceding, profiles.following);
            const adjacent = preceding.level === following.level && this.bidi.levels.slice(preceding.span.end, following.span.start).every((level) => level === following.level);
            const stated = adjacent && preceding.face === following.face && scale === 1 ? this.readStated(preceding, following) : 0;
            const applied = preceding.item === following.item ? stated : 0;
            const fitted = calibrated.kern({ text: this.bidi.text, preceding, following, left, right, side: TextDirection.toPhysical(direction, 'end'), stated, scale }).pipe(
                Option.orElseSome(() => ({ kerning: stated, rise: 0 })),
                Option.map(({ kerning, rise }) => ({ kerning: Math.max(kerning, -profiles.preceding.advance), rise })),
                Option.filter(({ kerning, rise }) => Math.abs(kerning - applied) >= 1 / following.face.unitsPerEm || rise !== 0),
            );
            const across = Option.exists(fitted, ({ rise }) => rise !== 0 && following.span.start !== point.start);
            const em = Array.getUnsafe(this.runs, following.run).style.size / size;
            return {
                row: across ? Option.none() : Option.map(fitted, ({ kerning, rise }): (typeof ShapedText.Run.Type)['kerns'][number] => ({ index: point.start, length: point.length, kerning: kerning * em, stated: stated * em, baselineShift: rise })),
                across,
                calibrated: fresh ? Option.map(calibrated.fit, (fit) => ({ face: chosen.unit.face, script: chosen.script.code, ...fit })) : Option.none(),
            };
        });
    }
    readStated(preceding: Placed, following: Placed) {
        const { font, set } = Array.getUnsafe(this.#shaping, following.run);
        return (
            this.#kernings
                .getOrInsertComputed(preceding.item, () => new Map())
                .getOrInsertComputed(following.item, () =>
                    ShapedText.measureKerning(
                        font,
                        ShapedText.Run.make({
                            text: this.bidi.text,
                            item: Option.some(Span.make({ start: preceding.item.span.start, end: following.item.span.end })),
                            direction: Option.some(TextDirection.ofLevel(following.level)),
                            features: this.runs.slice(preceding.run, following.run + 1).flatMap(({ span, style }) => Record.collect(style.resolveFeatures(false), (tag, value) => new Feature(tag, value, span.start, span.end))),
                        }),
                        set,
                    ),
                )(preceding.span, following.span) / set.size
        );
    }
    profile(unit: Placed, bandsPerEm: number, scale: number) {
        const { font, em } = Array.getUnsafe(this.#shaping, unit.run);
        return this.#profiles
            .getOrInsertComputed(unit, () => new Map())
            .getOrInsertComputed(bandsPerEm, () => new Map())
            .getOrInsertComputed(scale, () => Profile.of(this.shape(unit, em), font, { bandsPerEm, scale }));
    }
    shape({ run, span, item, level }: Pick<Placed, 'run' | 'span' | 'item' | 'level'>, style: CharacterStyle) {
        return ShapedText.of(Array.getUnsafe(this.#shaping, run).font, ShapedText.Run.make({ text: this.bidi.text, item: Option.some(span), script: Option.some(item.code), direction: Option.some(TextDirection.ofLevel(level)) }), style);
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const choose = (preceding: Placed, following: Placed, separator: string): Option.Option<Chosen> =>
    Option.firstSomeOf([preceding, following].map((unit) => Option.flatMap(unit.script, (script) => Option.map(RULES[script.spacing], (rule) => ({ rule, unit, script }))))).pipe(
        Option.filter(({ rule }) => rule.separators.test(separator) && Option.match(Option.all([preceding.script, following.script]), { onNone: () => separator.length === 0, onSome: ([first, second]) => first.code === second.code })),
    );

// --- [EXPORTS] -------------------------------------------------------------------------

export { OpticalKerning };
