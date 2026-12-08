import { Box } from '@rasm/vector/primitives/box';
import { Array, Function, Option, Record, Result, Schema, Struct } from 'effect';
import { Justification } from '#/composition/justification';
import { Face } from '#/font/face';
import { Variations } from '#/font/variations';
import { ShapedText } from '#/shaping/shaped-text';
import { CharacterStyle } from '#/style/character';
import { BidiInfo } from '#/text/bidi';
import { Direction } from '#/text/direction';
import { ScriptRun } from '#/text/script';
import { Span } from '#/text/span';
import { TextStyle } from '#/text/style';
import { Words } from '#/text/words';

// --- [TYPES] ---------------------------------------------------------------------------

type Styled = { readonly face: Face; readonly run: typeof ShapedText.Run.Type; readonly settings: TextStyle };

// --- [CONSTANTS] -----------------------------------------------------------------------

const ALIGNMENT_OFFSET = { start: 0, center: 0.5, end: 1, justified: 0 } as const;

// --- [MODELS] --------------------------------------------------------------------------

class Line extends Schema.Class<Line, { readonly brand: unique symbol }>('Line')({
    runs: Schema.NonEmptyArray(Schema.Struct({ shaped: ShapedText, ratios: Schema.Struct(Struct.Record(Struct.keys(TextStyle.fields.spacing.schema.fields), Schema.Finite)), level: Schema.Int })).annotate({ description: 'Shaped runs in logical order with bidi embedding levels' }),
    direction: Direction,
    ...Struct.Record(['offset', 'slack'], Schema.Finite),
    addedWidths: Schema.Record(Justification.Mechanism, Schema.Finite),
}) {
    static readonly natural = (runs: Array.NonEmptyReadonlyArray<Styled>) => {
        const { items, paragraph } = itemize(runs);
        return Justification.measureWidth(Array.map(items, Struct.get('item')), paragraph);
    };
    static readonly of = (runs: Array.NonEmptyReadonlyArray<Styled>, width: number, last = false): Line => {
        const { text, direction, items, paragraph } = itemize(runs);
        const alignment = Array.headNonEmpty(runs).settings.resolveLineAlignment({ last, single: Words.of(text, []).words.length <= 1 });
        const justified = Justification.justify(Array.map(items, Struct.get('item')), paragraph, { width, justified: alignment === 'justified' });
        const slack = width - Math.sumPrecise(justified.runs.map(({ shaped }) => shaped.advance()));
        return Line.make({ runs: Array.zipWith(justified.runs, items, (run, { level }) => ({ ...run, level })), direction, offset: slack * Direction.toLeftFraction(direction, ALIGNMENT_OFFSET[alignment]), slack, addedWidths: justified.addedWidths });
    };

    get advance() {
        return Math.sumPrecise(this.runs.map(({ shaped }) => shaped.advance()));
    }
    get extents() {
        const [, boxes] = Array.mapAccum(BidiInfo.reorder(this.runs), this.offset, (left, { shaped }) => [left + shaped.advance(), Option.map(shaped.extents(), (box) => Box.make({ ...box, x: box.x + left }))] as const);
        return Box.unionAll(Array.getSomes(boxes));
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const itemize = (runs: Array.NonEmptyReadonlyArray<Styled>) => {
    const [, placed] = Array.mapAccum(runs, 0, (at, { face, run, settings }) => {
        const formatted = ShapedText.formatDigits(run, settings.character());
        const span = Option.getOrElse(formatted.item, () => Span.of(formatted.text));
        const line = Span.make({ start: at, end: at + span.length });
        const resolved = Option.isSome(settings.numberingSystem) ? TextStyle.make({ ...settings, numberingSystem: Option.none() }) : settings;
        return [line.end, { face, run: formatted, settings: resolved, span, line }] as const;
    });
    const text = placed.map(({ run, span }) => span.slice(run.text)).join('');
    const kerns = placed.flatMap(({ run, span, line }) => run.kerns.filter(({ index }) => span.contains(index)).map((row) => ({ ...row, index: row.index - span.start + line.start })));
    const overrides = Array.filterMap(placed, ({ run, line }) => Option.match(run.direction, { onNone: () => Result.failVoid, onSome: (overriding) => Result.succeed({ span: line, direction: overriding }) }));
    const bidi = BidiInfo.of(text, Array.headNonEmpty(runs).settings.direction, overrides);
    const items = Array.flatMap(placed, ({ face, run, settings, span, line }) => {
        const style = CharacterStyle.make({ ...settings.character(), variations: Record.fromIterableWith(face.axes, ({ tag, value }) => [tag, value]) });
        const synthesis = Face.Synthesis.make({});
        const styled = { face, font: Variations.font(face, style, synthesis), synthesis, style, words: Words.of(run.text, []) };
        const cuts = Array.flatMap(Array.match(bidi.runs(line, Span.of(text)), { onEmpty: () => Array.of({ span: line, level: bidi.baseLevel(), direction: bidi.base() }), onNonEmpty: Function.identity }), ({ span: cut, level, direction }) =>
            Array.map(Array.match(ScriptRun.of(text, cut), { onEmpty: () => Array.of(ScriptRun.make({ span: cut, code: 'Zyyy', spacing: 'other' })), onNonEmpty: Function.identity }), (script) => ({ level, direction, script })),
        );
        return Array.map(cuts, ({ level, direction, script }) => {
            const item = Span.make({ start: span.start + script.span.start - line.start, end: span.start + script.span.end - line.start });
            const touching = kerns.filter(({ index, length }) => index - 1 < script.span.end && script.span.start < index + length).map((row) => ({ ...row, index: row.index - line.start + span.start }));
            return { level, item: { ...styled, script: ScriptRun.make({ ...script, span: item }), run: { ...run, item: Option.some(item), direction: Option.some(direction), kerns: touching } } };
        });
    });
    return { text, direction: bidi.base(), items, paragraph: Array.headNonEmpty(runs).settings.paragraph() };
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Line };
