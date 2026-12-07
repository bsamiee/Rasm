import { Array, Data, Option, Order, Result, Struct } from 'effect';
import * as Icu from 'icu';
import type { Direction } from '#/text/direction';
import { Span } from '#/text/span';

// --- [TYPES] ---------------------------------------------------------------------------

interface Paragraph {
    readonly span: Span;
    readonly level: number;
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const UTF8_ENCODER = new TextEncoder();
const BIDI = new Icu.Bidi();
const BIDI_CLASS = Icu.CodePointMapData8.createBidiClass();
const BASE_LEVELS = { LTR: Icu.Bidi.levelLtr(), RTL: Icu.Bidi.levelRtl() } as const satisfies Record<typeof Direction.Type, number>;
const OVERRIDES = { LTR: '\u{202D}', RTL: '\u{202E}' } as const satisfies Record<typeof Direction.Type, string>;
const L1_RESET = new Set([Icu.BidiClass.SegmentSeparator.toIntegerValue(), Icu.BidiClass.ParagraphSeparator.toIntegerValue()]);
const L1_CARRY = new Set([Icu.BidiClass.WhiteSpace.toIntegerValue(), Icu.BidiClass.FirstStrongIsolate.toIntegerValue(), Icu.BidiClass.LeftToRightIsolate.toIntegerValue(), Icu.BidiClass.RightToLeftIsolate.toIntegerValue(), Icu.BidiClass.PopDirectionalIsolate.toIntegerValue()]);

// --- [MODELS] --------------------------------------------------------------------------

class Bidi extends Data.Class<{ readonly text: string; readonly levels: readonly number[]; readonly paragraphs: readonly Paragraph[] }> {
    static readonly directionOf = (level: number): typeof Direction.Type => (Icu.Bidi.levelIsRtl(level) ? 'RTL' : 'LTR');
    static readonly reorderVisual = (levels: readonly number[]): readonly number[] => BIDI.reorderVisual([...levels]).asSlice;
    static readonly resolve = (text: string, base: Option.Option<typeof Direction.Type>, overrides: readonly { readonly span: Span; readonly direction: typeof Direction.Type }[] = []): Bidi => {
        const defaultLevel = Option.match(base, { onNone: () => null, onSome: (given) => BASE_LEVELS[given] });
        const parts = markOverrides(text, overrides);
        const marked = parts.map(Struct.get('text')).join('');
        const info = BIDI.forText(`${marked}\u{2029}`, defaultLevel);
        const units = readUnits(info, marked);
        const original = Array.isReadonlyArrayEmpty(overrides)
            ? units
            : Array.filterMap(
                  Array.zip(
                      units,
                      parts.flatMap(({ text: part, kept }) => Array.replicate(kept, part.length)),
                  ),
                  ([unit, kept]) => (kept ? Result.succeed(unit) : Result.failVoid),
              );
        return new Bidi({ text, levels: original.map(Struct.get('level')), paragraphs: readParagraphs(info, original) });
    };

    get base() {
        return Bidi.directionOf(this.paragraphs[0]?.level ?? BASE_LEVELS.LTR);
    }
    get baseLevel() {
        return this.paragraphs[0]?.level ?? BASE_LEVELS.LTR;
    }
    directionAt(offset: number) {
        return Bidi.directionOf(Array.getUnsafe(this.levels, offset));
    }
    resetLine() {
        const levels = this.paragraphs.flatMap(({ span, level }) => {
            const units = scalars(this.text, span);
            const [, reversed] = Array.mapAccum(units.toReversed(), true, (resetting, { start, length, character }) => {
                const kind = BIDI_CLASS.get(character.codePointAt(0) ?? 0);
                const reset = L1_RESET.has(kind) || (resetting && L1_CARRY.has(kind));
                return [reset, Array.replicate(reset ? level : Array.getUnsafe(this.levels, start), length)] as const;
            });
            return reversed.toReversed().flat();
        });
        return new Bidi({ ...this, levels });
    }
    splitRuns(span: Span) {
        return this.paragraphs.flatMap(({ span: paragraph }) => {
            const start = Math.max(span.start, paragraph.start);
            const end = Math.min(span.end, paragraph.end);
            return start >= end
                ? []
                : Array.mapAccum(
                      Array.groupWith(
                          Array.makeBy(end - start, (at) => Array.getUnsafe(this.levels, start + at)),
                          (left, right) => left === right,
                      ),
                      start,
                      (at, group) => {
                          const level = Array.headNonEmpty(group);
                          const runEnd = at + group.length;
                          return [runEnd, { span: Span.make({ start: at, end: runEnd }), level, direction: Bidi.directionOf(level) }] as const;
                      },
                  )[1];
        });
    }
    reorderVisual() {
        return this.paragraphs.flatMap(({ span }) => {
            const units = scalars(this.text, span);
            return Bidi.reorderVisual(units.map(({ start }) => Array.getUnsafe(this.levels, start))).flatMap((at) => {
                const { start, length } = Array.getUnsafe(units, at);
                return Array.makeBy(length, (unit) => start + unit);
            });
        });
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const markOverrides = (text: string, overrides: readonly { readonly span: Span; readonly direction: typeof Direction.Type }[]) => {
    const [rest, pieces] = Array.mapAccum(
        Array.sortWith(overrides, ({ span }) => span.start, Order.Number),
        0,
        (cursor, { span, direction }) => {
            const start = Math.max(cursor, span.start);
            const end = Math.max(start, span.end);
            return [
                end,
                [
                    { text: text.slice(cursor, start), kept: true },
                    { text: OVERRIDES[direction], kept: false },
                    { text: text.slice(start, end), kept: true },
                    { text: '\u{202C}', kept: false },
                ],
            ] as const;
        },
    );
    return [...pieces.flat(), { text: text.slice(rest), kept: true }].filter(({ text: part }) => part.length > 0);
};
const readUnits = (info: Icu.BidiInfo, marked: string) => Array.mapAccum(marked, 0, (byte, character) => [byte + UTF8_ENCODER.encode(character).byteLength, Array.replicate({ byte, level: info.levelAt(byte) }, character.length)] as const)[1].flat();
const readParagraphs = (info: Icu.BidiInfo, units: ReturnType<typeof readUnits>): readonly Paragraph[] => {
    const native = Array.getSomes(Array.makeBy(info.paragraphCount, (at) => Option.fromNullishOr(info.paragraphAt(at))));
    return Array.mapAccum(native, 0, (start, { rangeEnd }) => {
        const end = Option.match(
            Array.findFirstIndex(units.slice(start), ({ byte }) => byte >= rangeEnd),
            { onNone: () => units.length, onSome: (offset) => start + offset },
        );
        return [end, { span: Span.make({ start, end }), level: info.levelAt(rangeEnd - 1) }] as const;
    })[1];
};
const scalars = (text: string, span: Span) => Array.mapAccum(span.slice(text), span.start, (start, character) => [start + character.length, { start, length: character.length, character }] as const)[1];

// --- [EXPORTS] -------------------------------------------------------------------------

export { Bidi };
