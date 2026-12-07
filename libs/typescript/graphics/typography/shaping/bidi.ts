import { Array, Data, Option, Order, Result, Struct } from 'effect';
import { Bidi, BidiClass, CodePointMapData8 } from 'icu';
import type { Direction } from '#/text/direction';
import { Span } from '#/text/span';

// --- [CONSTANTS] -----------------------------------------------------------------------

const OVERRIDES = { LTR: '\u{202D}', RTL: '\u{202E}' } as const satisfies Record<Direction, string>;
const PARAGRAPH_BREAK = /(?<sep>\r\n|[\n\r\u{0085}\u{2029}])/gu;
const ENDS_SEPARATOR = /[\n\r\u{0085}\u{2029}]$/u;
const UTF8 = new TextEncoder();
const RUNTIME = new Map<'icu', { readonly bidi: Bidi; readonly bidiClass: CodePointMapData8; readonly baseLevels: Record<Direction, number>; readonly l1Reset: ReadonlySet<number>; readonly l1Carry: ReadonlySet<number> }>();

// --- [MODELS] --------------------------------------------------------------------------

class BidiInfo extends Data.Class<{ readonly text: string; readonly levels: readonly number[]; readonly paragraphs: readonly { readonly span: Span; readonly level: number }[] }> {
    static readonly directionOf = (level: number): Direction => (Bidi.levelIsRtl(level) ? 'RTL' : 'LTR');
    static readonly reorderVisual = (levels: readonly number[]): readonly number[] => icu().bidi.reorderVisual([...levels]).asSlice;
    static readonly resolve = (text: string, base: Option.Option<Direction>, overrides: readonly { readonly span: Span; readonly direction: Direction }[] = []): BidiInfo => {
        const { bidi, baseLevels } = icu();
        const defaultLevel = Option.match(base, { onNone: () => null, onSome: (given) => baseLevels[given] });
        const [rest, pieces] = Array.mapAccum(
            Array.sortWith(overrides, ({ span }) => span.start, Order.Number),
            0,
            (cursor, { span, direction }) => {
                const [start, end] = [Math.max(cursor, span.start), Math.max(cursor, span.start, span.end)];
                const wrapped = text
                    .slice(start, end)
                    .split(PARAGRAPH_BREAK)
                    .flatMap((part, index) =>
                        index % 2 === 1 || part.length === 0
                            ? [{ text: part, kept: true }]
                            : [
                                  { text: OVERRIDES[direction], kept: false },
                                  { text: part, kept: true },
                                  { text: '\u{202C}', kept: false },
                              ],
                    );
                return [end, [{ text: text.slice(cursor, start), kept: true }, ...wrapped]] as const;
            },
        );
        const parts = [...pieces.flat(), { text: text.slice(rest), kept: true }].filter((piece) => piece.text.length > 0);
        const marked = parts.map(Struct.get('text')).join('');
        const info = bidi.forText(ENDS_SEPARATOR.test(marked) ? marked : `${marked}\u{2029}`, defaultLevel);
        const [, unitGroups] = Array.mapAccum(marked, 0, (byte, character) => [byte + UTF8.encode(character).length, Array.replicate({ byte, level: info.levelAt(byte) }, character.length)] as const);
        const units = unitGroups.flat();
        const original = Array.isReadonlyArrayEmpty(overrides)
            ? units
            : Array.filterMap(
                  Array.zip(
                      units,
                      parts.flatMap((piece) => Array.replicate(piece.kept, piece.text.length)),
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
        return new BidiInfo({ text, levels: original.map(Struct.get('level')), paragraphs });
    };

    get base() {
        return BidiInfo.directionOf(this.baseLevel);
    }
    get baseLevel() {
        return this.paragraphs[0]?.level ?? icu().baseLevels.LTR;
    }
    directionAt(offset: number) {
        return BidiInfo.directionOf(Option.getOrElse(Array.get(this.levels, offset), () => this.baseLevel));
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
        return new BidiInfo({ ...this, levels });
    }
    splitRuns(span: Span) {
        return this.paragraphs.flatMap((paragraph) => {
            const [start, end] = [Math.max(span.start, paragraph.span.start), Math.min(span.end, paragraph.span.end)];
            return Array.match(start >= end ? [] : Array.makeBy(end - start, (at) => Array.getUnsafe(this.levels, start + at)), {
                onEmpty: Array.empty,
                onNonEmpty: (levels) =>
                    Array.mapAccum(
                        Array.groupWith(levels, (left, right) => left === right),
                        start,
                        (at, group) => {
                            const level = Array.headNonEmpty(group);
                            return [at + group.length, { span: Span.make({ start: at, end: at + group.length }), level, direction: BidiInfo.directionOf(level) }] as const;
                        },
                    )[1],
            });
        });
    }
    reorderVisual() {
        return this.paragraphs.flatMap(({ span }) => {
            const units = scalars(this.text, span);
            return BidiInfo.reorderVisual(units.map(({ start }) => Array.getUnsafe(this.levels, start))).flatMap((at) => {
                const { start, length } = Array.getUnsafe(units, at);
                return Array.makeBy(length, (unit) => start + unit);
            });
        });
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const icu = () =>
    RUNTIME.getOrInsertComputed('icu', () => ({
        bidi: new Bidi(),
        bidiClass: CodePointMapData8.createBidiClass(),
        baseLevels: { LTR: Bidi.levelLtr(), RTL: Bidi.levelRtl() },
        l1Reset: new Set([BidiClass.SegmentSeparator.toIntegerValue(), BidiClass.ParagraphSeparator.toIntegerValue()]),
        l1Carry: new Set([BidiClass.WhiteSpace.toIntegerValue(), BidiClass.FirstStrongIsolate.toIntegerValue(), BidiClass.LeftToRightIsolate.toIntegerValue(), BidiClass.RightToLeftIsolate.toIntegerValue(), BidiClass.PopDirectionalIsolate.toIntegerValue()]),
    }));
const scalars = (text: string, span: Span) => Array.mapAccum(span.slice(text), span.start, (start, character) => [start + character.length, { start, length: character.length, character }] as const)[1];

// --- [EXPORTS] -------------------------------------------------------------------------

export { BidiInfo };
