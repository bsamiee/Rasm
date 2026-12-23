import { Array, Data, Equal, Iterable, Option, pipe, Struct } from 'effect';
import { Bidi, BidiClass } from 'icu';
import { TextDirection } from '#/text/direction';
import { Span } from '#/text/span';

// --- [VALUES] --------------------------------------------------------------------------

const BIDI = new Bidi();
const UTF8 = new TextEncoder();
const OVERRIDE = { open: { LTR: '\u{202D}', RTL: '\u{202E}' }, close: '\u{202C}' } as const satisfies { readonly open: Record<TextDirection, string>; readonly close: string };
const SEPARATORS = new Set([BidiClass.ParagraphSeparator, BidiClass.SegmentSeparator]);
const REMOVED = new Set([BidiClass.LeftToRightEmbedding, BidiClass.RightToLeftEmbedding, BidiClass.LeftToRightOverride, BidiClass.RightToLeftOverride, BidiClass.PopDirectionalFormat, BidiClass.BoundaryNeutral]);
const ISOLATES = new Map([...[BidiClass.LeftToRightIsolate, BidiClass.RightToLeftIsolate, BidiClass.FirstStrongIsolate].map((kind) => [kind, 1] as const), [BidiClass.PopDirectionalIsolate, -1]]);
const STRONG = new Map([[BidiClass.LeftToRight, 0], ...[BidiClass.RightToLeft, BidiClass.ArabicLetter].map((kind) => [kind, 1] as const)]);
const TRAILING = new Set([BidiClass.WhiteSpace, ...ISOLATES.keys(), ...REMOVED]);

// --- [TYPES] ---------------------------------------------------------------------------

class BidiInfo extends Data.Class<{ readonly text: string; readonly levels: readonly number[]; readonly paragraphs: Array.NonEmptyReadonlyArray<{ readonly span: Span; readonly level: number }> }> {
    static readonly of = (text: string, base: Option.Option<TextDirection>, overrides: readonly { readonly span: Span; readonly direction: TextDirection }[] = []): BidiInfo => {
        const units = scalars(text, Span.of(text));
        const forced = new Map(Array.flatMap(overrides.toReversed(), ({ span, direction }) => (span.length > 0 ? Array.makeBy(span.length, (at) => [span.start + at, direction] as const) : [])));
        const [, marked] = Array.mapAccum(units, Option.none<TextDirection>(), (open, { start, character, kind }) => {
            const wanted = kind === BidiClass.ParagraphSeparator ? Option.none() : Option.fromUndefinedOr(forced.get(start));
            const controls = Equal.equals(open, wanted) ? [] : Array.getSomes([Option.as(open, OVERRIDE.close), Option.map(wanted, (direction) => OVERRIDE.open[direction])]);
            return [wanted, [...controls.map((control) => ({ marked: control, start, length: 0 })), { marked: character, start, length: character.length }]] as const;
        });
        const terminated = Option.exists(Array.last(units), ({ kind }) => kind === BidiClass.ParagraphSeparator);
        const pieces = [...marked.flat(), ...(terminated ? [] : [{ marked: '\u{2029}', start: text.length, length: 0 }])];
        const [, placed] = Array.mapAccum(pieces, 0, (byte, piece) => [byte + UTF8.encode(piece.marked).length, { ...piece, byte }] as const);
        const info = BIDI.forText(pieces.map(Struct.get('marked')).join(''), base.pipe(Option.map(TextDirection.level), Option.getOrNull));
        const starts = new Map(placed.map(({ byte, start }) => [byte, start] as const));
        const ends = Array.makeBy(info.paragraphCount, (at) => info.paragraphAt(at)?.rangeEnd ?? info.size);
        const [, paragraphs] = Array.mapAccum(ends, 0, (start, rangeEnd) => {
            const end = starts.get(rangeEnd) ?? text.length;
            return [end, { span: Span.make({ start, end }), level: info.levelAt(rangeEnd - 1) }] as const;
        });
        return new BidiInfo({ text, levels: placed.filter(({ length }) => length > 0).flatMap(({ byte, length }) => Array.replicate(info.levelAt(byte), length)), paragraphs });
    };
    static readonly base = (text: string): TextDirection =>
        pipe(
            Iterable.map(text, classOf),
            Iterable.takeWhile((kind) => kind !== BidiClass.ParagraphSeparator),
            Iterable.scan({ depth: 0, level: Option.none<number>() }, ({ depth }, kind) => ({ depth: Math.max(0, depth + (ISOLATES.get(kind) ?? 0)), level: depth === 0 ? Option.fromUndefinedOr(STRONG.get(kind)) : Option.none() })),
            Iterable.findFirst(Struct.get('level')),
            Option.getOrElse(() => 0),
            TextDirection.ofLevel,
        );
    static readonly reorder = <A extends { readonly level: number }>(items: readonly A[]): readonly A[] => BIDI.reorderVisual(items.map(Struct.get('level'))).asSlice.map((at) => Array.getUnsafe(items, at));

    base() {
        return TextDirection.ofLevel(this.baseLevel());
    }
    baseLevel() {
        return Array.headNonEmpty(this.paragraphs).level;
    }
    directionAt(offset: number) {
        return TextDirection.ofLevel(Option.getOrElse(Array.get(this.levels, offset), () => Array.lastNonEmpty(this.paragraphs).level));
    }
    runs(span: Span, line?: Span) {
        const levels = line === undefined ? this.levels : [...this.levels.slice(0, line.start), ...this.line(line), ...this.levels.slice(line.end)];
        return this.#within(span).flatMap(({ span: within }) => {
            const starts = Array.dedupeAdjacentWith(
                Array.makeBy(within.length, (at) => ({ start: within.start + at, level: Array.getUnsafe(levels, within.start + at) })),
                (left, right) => left.level === right.level,
            );
            return Array.zipWith(starts, [...starts.slice(1).map(Struct.get('start')), within.end], ({ start, level }, end) => ({ span: Span.make({ start, end }), level, direction: TextDirection.ofLevel(level) }));
        });
    }
    line(span: Span) {
        return this.#reset(span).flatMap((reset) => reset.flatMap(({ character, level }) => Array.replicate(level, character.length)));
    }
    visual(span: Span) {
        return this.#reset(span).flatMap((reset) => BidiInfo.reorder(reset).flatMap(({ start, character }) => Array.makeBy(character.length, (unit) => start + unit)));
    }
    #within(span: Span) {
        return this.paragraphs.filter(({ span: paragraph }) => paragraph.overlaps(span)).map(({ span: paragraph, level }) => ({ span: Span.make({ start: Math.max(span.start, paragraph.start), end: Math.min(span.end, paragraph.end) }), level }));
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

const classOf = (character: string) => BidiClass.forChar(character.toWellFormed().codePointAt(0) ?? 0);
const scalars = (text: string, span: Span) => Array.mapAccum(span.slice(text), span.start, (start, character) => [start + character.length, { start, character, kind: classOf(character) }] as const)[1];

// --- [EXPORTS] -------------------------------------------------------------------------

export { BidiInfo };
