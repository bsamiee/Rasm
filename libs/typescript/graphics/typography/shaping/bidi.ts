import { Array, Option, Order, Struct } from 'effect';
import { Bidi, type BidiInfo } from 'icu';
import { Span } from '#/shaping/segmentation';
import type { Direction } from '#/style/direction';

// --- [CONSTANTS] -----------------------------------------------------------------------

const BIDI = new Bidi();
const PARAGRAPH_SEPARATOR = '\u{2029}';
const POP_DIRECTIONAL_FORMATTING = '\u{202C}';
const OVERRIDES = { LTR: '\u{202D}', RTL: '\u{202E}' } as const satisfies Record<typeof Direction.Type, string>;
const BASE_LEVELS = { LTR: 0, RTL: 1 } as const satisfies Record<typeof Direction.Type, number>;
const UTF8_LIMITS = [0x80, 0x8_00, 0x1_00_00] as const;
const TRAILING_SPACE = /\p{White_Space}*$/u;

// --- [OPERATIONS] ----------------------------------------------------------------------

const unitLevels = (info: BidiInfo, text: string): readonly number[] => {
    const [, levels] = Array.mapAccum(Array.fromIterable(text), 0, (byte, character) => {
        const point = character.codePointAt(0) ?? 0;
        return [byte + 1 + UTF8_LIMITS.filter((limit) => point >= limit).length, Array.replicate(info.levelAt(byte), character.length)] as const;
    });
    return levels.flat();
};
const direction = (level: number): typeof Direction.Type => (Bidi.levelIsRtl(level) ? 'RTL' : 'LTR');
const Levels = {
    base: (text: string): typeof Direction.Type => {
        const info = BIDI.forText(`${text}${PARAGRAPH_SEPARATOR}`, null);
        return direction(info.levelAt((info.paragraphAt(0)?.rangeEnd ?? info.size) - 1));
    },
    of: (text: string, base: Option.Option<typeof Direction.Type>, overrides: readonly { readonly span: Span; readonly direction: typeof Direction.Type }[] = []): readonly number[] => {
        const [rest, pieces] = Array.mapAccum(
            Array.sortWith(overrides, ({ span }) => span.start, Order.Number),
            0,
            (cursor, { span, direction: overriding }) => [
                span.end,
                [
                    { text: text.slice(cursor, span.start), kept: true },
                    { text: OVERRIDES[overriding], kept: false },
                    { text: span.slice(text), kept: true },
                    { text: POP_DIRECTIONAL_FORMATTING, kept: false },
                ],
            ],
        );
        const parts = [...pieces.flat(), { text: text.slice(rest), kept: true }];
        const marked = parts.map(Struct.get('text')).join('');
        const levels = unitLevels(BIDI.forText(marked, Option.match(base, { onNone: () => null, onSome: (given) => BASE_LEVELS[given] })), marked);
        return Array.zip(
            levels,
            parts.flatMap(({ text: part, kept }) => globalThis.Array.from({ length: part.length }, () => kept)),
        )
            .filter(([, kept]) => kept)
            .map(([level]) => level);
    },
    line: (text: string, levels: readonly number[], base: typeof Direction.Type): readonly number[] => {
        const trailing = TRAILING_SPACE.exec(text)?.index ?? text.length;
        return levels.map((level, at) => (at >= trailing ? BASE_LEVELS[base] : level));
    },
    runs: (levels: readonly number[], span: Span): readonly { readonly span: Span; readonly level: number }[] =>
        span.length === 0
            ? []
            : Array.groupWith(Array.range(span.start, span.end - 1), (left, right) => Array.getUnsafe(levels, left) === Array.getUnsafe(levels, right)).map((group) => ({
                  span: Span.make({ start: Array.headNonEmpty(group), end: Array.lastNonEmpty(group) + 1 }),
                  level: Array.getUnsafe(levels, Array.headNonEmpty(group)),
              })),
    paragraph: (base: typeof Direction.Type): number => BASE_LEVELS[base],
    order: (levels: readonly number[]): readonly number[] => BIDI.reorderVisual([...levels]).asSlice,
    direction,
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Levels };
