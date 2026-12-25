import { Bidi, BidiClass } from '@rasm/icu/icu4x';
import { Array, Data, Option, Struct } from 'effect';
import { TextDirection } from '#/text/direction';
import { Span } from '#/text/span';

// --- [VALUES] --------------------------------------------------------------------------

const BIDI = new Bidi();
const UTF8 = new TextEncoder();
const OVERRIDE = { open: { LTR: '\u{202D}', RTL: '\u{202E}' }, close: '\u{202C}' } as const satisfies { readonly open: Record<TextDirection, string>; readonly close: string };
const SEPARATORS = new Set([BidiClass.ParagraphSeparator, BidiClass.SegmentSeparator]);
const REMOVED = new Set([BidiClass.LeftToRightEmbedding, BidiClass.RightToLeftEmbedding, BidiClass.LeftToRightOverride, BidiClass.RightToLeftOverride, BidiClass.PopDirectionalFormat, BidiClass.BoundaryNeutral]);
const TRAILING = new Set([BidiClass.WhiteSpace, BidiClass.LeftToRightIsolate, BidiClass.RightToLeftIsolate, BidiClass.FirstStrongIsolate, BidiClass.PopDirectionalIsolate, ...REMOVED]);

// --- [TYPES] ---------------------------------------------------------------------------

class BidiLevels extends Data.Class<{ readonly text: string; readonly levels: readonly number[]; readonly paragraphs: Array.NonEmptyReadonlyArray<{ readonly span: Span; readonly level: number }> }> {
    static readonly of = (text: string, { direction, overrides = [] }: { readonly direction?: TextDirection | undefined; readonly overrides?: readonly { readonly span: Span; readonly direction: TextDirection }[] } = {}): BidiLevels => {
        const units = scalars(text, Span.of(text));
        const forced = Span.locate(overrides);
        const [, marked] = Array.mapAccum(units, Option.none<TextDirection>(), (open, { start, character, kind }) => {
            const wanted = kind === BidiClass.ParagraphSeparator ? Option.none() : Option.map(forced.at(start), Struct.get('direction'));
            const controls = Option.getOrUndefined(open) === Option.getOrUndefined(wanted) ? [] : Array.getSomes([Option.as(open, OVERRIDE.close), Option.map(wanted, (held) => OVERRIDE.open[held])]);
            return [wanted, [...controls.map((control) => ({ marked: control, start, length: 0 })), { marked: character, start, length: character.length }]] as const;
        });
        const terminated = units.at(-1)?.kind === BidiClass.ParagraphSeparator;
        const pieces = [...marked.flat(), ...(terminated ? [] : [{ marked: '\u{2029}', start: text.length, length: 0 }])];
        const [, placed] = Array.mapAccum(pieces, 0, (byte, piece) => [byte + UTF8.encode(piece.marked).length, { ...piece, byte }] as const);
        const info = BIDI.forText(pieces.map(Struct.get('marked')).join(''), direction === undefined ? null : TextDirection.level(direction));
        const starts = new Map(placed.map(({ byte, start }) => [byte, start] as const));
        const ends = Array.makeBy(info.paragraphCount, (at) => info.paragraphAt(at)?.rangeEnd ?? info.size);
        const [, paragraphs] = Array.mapAccum(ends, 0, (start, rangeEnd) => {
            const end = starts.get(rangeEnd) ?? text.length;
            return [end, { span: Span.between(start, end), level: info.levelAt(rangeEnd - 1) }] as const;
        });
        return new BidiLevels({ text, levels: placed.filter(({ length }) => length > 0).flatMap(({ byte, length }) => Array.replicate(info.levelAt(byte), length)), paragraphs });
    };
    static readonly reorder = <A extends { readonly level: number }>(items: readonly A[]): readonly A[] => BIDI.reorderVisual(items.map(Struct.get('level'))).asSlice.map((at) => Array.getUnsafe(items, at));

    base() {
        return TextDirection.ofLevel(Array.headNonEmpty(this.paragraphs).level);
    }
    levelAt(offset: number) {
        return this.levels[offset] ?? Array.lastNonEmpty(this.paragraphs).level;
    }
    directionAt(offset: number) {
        return TextDirection.ofLevel(this.levelAt(offset));
    }
    runs(span: Span, line?: Span) {
        const reset = line === undefined ? [] : this.line(line);
        return this.#within(span).flatMap(({ span: within }) =>
            Array.match(
                Array.makeBy(within.length, (index) => ({ start: within.start + index, level: reset[within.start + index - (line?.start ?? 0)] ?? this.levelAt(within.start + index) })),
                { onEmpty: Array.empty, onNonEmpty: Array.groupWith((left, right) => left.level === right.level) },
            ).map((group) => {
                const { start, level } = Array.headNonEmpty(group);
                return { span: Span.between(start, start + group.length), level, direction: TextDirection.ofLevel(level) };
            }),
        );
    }
    line(span: Span) {
        return this.#reset(span).flatMap((reset) => reset.flatMap(({ character, level }) => Array.replicate(level, character.length)));
    }
    visual(span: Span) {
        return this.#reset(span).flatMap((reset) => BidiLevels.reorder(reset).flatMap(({ start, character }) => Array.makeBy(character.length, (unit) => start + unit)));
    }
    #within(span: Span) {
        return this.paragraphs.filter((paragraph) => paragraph.span.overlaps(span)).map(({ span: paragraph, level }) => ({ span: paragraph.clip(span), level }));
    }
    #reset(span: Span) {
        return this.#within(span).map(({ span: within, level }) => {
            const [, forward] = Array.mapAccum(scalars(this.text, within), level, (previous, scalar) => {
                const own = REMOVED.has(scalar.kind) ? previous : this.levelAt(scalar.start);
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

const scalars = (text: string, span: Span) => Array.mapAccum(span.slice(text), span.start, (start, character) => [start + character.length, { start, character, kind: BidiClass.forChar(character.toWellFormed().codePointAt(0) ?? 0) }] as const)[1];

// --- [EXPORTS] -------------------------------------------------------------------------

export { BidiLevels };
