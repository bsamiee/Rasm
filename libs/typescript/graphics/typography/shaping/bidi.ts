import { Buffer } from 'node:buffer';
import { Array, Data, Option, Order, Struct } from 'effect';
import { Bidi as IcuBidi, BidiClass, type BidiInfo, CodePointMapData8 } from 'icu';
import { Span } from '#/shaping/span';
import type { Direction } from '#/style/direction';

// --- [CONSTANTS] -----------------------------------------------------------------------

const BIDI = new IcuBidi();
const BIDI_CLASS = CodePointMapData8.createBidiClass();
const BASE_LEVELS = { LTR: IcuBidi.levelLtr(), RTL: IcuBidi.levelRtl() } as const satisfies Record<typeof Direction.Type, number>;
const OVERRIDES = { LTR: '\u{202D}', RTL: '\u{202E}' } as const satisfies Record<typeof Direction.Type, string>;
const L1_RESET = new Set([BidiClass.SegmentSeparator.toIntegerValue(), BidiClass.ParagraphSeparator.toIntegerValue()]);
const L1_CARRY = new Set([BidiClass.WhiteSpace.toIntegerValue(), BidiClass.FirstStrongIsolate.toIntegerValue(), BidiClass.LeftToRightIsolate.toIntegerValue(), BidiClass.RightToLeftIsolate.toIntegerValue(), BidiClass.PopDirectionalIsolate.toIntegerValue()]);

// --- [MODELS] --------------------------------------------------------------------------

class Bidi extends Data.Class<{ readonly base: typeof Direction.Type; readonly levels: readonly number[] }> {
    static readonly directionOf = (level: number): typeof Direction.Type => (IcuBidi.levelIsRtl(level) ? 'RTL' : 'LTR');
    static readonly reorderVisual = (levels: readonly number[]): readonly number[] => BIDI.reorderVisual([...levels]).asSlice;
    static readonly resolve = (text: string, base: Option.Option<typeof Direction.Type>, overrides: readonly { readonly span: Span; readonly direction: typeof Direction.Type }[] = []): Bidi => {
        const defaultLevel = Option.match(base, { onNone: () => null, onSome: (given) => BASE_LEVELS[given] });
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
                ];
            },
        );
        const parts = [...pieces.flat(), { text: text.slice(rest), kept: true }].filter(({ text: part }) => part.length > 0);
        const marked = Array.isReadonlyArrayEmpty(overrides) ? text : parts.map(Struct.get('text')).join('');
        const info = BIDI.forText(`${marked}\u{2029}`, defaultLevel);
        const resolvedBase = Option.getOrElse(base, () => Bidi.directionOf(info.levelAt((info.paragraphAt(0)?.rangeEnd ?? info.size) - 1)));
        const raw = readUnitLevels(info, marked);
        const levels = Array.isReadonlyArrayEmpty(overrides)
            ? raw
            : Array.zip(
                  raw,
                  parts.flatMap(({ text: part, kept }) => Array.replicate(kept, part.length)),
              )
                  .filter(([, kept]) => kept)
                  .map(([level]) => level);
        return new Bidi({ base: resolvedBase, levels });
    };

    get baseLevel() {
        return BASE_LEVELS[this.base];
    }
    directionAt(offset: number) {
        return Bidi.directionOf(Array.getUnsafe(this.levels, offset));
    }
    resetLine(text: string) {
        const [, units] = Array.mapAccum(text, 0, (offset, character) => [offset + character.length, { offset, length: character.length, kind: BIDI_CLASS.get(character.codePointAt(0) ?? 0) }] as const);
        const [, reversed] = Array.mapAccum(units.toReversed(), true, (resetting, { offset, length, kind }) => {
            const reset = L1_RESET.has(kind) || (resetting && L1_CARRY.has(kind));
            const level = reset ? this.baseLevel : Array.getUnsafe(this.levels, offset);
            return [reset, Array.replicate(level, length)] as const;
        });
        return new Bidi({ base: this.base, levels: reversed.toReversed().flat() });
    }
    splitRuns(span: Span) {
        return span.length === 0
            ? []
            : Array.groupWith(Array.range(span.start, span.end - 1), (left, right) => Array.getUnsafe(this.levels, left) === Array.getUnsafe(this.levels, right)).map((group) => {
                  const level = Array.getUnsafe(this.levels, Array.headNonEmpty(group));
                  return { span: Span.make({ start: Array.headNonEmpty(group), end: Array.lastNonEmpty(group) + 1 }), level, direction: Bidi.directionOf(level) };
              });
    }
    reorderVisual() {
        return Bidi.reorderVisual(this.levels);
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const readUnitLevels = (info: BidiInfo, text: string): readonly number[] => {
    const [, levels] = Array.mapAccum(text, 0, (byte, character) => [byte + Buffer.byteLength(character), Array.replicate(info.levelAt(byte), character.length)] as const);
    return levels.flat();
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Bidi };
