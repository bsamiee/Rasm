import { Bidi, BidiClass } from '@rasm/icu/icu4x';
import { Array, Data, Option, Struct } from 'effect';
import { TextDirection } from '#/text/direction';
import { Span } from '#/text/span';

// --- [VALUES] --------------------------------------------------------------------------

const BIDI = new Bidi();
const OVERRIDE = { open: { LTR: '\u{202D}', RTL: '\u{202E}' }, close: '\u{202C}' } as const satisfies { readonly open: Record<TextDirection, string>; readonly close: string };
const REMOVED = new Set([BidiClass.LeftToRightEmbedding, BidiClass.RightToLeftEmbedding, BidiClass.LeftToRightOverride, BidiClass.RightToLeftOverride, BidiClass.PopDirectionalFormat, BidiClass.BoundaryNeutral]);
const SEPARATORS = new Set([BidiClass.ParagraphSeparator, BidiClass.SegmentSeparator]);
const TRAILING = new Set([BidiClass.WhiteSpace, BidiClass.LeftToRightIsolate, BidiClass.RightToLeftIsolate, BidiClass.FirstStrongIsolate, BidiClass.PopDirectionalIsolate, ...REMOVED]);
const UTF8 = new TextEncoder();

// --- [TYPES] ---------------------------------------------------------------------------

class BidiLevels extends Data.Class<{ readonly text: string; readonly levels: readonly number[]; readonly paragraphs: Array.NonEmptyReadonlyArray<{ readonly span: Span; readonly level: number }> }> {
    static readonly of = (text: string, { direction, overrides = [] }: { readonly direction?: TextDirection | undefined; readonly overrides?: readonly { readonly span: Span; readonly direction: TextDirection }[] } = {}): BidiLevels => {
        const units = scalars(text, Span.of(text));
        const forced = Span.locate(overrides);
        const [, runs] = Array.mapAccum(units, Option.none<TextDirection>(), (open, { start, character, kind }) => {
            const override = kind === BidiClass.ParagraphSeparator ? Option.none() : Option.map(forced.at(start), Struct.get('direction'));
            const controls = Option.getOrUndefined(open) === Option.getOrUndefined(override) ? [] : Array.getSomes([Option.as(open, OVERRIDE.close), Option.map(override, (forcedDirection) => OVERRIDE.open[forcedDirection])]);
            return [override, [...controls.map((control) => ({ text: control, start, length: 0 })), { text: character, start, length: character.length }]] as const;
        });
        const terminated = units.at(-1)?.kind === BidiClass.ParagraphSeparator;
        const pieces = [...runs.flat(), ...(terminated ? [] : [{ text: '\u{2029}', start: text.length, length: 0 }])];
        const [, placements] = Array.mapAccum(pieces, 0, (byte, piece) => [byte + UTF8.encode(piece.text).length, { ...piece, byte }] as const);
        const info = BIDI.forText(pieces.map(Struct.get('text')).join(''), direction === undefined ? null : TextDirection.level(direction));
        const starts = new Map(placements.map(({ byte, start }) => [byte, start] as const));
        const ends = Array.makeBy(info.paragraphCount, (index) => info.paragraphAt(index)?.rangeEnd ?? info.size);
        const [, paragraphs] = Array.mapAccum(ends, 0, (start, rangeEnd) => {
            const end = starts.get(rangeEnd) ?? text.length;
            return [end, { span: Span.between(start, end), level: info.levelAt(rangeEnd - 1) }] as const;
        });
        return new BidiLevels({ text, levels: placements.filter(({ length }) => length > 0).flatMap(({ byte, length }) => Array.replicate(info.levelAt(byte), length)), paragraphs });
    };

    static readonly reorder = <A extends { readonly level: number }>(items: readonly A[]): readonly A[] => BIDI.reorderVisual(items.map(Struct.get('level'))).asSlice.map((index) => Array.getUnsafe(items, index));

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
        return this.#within(span).flatMap(({ span: range }) =>
            Array.match(
                Array.makeBy(range.length, (index) => ({ start: range.start + index, level: reset[range.start + index - (line?.start ?? 0)] ?? this.levelAt(range.start + index) })),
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
        return this.#within(span).map(({ span: range, level }) => {
            const [, forward] = Array.mapAccum(scalars(this.text, range), level, (previous, scalar) => {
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
