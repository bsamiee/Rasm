import { GeneralCategory, GeneralCategoryGroup } from '@rasm/icu/icu4x';
import { Array, Data, Function, Number, Option, Record, Struct } from 'effect';
import { CharacterStyle } from '#/style/character';
import { CharacterClass } from '#/text/character-class';
import { TextDirection } from '#/text/direction';
import type { ScriptRun } from '#/text/script-run';
import type { ShapedText } from '#/text/shaped-text';
import { Span } from '#/text/span';

// --- [TYPES] ---------------------------------------------------------------------------

type Class = typeof CharacterClass.Type;
type Feature = ShapedText['features'][number];
type Item = { readonly shaped: ShapedText; readonly script: ScriptRun };
type Kern = ShapedText['kerns'][number];
type Spaced = Extract<CharacterStyle['autospace']['spacing'], { readonly _tag: 'Spaced' }>;
type Plan = { readonly features: readonly Feature[]; readonly kerns: readonly Kern[]; readonly enclosed: readonly Kern[]; readonly lead: number; readonly start: (first: boolean) => readonly Feature[]; readonly end: Record<'trimmed' | 'released', readonly Feature[]> };
type Setting = { readonly halving: boolean; readonly contextual: boolean; readonly contexts: readonly Spaced['contexts'][number][]; readonly replaced: readonly number[]; readonly trim: Omit<Extract<CharacterStyle['spacingTrim'], { readonly _tag: 'Positions' }>, '_tag'> };
type Unit = { readonly span: Span; readonly codePoint: number; readonly kind: Class; readonly size: number; readonly level: number };

class Spacing extends Data.Class<{ readonly text: string; readonly items: readonly Item[] }> {
    readonly #applies = this.items.some(({ script, shaped: { font } }) => script.spacing === 'block' || (isFrench(font.character) && SETTINGS(font.character).contexts.includes('punctuation')));

    readonly #units = Span.locate(
        (this.#applies ? this.items : []).flatMap(({ shaped }) => {
            const { font, span, direction } = shaped;
            const { halving } = settingOf(shaped);
            const glyphs = new Map(shaped.clusters().map((cluster) => [cluster.span.start, Array.lastNonEmpty(cluster.glyphs).glyph] as const));
            return Span.graphemes(this.text, span).map((unit): Unit => {
                const ink = Option.flatMap(halving ? Option.fromUndefinedOr(glyphs.get(unit.start)) : Option.none(), (glyph) => Option.map(font.extents(glyph), ({ xBearing, width }) => ({ advance: font.fromPosition(font.font.glyphHAdvance(glyph)), left: xBearing, right: xBearing + width })));
                return { span: unit, codePoint: this.text.codePointAt(unit.start) ?? 0, kind: CharacterClass.of(unit.slice(this.text), { language: font.character.language, ink }), size: font.character.size, level: TextDirection.level(direction) };
            });
        }),
    );

    get plain() {
        return !this.#applies;
    }

    plan({ shaped }: Pick<Item, 'shaped'>, { line, bounds }: { readonly line: Span; readonly bounds: Span }): Plan {
        return this.#applies ? this.#plan(shaped, line, bounds) : PLAIN;
    }

    #plan(shaped: ShapedText, line: Span, bounds: Span): Plan {
        const { span } = shaped;
        const { font, size } = shaped;
        const { halving, contextual, contexts, replaced, trim } = settingOf(shaped);
        const near = (offset: number) => (bounds.contains(offset) ? this.#units.at(offset) : Option.none());
        const inner = this.#units.overlapping(span);
        const before = near(span.start - 1);
        const first = near(span.end);
        const second = first.pipe(
            Option.filter(({ codePoint }) => replaced.includes(codePoint)),
            Option.flatMap((unit) => near(unit.span.end)),
        );
        const units = [...Option.toArray(before), ...inner, ...Array.getSomes([first, second])];
        const halts = (unit: Unit | undefined, kind: Class) => (halving && unit?.kind === kind ? [halt(unit)] : []);
        const gap = (left: Unit, right: Unit) => Array.findFirst(contexts, (context) => CONTEXTS[context](shaped, left, right));
        const kerns = [
            ...Array.window(units, 2).flatMap(([left, right]) => (span.contains(left.span.start) && left.level <= right.level ? Option.toArray(gap(left, right)).map((width) => row(right.span.start, width)) : [])),
            ...Array.window(units, 3).flatMap(([left, middle, right]) =>
                (replaced.includes(middle.codePoint) ? Option.toArray(gap(left, right)) : []).flatMap((width) => [...(span.contains(left.span.start) ? [row(middle.span.start, width)] : []), ...(span.contains(middle.span.start) ? [row(middle.span.end, -font.advance(middle.codePoint) / size)] : [])]),
            ),
        ];
        const collapses = (unit: Unit, index: number) => {
            const { offset, neighbors } = COLLAPSE[unit.kind] ?? { offset: 0, neighbors: {} };
            const next = units[index + offset];
            return trim.adjacent === 'trim-adjacent' && next !== undefined && line.contains(next.span.start) && (!contextual || !span.contains(next.span.start)) && neighbors[next.kind]?.(next.size, unit.size) === true;
        };
        const entering = Option.flatMap(Option.all([before, Array.head(inner)]), ([left, right]) => (left.level > right.level ? gap(left, right) : Option.none()));
        return {
            features: [...(contextual ? [{ tag: 'chws', value: 1, start: span.start, end: span.end }] : []), ...units.filter((unit, index) => halving && span.contains(unit.span.start) && (font.character.spacingTrim._tag === 'TrimAll' ? HALVED.has(unit.kind) : collapses(unit, index))).map(halt)],
            kerns,
            enclosed: kerns.filter(({ index }) => index < span.end),
            lead: Option.getOrElse(entering, () => 0),
            start: (leading) => (trim.start === 'trim-start' || (trim.start === 'space-first' && !leading) ? halts(inner[0], 'opening') : []),
            end: { trimmed: trim.end === 'trim-end' ? halts(inner.at(-1), 'closing') : [], released: trim.end === 'allow-end' ? halts(inner.at(-1), 'closing') : [] },
        };
    }
}

// --- [VALUES] --------------------------------------------------------------------------

const FRENCH: Record<'before' | 'after', ReadonlyMap<number, readonly number[]>> = {
    before: new Map([
        [0x21, [0x20_2f, 0x20_09]],
        [0x3a, [0xa0, 0x20]],
        [0x3b, [0x20_2f, 0x20_09]],
        [0x3f, [0x20_2f, 0x20_09]],
        [0xbb, [0xa0, 0x20]],
    ]),
    after: new Map([[0xab, [0xa0, 0x20]]]),
};

const HALVED = new Set<Class>(['opening', 'closing', 'middle-dot']);
const PLAIN: Plan = { features: [], kerns: [], enclosed: [], lead: 0, start: () => [], end: { trimmed: [], released: [] } };
const SEPARATORS = GeneralCategoryGroup.separator();
const TRIM = CharacterStyle.SpacingTrim;
const WIDTHS = new Set(['halt', 'hwid', 'palt', 'pwid', 'qwid', 'twid', 'valt', 'vhal', 'vpal']);

// --- [OPERATIONS] ----------------------------------------------------------------------

const halt = ({ span: { start, end } }: Unit): Feature => ({ tag: 'halt', value: 1, start, end });
const isFrench = ({ language }: CharacterStyle) => Option.exists(language, (tag) => new Intl.Locale(tag).language === 'fr');
const row = (index: number, kerning: number): Kern => ({ index, length: 1, kerning });

const COLLAPSE: Partial<Record<Class, { readonly offset: number; readonly neighbors: Partial<Record<Class, (neighbor: number, own: number) => boolean>> }>> = {
    opening: { offset: -1, neighbors: { opening: Function.constTrue, 'middle-dot': Function.constTrue, 'ideographic-space': Function.constTrue, 'narrow-opening': Function.constTrue, closing: Number.isGreaterThanOrEqualTo } },
    closing: { offset: 1, neighbors: { closing: Function.constTrue, 'middle-dot': Function.constTrue, 'ideographic-space': Function.constTrue, 'narrow-closing': Function.constTrue, opening: Number.isGreaterThan } },
};

const SETTINGS = Function.memoize((style: CharacterStyle): Omit<Setting, 'contextual'> => ({
    halving: Record.every(style.resolveFeatures(false), (value, tag) => value === 0 || !WIDTHS.has(tag)),
    ...CharacterStyle.Autospacing.match(style.autospace.spacing, { None: () => ({ contexts: [], replaced: [] }), Spaced: ({ contexts, existing }) => ({ contexts, replaced: { insert: [], replace: [0x20] }[existing] }), Auto: () => ({ contexts: Struct.keys(CONTEXTS), replaced: [] }) }),
    trim: TRIM.match(style.spacingTrim, { Positions: (positions) => positions, TrimAll: () => TRIM.cases.Positions.make({ start: 'space-start', adjacent: 'space-adjacent', end: 'space-end' }), Auto: () => TRIM.cases.Positions.make({ start: 'space-first', end: 'trim-end' }) }),
}));

const settingOf = ({
    font: {
        character,
        face: { layout },
    },
}: ShapedText): Setting => {
    const setting = SETTINGS(character);
    const halving = setting.halving && layout.tags.has('halt');
    return { ...setting, halving, contextual: halving && setting.trim.adjacent === 'trim-adjacent' && layout.tags.has('chws') };
};

const spaceBeside =
    (kind: Class) =>
    ({ font: { face, character } }: ShapedText, before: Unit, after: Unit) =>
        Array.contains([before.kind, after.kind], 'ideograph') && Array.contains([before.kind, after.kind], kind) ? Option.some(character.autospace.size * face.aspect('ic-width')) : Option.none();

const CONTEXTS = {
    'ideograph-alpha': spaceBeside('letter'),
    'ideograph-numeric': spaceBeside('numeral'),
    punctuation: ({ font: { face, character } }, before, after) => {
        const spaces = [
            { codePoints: FRENCH.before.get(after.codePoint), neighbor: before },
            { codePoints: FRENCH.after.get(before.codePoint), neighbor: after },
        ].find(({ codePoints, neighbor }) => codePoints !== undefined && !SEPARATORS.contains(GeneralCategory.forChar(neighbor.codePoint)))?.codePoints;
        return isFrench(character) && spaces?.some((codePoint) => Option.isSome(face.glyph(codePoint))) === true ? Option.some(character.autospace.size) : Option.none();
    },
} as const satisfies Record<Spaced['contexts'][number], (shaped: ShapedText, before: Unit, after: Unit) => Option.Option<number>>;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Spacing };
