import { Array, Data, Option, Order, Result, Struct } from 'effect';
import * as Icu from 'icu';
import type { Direction } from '#/text/direction';
import { Span } from '#/text/span';

// --- [CONSTANTS] -----------------------------------------------------------------------

const OVERRIDES = { LTR: '\u{202D}', RTL: '\u{202E}' } as const satisfies Record<Direction, string>;
const PARAGRAPH_BREAK = /(?<sep>\r\n|[\n\r\u{0085}\u{2029}])/gu;
const ENDS_SEPARATOR = /[\n\r\u{0085}\u{2029}]$/u;
const RUNTIME = new Map<'icu', { readonly bidi: Icu.Bidi; readonly bidiClass: Icu.CodePointMapData8; readonly baseLevels: Record<Direction, number>; readonly l1Reset: ReadonlySet<number>; readonly l1Carry: ReadonlySet<number> }>();

// --- [MODELS] --------------------------------------------------------------------------

class Bidi extends Data.Class<{ readonly text: string; readonly levels: readonly number[]; readonly paragraphs: readonly { readonly span: Span; readonly level: number }[] }> {
    static readonly directionOf = (level: number): Direction => (Icu.Bidi.levelIsRtl(level) ? 'RTL' : 'LTR');
    static readonly reorderVisual = (levels: readonly number[]): readonly number[] => icu().bidi.reorderVisual([...levels]).asSlice;
    static readonly resolve = (text: string, base: Option.Option<Direction>, overrides: readonly { readonly span: Span; readonly direction: Direction }[] = []): Bidi => {
        const { bidi, baseLevels } = icu();
        const defaultLevel = Option.match(base, { onNone: () => null, onSome: (given) => baseLevels[given] });
        const parts = markOverrides(text, overrides);
        const marked = parts.map(Struct.get('text')).join('');
        const info = bidi.forText(ENDS_SEPARATOR.test(marked) ? marked : `${marked}\u{2029}`, defaultLevel);
        const [, unitGroups] = Array.mapAccum(marked, 0, (byte, character) => [byte + utf8Bytes(character.codePointAt(0) ?? 0), Array.replicate({ byte, level: info.levelAt(byte) }, character.length)] as const);
        const units = unitGroups.flat();
        const original = Array.isReadonlyArrayEmpty(overrides)
            ? units
            : Array.filterMap(
                  Array.zip(
                      units,
                      parts.flatMap(({ text: part, kept }) => Array.replicate(kept, part.length)),
                  ),
                  ([unit, kept]) => (kept ? Result.succeed(unit) : Result.failVoid),
              );
        const [, paragraphs] = Array.mapAccum(Array.getSomes(Array.makeBy(info.paragraphCount, (at) => Option.fromNullishOr(info.paragraphAt(at)))), 0, (start, { rangeEnd }) => {
            const end = Option.match(
                Array.findFirstIndex(original.slice(start), ({ byte }) => byte >= rangeEnd),
                { onNone: () => original.length, onSome: (offset) => start + offset },
            );
            return [end, { span: Span.make({ start, end }), level: info.levelAt(rangeEnd - 1) }] as const;
        });
        return new Bidi({ text, levels: original.map(Struct.get('level')), paragraphs });
    };

    get base() {
        return Bidi.directionOf(this.baseLevel);
    }
    get baseLevel() {
        return this.paragraphs[0]?.level ?? icu().baseLevels.LTR;
    }
    directionAt(offset: number) {
        return Bidi.directionOf(Option.getOrElse(Array.get(this.levels, offset), () => this.baseLevel));
    }
    resetLine() {
        const { bidiClass, l1Reset, l1Carry } = icu();
        const levels = this.paragraphs.flatMap(({ span, level }) => {
            const [, reversed] = Array.mapAccum(scalars(this.text, span).toReversed(), true, (resetting, { start, length, character }) => {
                const kind = bidiClass.get(character.codePointAt(0) ?? 0);
                const reset = l1Reset.has(kind) || (resetting && l1Carry.has(kind));
                return [reset, Array.replicate(reset ? level : Array.getUnsafe(this.levels, start), length)] as const;
            });
            return reversed.toReversed().flat();
        });
        return new Bidi({ ...this, levels });
    }
    splitRuns(span: Span) {
        return this.paragraphs.flatMap(({ span: paragraph }) => {
            const [start, end] = [Math.max(span.start, paragraph.start), Math.min(span.end, paragraph.end)];
            const levels = start >= end ? [] : Array.makeBy(end - start, (at) => Array.getUnsafe(this.levels, start + at));
            const groupRuns = (nonEmpty: Array.NonEmptyReadonlyArray<number>) =>
                Array.mapAccum(
                    Array.groupWith(nonEmpty, (left, right) => left === right),
                    start,
                    (at, group) => {
                        const level = Array.headNonEmpty(group);
                        return [at + group.length, { span: Span.make({ start: at, end: at + group.length }), level, direction: Bidi.directionOf(level) }] as const;
                    },
                )[1];
            return Array.match(levels, { onEmpty: Array.empty, onNonEmpty: groupRuns });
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

const icu = () =>
    RUNTIME.getOrInsertComputed('icu', () => ({
        bidi: new Icu.Bidi(),
        bidiClass: Icu.CodePointMapData8.createBidiClass(),
        baseLevels: { LTR: Icu.Bidi.levelLtr(), RTL: Icu.Bidi.levelRtl() },
        l1Reset: new Set([Icu.BidiClass.SegmentSeparator.toIntegerValue(), Icu.BidiClass.ParagraphSeparator.toIntegerValue()]),
        l1Carry: new Set([Icu.BidiClass.WhiteSpace.toIntegerValue(), Icu.BidiClass.FirstStrongIsolate.toIntegerValue(), Icu.BidiClass.LeftToRightIsolate.toIntegerValue(), Icu.BidiClass.RightToLeftIsolate.toIntegerValue(), Icu.BidiClass.PopDirectionalIsolate.toIntegerValue()]),
    }));
const utf8Bytes = (cp: number) => 1 + (cp > 0x7f ? 1 : 0) + (cp > 0x7_ff ? 1 : 0) + (cp > 0xff_ff ? 1 : 0);
const markOverrides = (text: string, overrides: readonly { readonly span: Span; readonly direction: Direction }[]) => {
    const [rest, pieces] = Array.mapAccum(
        Array.sortWith(overrides, ({ span }) => span.start, Order.Number),
        0,
        (cursor, { span, direction }) => {
            const [start, end] = [Math.max(cursor, span.start), Math.max(cursor, span.start, span.end)];
            const wrap = (part: string) =>
                part.length === 0
                    ? []
                    : [
                          { text: OVERRIDES[direction], kept: false },
                          { text: part, kept: true },
                          { text: '\u{202C}', kept: false },
                      ];
            const wrapped = text
                .slice(start, end)
                .split(PARAGRAPH_BREAK)
                .flatMap((part, index) => (index % 2 === 1 ? [{ text: part, kept: true }] : wrap(part)));
            return [end, [{ text: text.slice(cursor, start), kept: true }, ...wrapped]] as const;
        },
    );
    return [...pieces.flat(), { text: text.slice(rest), kept: true }].filter(({ text: part }) => part.length > 0);
};
const scalars = (text: string, span: Span) => Array.mapAccum(span.slice(text), span.start, (start, character) => [start + character.length, { start, length: character.length, character }] as const)[1];

// --- [EXPORTS] -------------------------------------------------------------------------

export { Bidi };
