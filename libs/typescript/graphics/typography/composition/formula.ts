import { Box } from '@rasm/vector/primitives/box';
import { Array, Data, Effect, Match, Number, Option, Order, Predicate, Record, Struct } from 'effect';
import { Paragraph } from '#/composition/paragraph';
import { TypographyError } from '#/errors';
import type { MathTable } from '#/font/math';
import { ShapedText } from '#/shaping/shaped-text';
import { CharacterStyle } from '#/style/character';
import { ParagraphStyle } from '#/style/paragraph';
import type { Direction } from '#/text/direction';
import { Span } from '#/text/span';
import { TextTransform } from '#/text/transform';

// --- [TYPES] ---------------------------------------------------------------------------

type Form = 'prefix' | 'infix' | 'postfix';
type Axis = Parameters<MathTable['stretch']>[1];
type Constant = keyof MathTable['constants'];
type Property = 'stretchy' | 'symmetric' | 'largeop' | 'movablelimits';
type Element = Data.TaggedEnum<{
    Mi: { readonly text: string };
    Mn: { readonly text: string };
    Mo: { readonly text: string; readonly stretchy: Option.Option<boolean>; readonly form: Option.Option<Form> };
    Mtext: { readonly text: string };
    Mspace: { readonly width: number };
    Mrow: { readonly children: readonly Element[] };
    Mfrac: { readonly numerator: Element; readonly denominator: Element; readonly thickness: Option.Option<number> };
    Msqrt: { readonly base: Element };
    Mroot: { readonly base: Element; readonly index: Element };
    Msub: { readonly base: Element; readonly sub: Element };
    Msup: { readonly base: Element; readonly sup: Element };
    Msubsup: { readonly base: Element; readonly sub: Element; readonly sup: Element };
    Munder: { readonly base: Element; readonly under: Element; readonly accentunder: boolean };
    Mover: { readonly base: Element; readonly over: Element; readonly accent: boolean };
    Munderover: { readonly base: Element; readonly under: Element; readonly over: Element; readonly accentunder: boolean; readonly accent: boolean };
}>;
type Glyph = { readonly glyph: number; readonly x: number; readonly y: number; readonly size: number };
type Operator = Record<Property, boolean> & { readonly lspace: number; readonly rspace: number; readonly axis: Axis };
type Stretch = { readonly axis: 'vertical'; readonly ascent: number; readonly descent: number } | { readonly axis: 'horizontal'; readonly size: number };
type Scope = {
    readonly table: MathTable;
    readonly style: CharacterStyle;
    readonly direction: Direction;
    readonly size: number;
    readonly depth: number;
    readonly mathStyle: keyof typeof STYLES;
    readonly mathShift: keyof typeof STYLES;
    readonly form: Form;
    readonly stretch: Option.Option<Stretch>;
};
type Laid = { readonly width: number; readonly ascent: number; readonly descent: number; readonly italic: number; readonly accent: number; readonly operator: Option.Option<Operator>; readonly glyphs: readonly Glyph[]; readonly rules: readonly Box[]; readonly missing: readonly string[] };

// --- [CONSTANTS] -----------------------------------------------------------------------

const SCALE_DOWN = 0.71;
const PAIRED = 0x3_20;
const PROSE = ParagraphStyle.make({});
const PAIRS = ['!!', '!=', '&&', '**', '*=', '++', '+=', '--', '-=', '->', '//', '/=', ':=', '<=', '<>', '==', '>=', '||'];
const DEFAULT = { lspace: 5 / 18, rspace: 5 / 18, properties: [] } as const;
const CATEGORIES = {
    A: {
        form: 'infix',
        lspace: 5 / 18,
        rspace: 5 / 18,
        properties: ['stretchy'],
        points: '2190-2195 219A-21AE 21B0-21B5 21B9 21BC-21D5 21DA-21F0 21F3-21FF 2794 2799 279B-27A1 27A5-27A6 27A8-27AF 27B1 27B3 27B5 27B8 27BA-27BE 27F0-27F1 27F4-27FF 2900-2920 2934-2937 2942-2975 297C-297F 2B04-2B07 2B0C-2B11 2B30-2B3E 2B40-2B4C 2B60-2B65 2B6A-2B6D 2B70-2B73 2B7A-2B7D 2B80-2B87 2B95 2BA0-2BAF 2BB8',
    },
    B: {
        form: 'infix',
        lspace: 4 / 18,
        rspace: 4 / 18,
        properties: [],
        points: '2B 2D B1 F7 322 2044 2212-2216 2227-222A 2236 2238 228C-228E 2293-2296 2298 229D-229F 22BB-22BD 22CE-22CF 22D2-22D3 2795-2797 29B8 29BC 29C4-29C5 29F5-29FB 2A1F-2A2E 2A38-2A3A 2A3E 2A40-2A4F 2A51-2A63 2ADB 2AF6 2AFB 2AFD',
    },
    C: {
        form: 'infix',
        lspace: 3 / 18,
        rspace: 3 / 18,
        properties: [],
        points: '25 2A 2E 3F-40 5E B7 D7 323 32E 2022 2043 2217-2219 2240 2297 2299-229B 22A0-22A1 22BA 22C4-22C7 22C9-22CC 2305-2306 27CB 27CD 29C6-29C8 29D4-29D7 29E2 2A1D-2A1E 2A2F-2A37 2A3B-2A3D 2A3F 2A50 2A64-2A65 2ADC-2ADD 2AFE',
    },
    D: { form: 'prefix', lspace: 0, rspace: 0, properties: [], points: '21 2B 2D AC B1 331 2018 201C 2200-2201 2203-2204 2207 2212-2213 221F-2222 2234-2235 223C 22BE-22BF 2310 2319 2795-2796 27C0 299B-29AF 2AEC-2AED' },
    E: { form: 'postfix', lspace: 0, rspace: 0, properties: [], points: '21-22 25-27 60 A8 B0 B2-B4 B8-B9 2CA-2CB 2D8-2DA 2DD 311 320 325 327 331 2019-201B 201D-201F 2032-2037 2057 20DB-20DC 23CD' },
    F: { form: 'prefix', lspace: 0, rspace: 0, properties: ['stretchy', 'symmetric'], points: '28 5B 7B-7C 2016 2308 230A 2329 2772 27E6 27E8 27EA 27EC 27EE 2980 2983 2985 2987 2989 298B 298D 298F 2991 2993 2995 2997 2999 29D8 29DA 29FC' },
    G: { form: 'postfix', lspace: 0, rspace: 0, properties: ['stretchy', 'symmetric'], points: '29 5D 7C-7D 2016 2309 230B 232A 2773 27E7 27E9 27EB 27ED 27EF 2980 2984 2986 2988 298A 298C 298E 2990 2992 2994 2996 2998-2999 29D9 29DB 29FD' },
    H: { form: 'prefix', lspace: 3 / 18, rspace: 3 / 18, properties: ['symmetric', 'largeop'], points: '222B-2233 2A0B-2A1C' },
    I: { form: 'postfix', lspace: 0, rspace: 0, properties: ['stretchy'], points: '5E-5F 7E AF 2C6-2C7 2C9 2CD 2DC 2F7 302 203E 2322-2323 23B4-23B5 23DC-23E1 1EEF0-1EEF1' },
    J: { form: 'prefix', lspace: 3 / 18, rspace: 3 / 18, properties: ['symmetric', 'largeop', 'movablelimits'], points: '220F-2211 22C0-22C3 2A00-2A0A 2A1D-2A1E 2AFC 2AFF' },
    K: { form: 'infix', lspace: 0, rspace: 0, properties: [], points: '2F 5C 5F 2061-2064 2206' },
    L: { form: 'prefix', lspace: 3 / 18, rspace: 0, properties: [], points: '2145-2146 2202 221A-221C' },
    M: { form: 'infix', lspace: 0, rspace: 3 / 18, properties: [], points: '2C 3A-3B' },
    ForceDefault: { ...DEFAULT, form: 'infix', points: '7C 223C' },
} as const satisfies Record.ReadonlyRecord<string, { readonly form: Form; readonly lspace: number; readonly rspace: number; readonly properties: readonly Property[]; readonly points: string }>;
const STYLES = {
    normal: {
        numerator: 'FRACTION_NUMERATOR_DISPLAY_STYLE_SHIFT_UP',
        denominator: 'FRACTION_DENOMINATOR_DISPLAY_STYLE_SHIFT_DOWN',
        numeratorGap: 'FRACTION_NUM_DISPLAY_STYLE_GAP_MIN',
        denominatorGap: 'FRACTION_DENOM_DISPLAY_STYLE_GAP_MIN',
        top: 'STACK_TOP_DISPLAY_STYLE_SHIFT_UP',
        bottom: 'STACK_BOTTOM_DISPLAY_STYLE_SHIFT_DOWN',
        stackGap: 'STACK_DISPLAY_STYLE_GAP_MIN',
        radicalGap: 'RADICAL_DISPLAY_STYLE_VERTICAL_GAP',
        superscript: 'SUPERSCRIPT_SHIFT_UP',
    },
    compact: {
        numerator: 'FRACTION_NUMERATOR_SHIFT_UP',
        denominator: 'FRACTION_DENOMINATOR_SHIFT_DOWN',
        numeratorGap: 'FRACTION_NUMERATOR_GAP_MIN',
        denominatorGap: 'FRACTION_DENOMINATOR_GAP_MIN',
        top: 'STACK_TOP_SHIFT_UP',
        bottom: 'STACK_BOTTOM_SHIFT_DOWN',
        stackGap: 'STACK_GAP_MIN',
        radicalGap: 'RADICAL_VERTICAL_GAP',
        superscript: 'SUPERSCRIPT_SHIFT_UP_CRAMPED',
    },
} as const satisfies Record.ReadonlyRecord<string, Record.ReadonlyRecord<string, Constant>>;
const SIDES = {
    under: {
        sign: -1,
        edge: 'descent',
        inner: 'ascent',
        largeop: { shift: 'LOWER_LIMIT_BASELINE_DROP_MIN', gap: 'LOWER_LIMIT_GAP_MIN' },
        stretchy: { shift: 'STRETCH_STACK_BOTTOM_SHIFT_DOWN', gap: 'STRETCH_STACK_GAP_ABOVE_MIN' },
        bar: { gap: 'UNDERBAR_VERTICAL_GAP', extra: 'UNDERBAR_EXTRA_DESCENDER' },
        accent: Option.none(),
        left: (script: Laid, italic: number) => -(script.width + italic) / 2,
    },
    over: {
        sign: 1,
        edge: 'ascent',
        inner: 'descent',
        largeop: { shift: 'UPPER_LIMIT_BASELINE_RISE_MIN', gap: 'UPPER_LIMIT_GAP_MIN' },
        stretchy: { shift: 'STRETCH_STACK_TOP_SHIFT_UP', gap: 'STRETCH_STACK_GAP_BELOW_MIN' },
        bar: { gap: 'OVERBAR_VERTICAL_GAP', extra: 'OVERBAR_EXTRA_ASCENDER' },
        accent: Option.some<Constant>('ACCENT_BASE_HEIGHT'),
        left: (script: Laid, italic: number) => italic / 2 - script.accent,
    },
} as const satisfies Record.ReadonlyRecord<
    string,
    Record<'largeop' | 'stretchy', Record<'shift' | 'gap', Constant>> & {
        readonly sign: number;
        readonly edge: 'ascent' | 'descent';
        readonly inner: 'ascent' | 'descent';
        readonly bar: Record<'gap' | 'extra', Constant>;
        readonly accent: Option.Option<Constant>;
        left(script: Laid, italic: number): number;
    }
>;
const AXES = {
    horizontal: { place: (offset: number) => ({ x: offset, y: 0 }), width: ({ advance }: Record<'advance' | 'widest', number>) => advance },
    vertical: { place: (offset: number) => ({ x: 0, y: offset }), width: ({ widest }: Record<'advance' | 'widest', number>) => widest },
} as const satisfies Record<Axis, { place(offset: number): Pick<Glyph, 'x' | 'y'>; width(extents: Record<'advance' | 'widest', number>): number }>;

// --- [MODELS] --------------------------------------------------------------------------

const Element = Data.taggedEnum<Element>();

class Formula extends Data.Class<{ readonly width: number; readonly ascent: number; readonly descent: number; readonly glyphs: readonly Glyph[]; readonly rules: readonly Box[] }> {
    static readonly Element = Element;
    static readonly of = Effect.fn('Formula.of')(function* (element: Element, table: MathTable, { style = CharacterStyle.make({}), display = 'inline' }: { readonly style?: CharacterStyle; readonly display?: 'block' | 'inline' } = {}) {
        const laid = row({ table, style, direction: Option.getOrElse(style.direction, () => 'LTR' as const), size: style.size, depth: 0, mathStyle: ({ block: 'normal', inline: 'compact' } as const)[display], mathShift: 'normal', form: 'infix', stretch: Option.none() }, [element], true);
        const missing = Array.dedupe(laid.missing);
        return yield* Array.isReadonlyArrayNonEmpty(missing) ? TypographyError.unmapped(`formula in ${table.face.name()}`, missing) : Effect.succeed(new Formula(Struct.pick(laid, ['width', 'ascent', 'descent', 'glyphs', 'rules'])));
    });

    inline(at: number) {
        return Paragraph.Styled.Inline({ span: Span.make({ start: at, end: at + 1 }), width: this.width, ascent: this.ascent, descent: this.descent });
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const ranges = (points: string) =>
    points.split(' ').flatMap((range) => {
        const [start = 0, end = start] = range.split('-').map((hex) => globalThis.Number.parseInt(hex, 16));
        return Array.range(start, end);
    });
const INLINE = new Set(
    ranges(
        '3D 5E-5F 7E AF 2C6-2C7 2C9 2CD 2DC 2F7 302 332 203E 20D0-20D1 20D6-20D7 20E1 2190 2192 2194 2198-219E 21A0 21A2-21A4 21A6 21A9-21AE 21B4 21B9 21BC-21BD 21C0-21C1 21C4 21C6-21C7 21C9 21CB-21D0 21D2 21D4 21DA-21DD 21E0 21E2 21E4-21E6 21E8 21F0 21F4 21F6-21FF 2322-2323 23B4-23B5 23DC-23E1 2500 2794 2799 279B-27A1 27A5-27A6 27A8-27AF 27B1 27B3 27B5 27B8 27BA-27BE 27F4-27FF 2900-2907 290C-2911 2914-2920 2942-2948 294A-294B 294E 2950 2952-2953 2956-2957 295A-295B 295E-295F 2962 2964 2966-296D 2970-2975 297C-297D 2B04-2B05 2B0C 2B30-2B3E 2B40-2B4C 2B60 2B62 2B64 2B6A 2B6C 2B70 2B72 2B7A 2B7C 2B80 2B82 2B84 2B86 2B95 FE35-FE38 1EEF0-1EEF1',
    ),
);
const DICTIONARY = Map.groupBy(
    Record.toEntries(CATEGORIES).flatMap(([name, { form, points }]) => ranges(points).map((point) => ({ point, form, name }))),
    Struct.get('point'),
);
const spaceLike: (element: Element) => boolean = Match.type<Element>().pipe(
    Match.tag('Mtext', 'Mspace', () => true),
    Match.tag('Mrow', ({ children }) => children.every(spaceLike)),
    Match.orElse(() => false),
);
const read = (scope: Scope, name: Constant) => scope.table.constants[name] * scope.size;
const within = (scope: Scope, changes: Partial<Scope> = {}): Scope => ({ ...scope, form: 'infix', stretch: Option.none(), ...changes });
const deeper = (scope: Scope, by: number, { sized = true, ...changes }: Partial<Scope> & { readonly sized?: boolean } = {}): Scope => {
    const depth = scope.depth + by;
    const [script, scriptScript] = [scope.table.constants.SCRIPT_PERCENT_SCALE_DOWN / 100 || SCALE_DOWN, scope.table.constants.SCRIPT_SCRIPT_PERCENT_SCALE_DOWN / 100 || SCALE_DOWN ** 2];
    const [factor, steps] = Match.value({ from: scope.depth, to: depth }).pipe(
        Match.when(
            ({ from, to }) => from === to,
            () => [1, 0] as const,
        ),
        Match.when(
            ({ from, to }) => from <= 0 && to >= 2,
            () => [scriptScript, 2] as const,
        ),
        Match.when({ from: 1 }, () => [scriptScript / script, 1] as const),
        Match.when({ to: 1 }, () => [script, 1] as const),
        Match.orElse(() => [1, 0] as const),
    );
    return within(scope, { depth, size: sized ? scope.size * factor * SCALE_DOWN ** (by - steps) : scope.size, mathStyle: 'compact', ...changes });
};
const blank = (width: number, ascent = 0, descent = 0): Laid => ({ width, ascent, descent, italic: 0, accent: width / 2, operator: Option.none(), glyphs: [], rules: [], missing: [] });
const bar = (width: number, thickness: number): Laid => ({ ...blank(width, thickness), rules: [Box.make({ x: 0, y: 0, width, height: thickness })] });
const lone = (glyphs: readonly Glyph[]) => Option.map(Option.liftPredicate(glyphs, Predicate.isTupleOf(1)), ([only]) => only.glyph);
const stretchable = (laid: Laid, axis: Axis) => Option.exists(laid.operator, (operator) => operator.stretchy && operator.axis === axis);
const centered = (laid: Laid, middle: number): Laid => {
    const by = (laid.ascent - laid.descent) / 2 - middle;
    return { ...laid, ascent: laid.ascent - by, descent: laid.descent + by, glyphs: laid.glyphs.map((glyph) => ({ ...glyph, y: glyph.y - by })) };
};
const assemble = (scope: Scope, parts: readonly { readonly laid: Laid; readonly x: number; readonly y: number }[], { width, ...fields }: Pick<Laid, 'width'> & Partial<Pick<Laid, 'italic' | 'operator'>>): Laid => {
    const placed = parts.map((part) => ({ ...part, x: scope.direction === 'RTL' ? width - part.x - part.laid.width : part.x }));
    return {
        ...blank(width, Math.max(0, ...placed.map(({ laid, y }) => y + laid.ascent)), Math.max(0, ...placed.map(({ laid, y }) => laid.descent - y))),
        ...fields,
        glyphs: placed.flatMap(({ laid, x, y }) => laid.glyphs.map((glyph) => ({ ...glyph, x: glyph.x + x, y: glyph.y + y }))),
        rules: placed.flatMap(({ laid, x, y }) => laid.rules.map((rule) => Box.make({ ...rule, x: rule.x + x, y: rule.y + y }))),
        missing: placed.flatMap(({ laid }) => laid.missing),
    };
};
const token = (scope: Scope, text: string, transform: CharacterStyle['transform']): Laid => {
    const mapped = TextTransform.of(text, [{ span: Span.of(text), style: { transform, language: scope.style.language } }], PROSE).text;
    const shaped = ShapedText.of(scope.table.face, ShapedText.Run.make({ text: mapped, direction: Option.liftPredicate(scope.direction, () => [...mapped].length === 1) }), CharacterStyle.make({ ...scope.style, size: scope.size, direction: Option.none() }));
    const [, glyphs] = Array.mapAccum(shaped.glyphs, 0, (pen, { glyph, xAdvance, xOffset, yOffset }) => [pen + xAdvance, { glyph, x: pen + xOffset, y: yOffset, size: scope.size }] as const);
    const ink = Option.getOrElse(shaped.extents(), () => Box.zero);
    const width = shaped.advance();
    return {
        ...blank(width, ink.maxY, -ink.minY),
        italic: Option.match(lone(glyphs), { onNone: () => 0, onSome: (glyph) => scope.table.italicCorrection(glyph) * scope.size }),
        accent: Option.match(lone(glyphs), { onNone: () => width / 2, onSome: (glyph) => scope.table.topAccent(glyph) * scope.size }),
        glyphs,
        missing: shaped.missing,
    };
};
const stretched = (scope: Scope, glyph: number, { axis, size }: { readonly axis: Axis; readonly size: number }): Laid => {
    const { face } = scope.table;
    const { glyphs, advance, italicCorrection } = scope.table.stretch(glyph, axis, size / scope.size);
    const placed = glyphs.map((part) => ({ glyph: part.glyph, size: scope.size, ...AXES[axis].place(part.offset * scope.size) }));
    const inks = placed.flatMap((part) =>
        Option.fromUndefinedOr(face.font.glyphExtents(part.glyph)).pipe(
            Option.map(({ yBearing, height }) => ({ top: part.y + face.em(yBearing) * scope.size, bottom: part.y + face.em(yBearing + height) * scope.size })),
            Option.toArray,
        ),
    );
    return {
        ...blank(
            AXES[axis].width({ advance: advance * scope.size, widest: Math.max(0, ...placed.map((part) => face.em(face.font.glyphHAdvance(part.glyph)) * scope.size)) }),
            Array.match(inks, { onEmpty: () => 0, onNonEmpty: (all) => Array.max(Array.map(all, Struct.get('top')), Order.Number) }),
            Array.match(inks, { onEmpty: () => 0, onNonEmpty: (all) => -Array.min(Array.map(all, Struct.get('bottom')), Order.Number) }),
        ),
        italic: italicCorrection * scope.size,
        glyphs: placed,
    };
};
const row = (scope: Scope, elements: readonly Element[], root: boolean): Laid => {
    const solid = elements.flatMap((element, index) => (spaceLike(element) ? [] : [index]));
    const children = elements.map((element, index) => {
        const form = Match.value({ count: solid.length, index }).pipe(
            Match.when({ count: 1 }, () => scope.form),
            Match.when({ index: solid[0] ?? -1 }, () => 'prefix' as const),
            Match.when({ index: solid.at(-1) ?? -1 }, () => 'postfix' as const),
            Match.orElse(() => 'infix' as const),
        );
        return (stretch: Option.Option<Stretch>) => lay(element, within(scope, { stretch, form }));
    });
    const loose = children.map((child) => child(Option.none()));
    const rigid = loose.filter((laid) => !stretchable(laid, 'vertical'));
    const target = Option.orElse(scope.stretch, () => Option.some<Stretch>({ axis: 'vertical', ascent: Math.max(0, ...rigid.map(Struct.get('ascent'))), descent: Math.max(0, ...rigid.map(Struct.get('descent'))) }));
    const laids = Array.zipWith(loose, children, (laid, child) => ((Option.isSome(scope.stretch) ? Option.isSome(laid.operator) : stretchable(laid, 'vertical')) ? child(target) : laid));
    const operator = solid.length === 1 ? Option.flatMap(Array.get(laids, solid[0] ?? 0), Struct.get('operator')) : Option.none();
    const spaced = root || Option.isNone(operator);
    const [end, parts] = Array.mapAccum(laids, { offset: 0, italic: 0 }, (state, laid) => {
        const slanted = Option.isNone(laid.operator) && laid.italic !== 0;
        const space = laid.operator.pipe(
            Option.filter(() => spaced),
            Option.getOrElse(() => ({ lspace: 0, rspace: 0 })),
        );
        const x = state.offset + (slanted ? 0 : state.italic) + space.lspace;
        return [
            { offset: x + laid.width + space.rspace, italic: slanted ? laid.italic : 0 },
            { laid, x, y: 0 },
        ] as const;
    });
    return assemble(scope, parts, { width: end.offset + end.italic, italic: end.italic, operator });
};
const attach = (scope: Scope, base: Laid, scripts: { readonly sub: Option.Option<Laid>; readonly sup: Option.Option<Laid> }): Laid => {
    const [below, above] = Option.exists(base.operator, Struct.get('largeop')) ? [base.italic, 0] : [0, base.italic];
    const sub = Option.map(scripts.sub, (laid) => ({ laid, shift: Math.max(read(scope, 'SUBSCRIPT_SHIFT_DOWN'), laid.ascent - read(scope, 'SUBSCRIPT_TOP_MAX'), read(scope, 'SUBSCRIPT_BASELINE_DROP_MIN') + base.descent) }));
    const sup = Option.map(scripts.sup, (laid) => ({ laid, shift: Math.max(read(scope, STYLES[scope.mathShift].superscript), read(scope, 'SUPERSCRIPT_BOTTOM_MIN') + laid.descent, base.ascent - read(scope, 'SUPERSCRIPT_BASELINE_DROP_MAX')) }));
    const { raise, lower } = Option.match(Option.all([sub, sup]), {
        onNone: () => ({ raise: 0, lower: 0 }),
        onSome: ([low, high]) => {
            const lacking = Math.max(0, read(scope, 'SUB_SUPERSCRIPT_GAP_MIN') - (low.shift - low.laid.ascent + high.shift - high.laid.descent));
            const raised = Number.clamp(read(scope, 'SUPERSCRIPT_BOTTOM_MAX_WITH_SUBSCRIPT') - (high.shift - high.laid.descent), { minimum: 0, maximum: lacking });
            return { raise: raised, lower: lacking - raised };
        },
    });
    const attached = Array.getSomes([sub.pipe(Option.map(({ laid, shift }) => ({ laid, x: base.width - below, y: -(shift + lower) }))), sup.pipe(Option.map(({ laid, shift }) => ({ laid, x: base.width + above, y: shift + raise })))]);
    const reach = Array.match(attached, {
        onEmpty: () => base.width,
        onNonEmpty: (held) =>
            Array.max(
                Array.map(held, ({ laid, x }) => x + laid.width),
                Order.Number,
            ),
    });
    return assemble(scope, [{ laid: base, x: 0, y: 0 }, ...attached], { width: reach + read(scope, 'SPACE_AFTER_SCRIPT'), operator: base.operator });
};
const scripted = (scope: Scope, base: Element, { sub, sup }: { readonly sub: Option.Option<Element>; readonly sup: Option.Option<Element> }) =>
    attach(scope, lay(base, within(scope, { form: scope.form, stretch: scope.stretch })), {
        sub: Option.map(sub, (element) => lay(element, deeper(scope, 1, { form: 'postfix', mathShift: 'compact' }))),
        sup: Option.map(sup, (element) => lay(element, deeper(scope, 1, { form: 'postfix' }))),
    });
const limits = (scope: Scope, base: Element, scripts: Record<keyof typeof SIDES, Option.Option<{ readonly element: Element; readonly accent: boolean }>>): Laid => {
    const nucleus = (stretch: Option.Option<Stretch>) => lay(base, within(scope, { form: scope.form, stretch, mathShift: Option.exists(scripts.over, Struct.get('accent')) ? 'compact' : scope.mathShift }));
    const first = nucleus(scope.stretch);
    const loose = Record.map(
        scripts,
        Option.map(({ element, accent }) => {
            const again = (stretch: Option.Option<Stretch>) => lay(element, deeper(scope, 1, { sized: !accent, form: 'postfix', stretch }));
            return { accent, again, laid: again(Option.none()) };
        }),
    );
    const candidates = [...(Option.isSome(scope.stretch) ? [] : [first]), ...Array.getSomes(Record.values(loose)).map(Struct.get('laid'))];
    const target = Option.some<Stretch>({ axis: 'horizontal', size: Math.max(0, ...candidates.filter((laid) => !stretchable(laid, 'horizontal')).map(Struct.get('width'))) });
    const body = Option.isNone(scope.stretch) && stretchable(first, 'horizontal') ? nucleus(target) : first;
    const italic = Option.exists(body.operator, Struct.get('largeop')) ? body.italic : 0;
    const kind = Option.flatMap(
        body.operator,
        Match.type<Operator>().pipe(
            Match.when({ largeop: true }, () => 'largeop' as const),
            Match.when({ stretchy: true, axis: 'horizontal' }, () => 'stretchy' as const),
            Match.option,
        ),
    );
    const place = (key: keyof typeof SIDES, { accent, again, laid: settled }: Option.Option.Value<(typeof loose)[typeof key]>) => {
        const side = SIDES[key];
        const laid = stretchable(settled, 'horizontal') ? again(target) : settled;
        const accented = Math.max(0, Option.match(side.accent, { onNone: () => 0, onSome: (name) => read(scope, name) }) - body[side.edge]);
        const reach = Option.match(kind, { onSome: (limit) => Math.max(read(scope, side[limit].shift), read(scope, side[limit].gap) + laid[side.inner]), onNone: () => laid[side.inner] + (accent ? accented : read(scope, side.bar.gap)) });
        const extra = Option.isNone(kind) ? read(scope, side.bar.extra) : 0;
        return { laid: { ...laid, ascent: laid.ascent + extra, descent: laid.descent + extra }, left: side.left(laid, italic), y: side.sign * (body[side.edge] + reach) };
    };
    const placed = Array.prepend(Array.getSomes([loose.under.pipe(Option.map((script) => place('under', script))), loose.over.pipe(Option.map((script) => place('over', script)))]), { laid: body, left: -body.width / 2, y: 0 });
    const start = Array.min(Array.map(placed, Struct.get('left')), Order.Number);
    return Option.exists(first.operator, Struct.get('movablelimits')) && scope.mathStyle === 'compact'
        ? attach(scope, first, { sub: Option.map(loose.under, Struct.get('laid')), sup: Option.map(loose.over, Struct.get('laid')) })
        : assemble(
              scope,
              placed.map(({ laid, left, y }) => ({ laid, x: left - start, y })),
              {
                  width:
                      Array.max(
                          Array.map(placed, ({ laid, left }) => left + laid.width),
                          Order.Number,
                      ) - start,
                  operator: body.operator,
              },
          );
};
const radical = (scope: Scope, base: Element, index: Option.Option<Element>): Laid => {
    const inner = within(scope, { mathShift: 'compact' });
    const body = lay(base, inner);
    const [gap, rule, extra] = [read(scope, STYLES[scope.mathStyle].radicalGap), read(scope, 'RADICAL_RULE_THICKNESS'), read(scope, 'RADICAL_EXTRA_ASCENDER')];
    const sign = token(scope, '√', scope.style.transform);
    const surd = Option.match(lone(sign.glyphs), { onNone: () => sign, onSome: (glyph) => stretched(scope, glyph, { axis: 'vertical', size: rule + gap + body.ascent + body.descent }) });
    const ascent = body.ascent + gap + rule + extra;
    const root = assemble(
        scope,
        [
            { laid: surd, x: 0, y: ascent - extra - surd.ascent },
            { laid: body, x: surd.width, y: 0 },
            { laid: bar(body.width, rule), x: surd.width, y: ascent - extra - rule },
            { laid: blank(0, ascent), x: 0, y: 0 },
        ],
        { width: surd.width + body.width },
    );
    return Option.match(index, {
        onNone: () => root,
        onSome: (element) => {
            const degree = lay(element, deeper(inner, 2));
            const [before, after] = [Math.max(0, read(scope, 'RADICAL_KERN_BEFORE_DEGREE')), Math.max(-degree.width, read(scope, 'RADICAL_KERN_AFTER_DEGREE'))];
            const raise = (scope.table.constants.RADICAL_DEGREE_BOTTOM_RAISE_PERCENT / 100) * (root.ascent + root.descent);
            return assemble(
                scope,
                [
                    { laid: degree, x: before, y: raise - root.descent + degree.descent },
                    { laid: root, x: before + degree.width + after, y: 0 },
                ],
                { width: before + degree.width + after + root.width },
            );
        },
    });
};
const lay = (element: Element, scope: Scope): Laid =>
    Element.$match(element, {
        Mi: ({ text }) => token(scope, text, { case: 'math-auto', fullWidth: false, fullSizeKana: false }),
        Mn: ({ text }) => token(scope, text, scope.style.transform),
        Mtext: ({ text }) => token(scope, text, scope.style.transform),
        Mspace: ({ width }) => blank(width * scope.size),
        Mrow: ({ children }) => row(scope, children, false),
        Mo: ({ text, stretchy, form }) => {
            const points = Array.map(Array.fromIterable(text), (character) => character.codePointAt(0) ?? 0);
            const [point = 0, mark = 0] = points;
            const entries = Match.value(points.length).pipe(
                Match.when(1, () => Option.liftPredicate(point, (held) => !Number.between(held, { minimum: PAIRED, maximum: 0x3_ff }))),
                Match.when(2, () =>
                    mark === 0x3_38 || mark === 0x20_d2
                        ? Option.some(point)
                        : Option.map(
                              Array.findFirstIndex(PAIRS, (pair) => pair === text),
                              (index) => PAIRED + index,
                          ),
                ),
                Match.orElse(() => Option.none<number>()),
                Option.flatMapNullishOr((key) => DICTIONARY.get(key)),
                Option.getOrElse(() => []),
            );
            const entry = form.pipe(
                Option.match({ onSome: Array.of, onNone: () => [scope.form, 'infix', 'postfix', 'prefix'] as const }),
                Array.findFirst((held) => Array.findFirst(entries, (candidate) => candidate.form === held)),
                Option.match({ onNone: () => DEFAULT, onSome: ({ name }) => CATEGORIES[name] }),
            );
            const has = (property: Property) => entry.properties.some((held) => held === property);
            const props: Operator = {
                stretchy: Option.getOrElse(stretchy, () => has('stretchy')),
                symmetric: has('symmetric'),
                largeop: has('largeop'),
                movablelimits: has('movablelimits'),
                lspace: entry.lspace * scope.size,
                rspace: entry.rspace * scope.size,
                axis: points.length === 1 && INLINE.has(point) ? 'horizontal' : 'vertical',
            };
            const plain = token(scope, text, scope.style.transform);
            const axisHeight = read(scope, 'AXIS_HEIGHT');
            const laid = lone(plain.glyphs).pipe(
                Option.filter(() => points.length === 1),
                Option.match({
                    onNone: () => plain,
                    onSome: (glyph) =>
                        Match.value({
                            constraint: scope.stretch.pipe(
                                Option.filter((held) => props.stretchy && held.axis === props.axis),
                                Option.getOrUndefined,
                            ),
                            display: !props.stretchy && props.largeop && scope.mathStyle === 'normal',
                        }).pipe(
                            Match.when({ constraint: { axis: 'horizontal' } }, ({ constraint }) => stretched(scope, glyph, constraint)),
                            Match.when({ constraint: { axis: 'vertical' } }, ({ constraint }) => {
                                const reach = Math.max(constraint.ascent - axisHeight, constraint.descent + axisHeight);
                                const [ascent, descent] = props.symmetric ? [reach + axisHeight, reach - axisHeight] : [constraint.ascent, constraint.descent];
                                const [total, least] = [ascent + descent, plain.ascent + plain.descent];
                                const top = Match.value(total).pipe(
                                    Match.when(Number.isLessThanOrEqualTo(0), () => least / 2 + axisHeight),
                                    Match.when(Number.isLessThan(least), () => Math.max(0, ((ascent - axisHeight) * least) / total + axisHeight)),
                                    Match.orElse(() => ascent),
                                );
                                const bottom = total < least ? least - top : descent;
                                return centered(stretched(scope, glyph, { axis: 'vertical', size: top + bottom }), (top - bottom) / 2);
                            }),
                            Match.when({ display: true }, () => {
                                const large = stretched(scope, glyph, { axis: 'vertical', size: read(scope, 'DISPLAY_OPERATOR_MIN_HEIGHT') });
                                return props.symmetric ? centered(large, axisHeight) : large;
                            }),
                            Match.orElse(() => plain),
                        ),
                }),
            );
            return { ...laid, operator: Option.some(props) };
        },
        Mfrac: ({ numerator, denominator, thickness }) => {
            const inner = deeper(scope, scope.mathStyle === 'compact' ? 1 : 0);
            const top = lay(numerator, { ...inner, form: scope.form, stretch: scope.stretch });
            const bottom = lay(denominator, { ...inner, mathShift: 'compact' });
            const rule = Math.max(0, Option.match(thickness, { onNone: () => read(scope, 'FRACTION_RULE_THICKNESS'), onSome: (em) => em * scope.size }));
            const [axisHeight, names] = [read(scope, 'AXIS_HEIGHT'), STYLES[scope.mathStyle]];
            const lacking = Math.max(0, read(scope, names.stackGap) - (read(scope, names.bottom) - bottom.ascent + read(scope, names.top) - top.descent));
            const [up, down] =
                rule > 0
                    ? [Math.max(read(scope, names.numerator), axisHeight + rule / 2 + read(scope, names.numeratorGap) + top.descent), Math.max(read(scope, names.denominator), rule / 2 + read(scope, names.denominatorGap) + bottom.ascent - axisHeight)]
                    : [read(scope, names.top) + lacking / 2, read(scope, names.bottom) + lacking / 2];
            const width = Math.max(top.width, bottom.width);
            return assemble(scope, [{ laid: top, x: (width - top.width) / 2, y: up }, { laid: bottom, x: (width - bottom.width) / 2, y: -down }, ...(rule > 0 ? [{ laid: bar(width, rule), x: 0, y: axisHeight - rule / 2 }] : [])], { width, operator: top.operator });
        },
        Msqrt: ({ base }) => radical(scope, base, Option.none()),
        Mroot: ({ base, index }) => radical(scope, base, Option.some(index)),
        Msub: ({ base, sub }) => scripted(scope, base, { sub: Option.some(sub), sup: Option.none() }),
        Msup: ({ base, sup }) => scripted(scope, base, { sub: Option.none(), sup: Option.some(sup) }),
        Msubsup: ({ base, sub, sup }) => scripted(scope, base, { sub: Option.some(sub), sup: Option.some(sup) }),
        Munder: ({ base, under, accentunder }) => limits(scope, base, { under: Option.some({ element: under, accent: accentunder }), over: Option.none() }),
        Mover: ({ base, over, accent }) => limits(scope, base, { under: Option.none(), over: Option.some({ element: over, accent }) }),
        Munderover: ({ base, under, over, accentunder, accent }) => limits(scope, base, { under: Option.some({ element: under, accent: accentunder }), over: Option.some({ element: over, accent }) }),
    });

// --- [EXPORTS] -------------------------------------------------------------------------

export { Formula };
