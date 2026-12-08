import { Array, Data, Equal, Option, Result, Struct } from 'effect';
import { Bidi, BidiClass } from 'icu';
import { Direction } from '#/text/direction';
import { Span } from '#/text/span';

// --- [CONSTANTS] -----------------------------------------------------------------------

const BIDI = new Bidi();
const UTF8 = new TextEncoder();
const OVERRIDE = { open: { LTR: '\u{202D}', RTL: '\u{202E}' }, close: '\u{202C}' } as const satisfies { readonly open: Record<Direction, string>; readonly close: string };
const SEPARATORS = new Set([BidiClass.ParagraphSeparator, BidiClass.SegmentSeparator]);
const REMOVED = new Set([BidiClass.LeftToRightEmbedding, BidiClass.RightToLeftEmbedding, BidiClass.LeftToRightOverride, BidiClass.RightToLeftOverride, BidiClass.PopDirectionalFormat, BidiClass.BoundaryNeutral]);
const TRAILING = new Set([BidiClass.WhiteSpace, BidiClass.FirstStrongIsolate, BidiClass.LeftToRightIsolate, BidiClass.RightToLeftIsolate, BidiClass.PopDirectionalIsolate, ...REMOVED]);

// --- [MODELS] --------------------------------------------------------------------------

class BidiInfo extends Data.Class<{ readonly text: string; readonly levels: readonly number[]; readonly paragraphs: Array.NonEmptyReadonlyArray<{ readonly span: Span; readonly level: number }> }> {
    static readonly of = (text: string, base: Option.Option<Direction>, overrides: readonly { readonly span: Span; readonly direction: Direction }[] = []): BidiInfo => {
        const units = scalars(text, Span.of(text));
        const [, marked] = Array.mapAccum(units, Option.none<Direction>(), (open, { start, character, kind }) => {
            const wanted = Array.findFirst(overrides, ({ span }) => span.contains(start)).pipe(
                Option.map(Struct.get('direction')),
                Option.filter(() => kind !== BidiClass.ParagraphSeparator),
            );
            const controls = Equal.equals(open, wanted) ? [] : Array.getSomes([Option.as(open, OVERRIDE.close), Option.map(wanted, (direction) => OVERRIDE.open[direction])]);
            return [wanted, [...controls.map((control) => ({ marked: control, start, length: 0 })), { marked: character, start, length: character.length }]] as const;
        });
        const terminated = Option.exists(Array.last(units), ({ kind }) => kind === BidiClass.ParagraphSeparator);
        const pieces = [...marked.flat(), ...(terminated ? [] : [{ marked: '\u{2029}', start: text.length, length: 0 }])];
        const [, placed] = Array.mapAccum(pieces, 0, (byte, piece) => [byte + UTF8.encode(piece.marked).length, { ...piece, byte }] as const);
        const info = BIDI.forText(pieces.map(Struct.get('marked')).join(''), base.pipe(Option.map(Direction.level), Option.getOrNull));
        const [, paragraphs] = Array.mapAccum(
            Array.makeBy(info.paragraphCount, (at) => info.paragraphAt(at)?.rangeEnd ?? info.size),
            0,
            (start, rangeEnd) => {
                const end = Array.findFirst(placed, ({ byte }) => byte >= rangeEnd).pipe(Option.match({ onNone: () => text.length, onSome: Struct.get('start') }));
                return [end, { span: Span.make({ start, end }), level: info.levelAt(rangeEnd - 1) }] as const;
            },
        );
        return new BidiInfo({ text, levels: placed.filter(({ length }) => length > 0).flatMap(({ byte, length }) => Array.replicate(info.levelAt(byte), length)), paragraphs });
    };
    static readonly reorder = <A extends { readonly level: number }>(items: readonly A[]): readonly A[] => BIDI.reorderVisual(items.map(Struct.get('level'))).asSlice.map((at) => Array.getUnsafe(items, at));

    base() {
        return Direction.ofLevel(this.baseLevel());
    }
    baseLevel() {
        return Array.headNonEmpty(this.paragraphs).level;
    }
    directionAt(offset: number) {
        return Direction.ofLevel(Option.getOrElse(Array.get(this.levels, offset), () => Array.lastNonEmpty(this.paragraphs).level));
    }
    runs(span: Span, line?: Span) {
        const levels = line === undefined ? this.levels : [...this.levels.slice(0, line.start), ...this.line(line), ...this.levels.slice(line.end)];
        return this.#within(span).flatMap(({ span: within }) => {
            const [, runs] = Array.mapAccum(
                Array.groupWith(
                    Array.makeBy(within.length, (at) => Array.getUnsafe(levels, within.start + at)),
                    (left, right) => left === right,
                ),
                within.start,
                (start, group) => {
                    const level = Array.headNonEmpty(group);
                    return [start + group.length, { span: Span.make({ start, end: start + group.length }), level, direction: Direction.ofLevel(level) }] as const;
                },
            );
            return runs;
        });
    }
    line(span: Span) {
        return this.#reset(span)
            .flat()
            .flatMap(({ character, level }) => Array.replicate(level, character.length));
    }
    visual(span: Span) {
        return this.#reset(span).flatMap((reset) => BidiInfo.reorder(reset).flatMap(({ start, character }) => Array.makeBy(character.length, (unit) => start + unit)));
    }
    #within(span: Span) {
        return Array.filterMap(this.paragraphs, ({ span: paragraph, level }) => {
            const start = Math.max(span.start, paragraph.start);
            const end = Math.min(span.end, paragraph.end);
            return start < end ? Result.succeed({ span: Span.make({ start, end }), level }) : Result.failVoid;
        });
    }
    #reset(span: Span) {
        return this.#within(span).map(({ span: within, level }) => {
            const [, forward] = Array.mapAccum(scalars(this.text, within), level, (previous, scalar) => {
                const own = REMOVED.has(scalar.kind) ? previous : Array.getUnsafe(this.levels, scalar.start);
                return [SEPARATORS.has(scalar.kind) ? level : own, { ...scalar, level: own }] as const;
            });
            const [, backward] = Array.mapAccum(forward.toReversed(), true, (resetting, scalar) => {
                const reset = SEPARATORS.has(scalar.kind) || (resetting && TRAILING.has(scalar.kind));
                return [reset, reset ? { ...scalar, level } : scalar] as const;
            });
            return backward.toReversed();
        });
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const scalars = (text: string, span: Span) => Array.mapAccum(span.slice(text), span.start, (start, character) => [start + character.length, { start, character, kind: BidiClass.forChar(character.codePointAt(0) ?? 0) }] as const)[1];

// --- [EXPORTS] -------------------------------------------------------------------------

export { BidiInfo };
