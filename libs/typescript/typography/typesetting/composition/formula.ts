import { Box } from '@rasm/vector/primitives/box';
import { Point } from '@rasm/vector/primitives/point';
import { Array, Data, Effect, Function, Match, Number, Option, Order, Predicate, Record, Struct } from 'effect';
import { OperatorDictionary } from '#/composition/operator-dictionary';
import { Paragraph } from '#/composition/paragraph';
import { TypographyError } from '#/errors';
import type { MathTable } from '#/font/math';
import { ShapedText } from '#/shaping/shaped-text';
import { CharacterStyle } from '#/style/character';
import { Direction } from '#/text/direction';
import { Span } from '#/text/span';
import { TextTransform } from '#/text/transform';

// --- [TYPES] ---------------------------------------------------------------------------

type Entry = typeof OperatorDictionary.fallback;
type Form = keyof NonNullable<(typeof OperatorDictionary.entries)[string]>;
type Axis = Parameters<MathTable['stretch']>[1];
type Constant = keyof MathTable['constants'];
type Scriptlevel = Data.TaggedEnum<{ Add: { readonly by: number }; Set: { readonly level: number } }>;
type Scripts<A> = Record<'sub' | 'sup', Option.Option<A>>;
type Element = Data.TaggedEnum<{
    Mi: { readonly text: string };
    Mn: { readonly text: string };
    Mo: { readonly text: string; readonly attributes: Partial<Entry & { readonly form: Form; readonly minsize: number; readonly maxsize: number }> };
    Mtext: { readonly text: string };
    Mspace: { readonly attributes: Partial<Record<'width' | 'height' | 'depth', number>> };
    Mrow: { readonly children: readonly Element[] };
    Mstyle: { readonly children: readonly Element[]; readonly attributes: { readonly displaystyle?: boolean; readonly scriptlevel?: Scriptlevel } };
    Mphantom: { readonly children: readonly Element[] };
    Mpadded: { readonly children: readonly Element[]; readonly attributes: Partial<Record<'width' | 'height' | 'depth' | 'lspace' | 'voffset', number>> };
    Mfrac: { readonly numerator: Element; readonly denominator: Element; readonly thickness: Option.Option<number> };
    Msqrt: { readonly base: Element };
    Mroot: { readonly base: Element; readonly index: Element };
    Msub: { readonly base: Element; readonly sub: Element };
    Msup: { readonly base: Element; readonly sup: Element };
    Msubsup: { readonly base: Element; readonly sub: Element; readonly sup: Element };
    Mmultiscripts: { readonly base: Element; readonly postscripts: readonly Scripts<Element>[]; readonly prescripts: readonly Scripts<Element>[] };
    Munder: { readonly base: Element; readonly under: Element; readonly accentunder: boolean };
    Mover: { readonly base: Element; readonly over: Element; readonly accent: boolean };
    Munderover: { readonly base: Element; readonly under: Element; readonly over: Element; readonly accentunder: boolean; readonly accent: boolean };
    Mtable: { readonly rows: readonly (readonly { readonly children: readonly Element[]; readonly attributes: Partial<Record<'columnspan' | 'rowspan', number>> }[])[] };
}>;
type Glyph = { readonly glyph: number; readonly x: number; readonly y: number; readonly size: number };
type Operator = Entry & { readonly axis: Axis };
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

const OVERLAYS = new Set(['̸', '⃒']);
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
} as const satisfies Record<string, Record<string, Constant>>;
const SIDES = {
    under: {
        sign: -1,
        edge: 'descent',
        inner: 'ascent',
        largeop: { shift: 'LOWER_LIMIT_BASELINE_DROP_MIN', gap: 'LOWER_LIMIT_GAP_MIN' },
        stretchy: { shift: 'STRETCH_STACK_BOTTOM_SHIFT_DOWN', gap: 'STRETCH_STACK_GAP_ABOVE_MIN' },
        bar: { gap: 'UNDERBAR_VERTICAL_GAP', extra: 'UNDERBAR_EXTRA_DESCENDER' },
        accent: () => 0,
        extend: (script: Laid, extra: number) => ({ ...script, descent: script.descent + extra }),
        left: (script: Laid, italic: number) => -(script.width + italic) / 2,
    },
    over: {
        sign: 1,
        edge: 'ascent',
        inner: 'descent',
        largeop: { shift: 'UPPER_LIMIT_BASELINE_RISE_MIN', gap: 'UPPER_LIMIT_GAP_MIN' },
        stretchy: { shift: 'STRETCH_STACK_TOP_SHIFT_UP', gap: 'STRETCH_STACK_GAP_BELOW_MIN' },
        bar: { gap: 'OVERBAR_VERTICAL_GAP', extra: 'OVERBAR_EXTRA_ASCENDER' },
        accent: (scope: Scope, base: Laid) => Math.max(0, read(scope, 'ACCENT_BASE_HEIGHT') - base.ascent),
        extend: (script: Laid, extra: number) => ({ ...script, ascent: script.ascent + extra }),
        left: (script: Laid, italic: number) => italic / 2 - script.accent,
    },
} as const satisfies Record<
    string,
    Record<'largeop' | 'stretchy', Record<'shift' | 'gap', Constant>> & {
        readonly sign: number;
        readonly edge: 'ascent' | 'descent';
        readonly inner: 'ascent' | 'descent';
        readonly bar: Record<'gap' | 'extra', Constant>;
        accent(scope: Scope, base: Laid): number;
        extend(script: Laid, extra: number): Laid;
        left(script: Laid, italic: number): number;
    }
>;
const AXES = {
    horizontal: { place: (offset: number) => ({ x: offset, y: 0 }) },
    vertical: { place: (offset: number) => ({ x: 0, y: offset }) },
} as const satisfies Record<Axis, { place(offset: number): Pick<Glyph, 'x' | 'y'> }>;

// --- [MODELS] --------------------------------------------------------------------------

const Element = Data.taggedEnum<Element>();
const Scriptlevel = Data.taggedEnum<Scriptlevel>();

class Formula extends Data.Class<{ readonly width: number; readonly ascent: number; readonly descent: number; readonly glyphs: readonly Glyph[]; readonly rules: readonly Box[] }> {
    static readonly Element = Element;
    static readonly Scriptlevel = Scriptlevel;
    static readonly of = Effect.fn('Formula.of')(function* (element: Element, table: MathTable, { style = CharacterStyle.make({}), display = 'inline' }: { readonly style?: CharacterStyle; readonly display?: 'block' | 'inline' } = {}) {
        const laid = row({ table, style, direction: Option.getOrElse(style.direction, () => 'LTR' as const), size: style.size, depth: 0, mathStyle: ({ block: 'normal', inline: 'compact' } as const)[display], mathShift: 'normal', form: 'infix', stretch: Option.none() }, [element], true);
        const missing = Array.dedupe(laid.missing);
        return yield* Array.isReadonlyArrayNonEmpty(missing) ? TypographyError.of({ _tag: 'Unmapped', characters: missing }, `formula in ${table.face.name()}`) : Effect.succeed(new Formula(Struct.pick(laid, ['width', 'ascent', 'descent', 'glyphs', 'rules'])));
    });

    inline(at: number) {
        return Paragraph.Styled.Inline({ span: Span.make({ start: at, end: at + 1 }), width: this.width, ascent: this.ascent, descent: this.descent });
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const spaceLike: (element: Element) => boolean = Match.type<Element>().pipe(
    Match.tag('Mtext', 'Mspace', () => true),
    Match.tag('Mrow', 'Mstyle', 'Mphantom', 'Mpadded', ({ children }) => children.every(spaceLike)),
    Match.orElse(() => false),
);
const read = (scope: Scope, name: Constant) => scope.table.constants[name] * scope.size;
const largest = (values: readonly number[]) => Array.match(values, { onEmpty: () => 0, onNonEmpty: Array.max(Order.Number) });
const within = (scope: Scope, changes: Partial<Scope> = {}): Scope => ({ ...scope, form: 'infix', stretch: Option.none(), ...changes });
const deeper = (scope: Scope, by: number, { sized = true, ...changes }: Partial<Scope> & { readonly sized?: boolean } = {}): Scope => {
    const [from, to] = [Math.min(scope.depth, scope.depth + by), Math.max(scope.depth, scope.depth + by)];
    const { SCRIPT_PERCENT_SCALE_DOWN: script, SCRIPT_SCRIPT_PERCENT_SCALE_DOWN: scriptScript } = scope.table.constants;
    const [factor, steps] = Match.value({ from, to }).pipe(
        Match.when(
            ({ from: low, to: high }) => low === high,
            () => [1, 0] as const,
        ),
        Match.when(
            ({ from: low, to: high }) => low <= 0 && high >= 2,
            () => [scriptScript, 2] as const,
        ),
        Match.when({ from: 1 }, () => [scriptScript / script, 1] as const),
        Match.when({ to: 1 }, () => [script, 1] as const),
        Match.orElse(() => [1, 0] as const),
    );
    return within(scope, { depth: scope.depth + by, size: sized ? scope.size * (factor * 0.71 ** (to - from - steps)) ** Math.sign(by) : scope.size, mathStyle: 'compact', ...changes });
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
    const placed = parts.map((part) => ({ ...part, x: Direction.toVisual(scope.direction, part.x, width - part.x - part.laid.width)[0] }));
    return {
        ...blank(width, largest(placed.map(({ laid, y }) => y + laid.ascent)), largest(placed.map(({ laid, y }) => laid.descent - y))),
        ...fields,
        glyphs: placed.flatMap(({ laid, x, y }) => laid.glyphs.map((glyph) => ({ ...glyph, x: glyph.x + x, y: glyph.y + y }))),
        rules: placed.flatMap(({ laid, x, y }) => laid.rules.map((rule) => Box.make({ ...rule, x: rule.x + x, y: rule.y + y }))),
        missing: placed.flatMap(({ laid }) => laid.missing),
    };
};
const token = (scope: Scope, text: string, transform: CharacterStyle['transform']): Laid => {
    const mapped = TextTransform.of(text, [{ span: Span.of(text), style: { transform, language: scope.style.language } }]).text;
    const shaped = ShapedText.of(scope.table.face, ShapedText.Run.make({ text: mapped, direction: Option.liftPredicate(scope.direction, () => [...mapped].length === 1) }), CharacterStyle.make({ ...scope.style, size: scope.size, direction: Option.none() }));
    const glyphs = shaped.placed(Point.zero).map(({ glyph, pen, xOffset, yOffset }) => ({ glyph, x: pen.x + xOffset, y: pen.y + yOffset, size: scope.size }));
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
    const { glyphs, advance, ascent, descent, italicCorrection } = scope.table.stretch(glyph, axis, size / scope.size);
    return {
        ...blank(advance * scope.size, ascent * scope.size, descent * scope.size),
        italic: italicCorrection * scope.size,
        glyphs: glyphs.map((part) => ({ glyph: part.glyph, size: scope.size, ...AXES[axis].place(part.offset * scope.size) })),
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
    const target = Option.orElse(scope.stretch, () => {
        const measured = Array.match(
            loose.filter((laid) => !stretchable(laid, 'vertical')),
            {
                onEmpty: () => children.map((child) => child(Option.some({ axis: 'vertical', ascent: 0, descent: 0 }))),
                onNonEmpty: Function.identity,
            },
        );
        return Option.some<Stretch>({ axis: 'vertical', ascent: largest(measured.map(Struct.get('ascent'))), descent: largest(measured.map(Struct.get('descent'))) });
    });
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
const attach = (scope: Scope, base: Laid, scripts: Record<'prescripts' | 'postscripts', readonly Scripts<Laid>[]>): Laid => {
    const [below, above] = Option.exists(base.operator, Struct.get('largeop')) ? [base.italic, 0] : [0, base.italic];
    const space = read(scope, 'SPACE_AFTER_SCRIPT');
    const shifts = [...scripts.prescripts, ...scripts.postscripts].map(({ sub, sup }) => {
        const low = Option.map(sub, (laid) => ({ laid, shift: Math.max(read(scope, 'SUBSCRIPT_SHIFT_DOWN'), laid.ascent - read(scope, 'SUBSCRIPT_TOP_MAX'), read(scope, 'SUBSCRIPT_BASELINE_DROP_MIN') + base.descent) }));
        const high = Option.map(sup, (laid) => ({ laid, shift: Math.max(read(scope, STYLES[scope.mathShift].superscript), read(scope, 'SUPERSCRIPT_BOTTOM_MIN') + laid.descent, base.ascent - read(scope, 'SUPERSCRIPT_BASELINE_DROP_MAX')) }));
        return Option.match(Option.all([low, high]), {
            onNone: () => ({ sub: Option.map(low, Struct.get('shift')), sup: Option.map(high, Struct.get('shift')) }),
            onSome: ([held, raised]) => {
                const lacking = Math.max(0, read(scope, 'SUB_SUPERSCRIPT_GAP_MIN') - (held.shift - held.laid.ascent + raised.shift - raised.laid.descent));
                const raise = Number.clamp(read(scope, 'SUPERSCRIPT_BOTTOM_MAX_WITH_SUBSCRIPT') - (raised.shift - raised.laid.descent), { minimum: 0, maximum: lacking });
                return { sub: Option.some(held.shift + lacking - raise), sup: Option.some(raised.shift + raise) };
            },
        });
    });
    const y = { sub: -largest(Array.getSomes(shifts.map(Struct.get('sub')))), sup: largest(Array.getSomes(shifts.map(Struct.get('sup')))) };
    const place = (pair: Scripts<Laid>, x: Record<keyof Scripts<Laid>, (laid: Laid) => number>) => Array.getSomes(Record.collect(pair, (key, script) => Option.map(script, (laid) => ({ laid, x: x[key](laid), y: y[key] }))));
    const [start, before] = Array.mapAccum(scripts.prescripts, 0, (offset, pair) => {
        const end = offset + space + largest(Record.values(pair).flatMap(Option.toArray).map(Struct.get('width')));
        return [end, place(pair, { sub: (laid) => end - laid.width, sup: (laid) => end - laid.width })] as const;
    });
    const [width, after] = Array.mapAccum(scripts.postscripts, start + base.width, (offset, pair) => {
        const placed = place(pair, { sub: () => offset - below, sup: () => offset + above });
        return [largest([offset, ...placed.map(({ laid, x }) => x + laid.width)]) + space, placed] as const;
    });
    return assemble(scope, [...before.flat(), { laid: base, x: start, y: 0 }, ...after.flat()], { width, operator: base.operator });
};
const scripted = (scope: Scope, base: Element, scripts: Record<'prescripts' | 'postscripts', readonly Scripts<Element>[]>) =>
    attach(
        scope,
        lay(base, within(scope, { form: scope.form, stretch: scope.stretch })),
        Record.map(scripts, (pairs) =>
            pairs.map(({ sub, sup }) => ({
                sub: Option.map(sub, (element) => lay(element, deeper(scope, 1, { form: 'postfix', mathShift: 'compact' }))),
                sup: Option.map(sup, (element) => lay(element, deeper(scope, 1, { form: 'postfix' }))),
            })),
        ),
    );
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
    const candidates = [...(Option.isSome(scope.stretch) ? [] : [first]), ...Array.getSomes([loose.under, loose.over]).map(Struct.get('laid'))];
    const target = Option.some<Stretch>({ axis: 'horizontal', size: largest(candidates.filter((laid) => !stretchable(laid, 'horizontal')).map(Struct.get('width'))) });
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
        const shift = Option.match(kind, { onSome: (limit) => Math.max(read(scope, side[limit].shift), read(scope, side[limit].gap) + laid[side.inner]), onNone: () => laid[side.inner] + (accent ? side.accent(scope, body) : read(scope, side.bar.gap)) });
        return { laid: side.extend(laid, Option.isNone(kind) ? read(scope, side.bar.extra) : 0), left: side.left(laid, italic), y: side.sign * (body[side.edge] + shift) };
    };
    const placed = Array.prepend(Array.getSomes([loose.under.pipe(Option.map((script) => place('under', script))), loose.over.pipe(Option.map((script) => place('over', script)))]), { laid: body, left: -body.width / 2, y: 0 });
    const start = Array.min(Array.map(placed, Struct.get('left')), Order.Number);
    return Option.exists(first.operator, Struct.get('movablelimits')) && scope.mathStyle === 'compact'
        ? attach(scope, first, { prescripts: [], postscripts: [{ sub: Option.map(loose.under, Struct.get('laid')), sup: Option.map(loose.over, Struct.get('laid')) }] })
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
            const raise = scope.table.constants.RADICAL_DEGREE_BOTTOM_RAISE_PERCENT * (root.ascent + root.descent);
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
        Mspace: ({ attributes: { width = 0, height = 0, depth = 0 } }) => blank(Math.max(0, width) * scope.size, Math.max(0, height) * scope.size, (Math.max(0, height + depth) - Math.max(0, height)) * scope.size),
        Mrow: ({ children }) => row(scope, children, false),
        Mstyle: ({ children, attributes: { displaystyle, scriptlevel } }) =>
            row(
                deeper(scope, Option.match(Option.fromUndefinedOr(scriptlevel), { onNone: () => 0, onSome: Scriptlevel.$match({ Add: Struct.get('by'), Set: ({ level }) => level - scope.depth }) }), {
                    form: scope.form,
                    stretch: scope.stretch,
                    mathStyle: Option.match(Option.fromUndefinedOr(displaystyle), { onNone: () => scope.mathStyle, onSome: (normal) => (normal ? 'normal' : 'compact') }),
                }),
                children,
                false,
            ),
        Mphantom: ({ children }) => ({ ...row(scope, children, false), glyphs: [], rules: [] }),
        Mpadded: ({ children, attributes }) => {
            const inner = row(scope, children, false);
            const requested = (name: Exclude<keyof typeof attributes, 'voffset'>, otherwise: number) => Option.match(Option.fromUndefinedOr(attributes[name]), { onNone: () => otherwise, onSome: (em) => Math.max(0, em * scope.size) });
            return { ...assemble(scope, [{ laid: inner, x: requested('lspace', 0), y: (attributes.voffset ?? 0) * scope.size }], { width: requested('width', inner.width), operator: inner.operator }), ascent: requested('height', inner.ascent), descent: requested('depth', inner.descent) };
        },
        Mo: ({ text, attributes }) => {
            const content = text.length === 2 && OVERLAYS.has(text.charAt(1)) ? text.charAt(0) : text;
            const { lspace, rspace, ...flags } = {
                ...Option.fromUndefinedOr(attributes.form).pipe(
                    Option.match({ onSome: Array.of, onNone: () => [scope.form, 'infix', 'postfix', 'prefix'] as const }),
                    Array.findFirst((form) => Option.fromUndefinedOr(OperatorDictionary.entries[content]?.[form])),
                    Option.getOrElse(() => OperatorDictionary.fallback),
                ),
                ...Struct.omit(attributes, ['form', 'minsize', 'maxsize']),
            };
            const single = Predicate.isTupleOf(Array.fromIterable(text), 1);
            const operator: Operator = { ...flags, lspace: lspace * scope.size, rspace: rspace * scope.size, axis: single && OperatorDictionary.inline.has(text.codePointAt(0) ?? 0) ? 'horizontal' : 'vertical' };
            const plain = token(scope, text, scope.style.transform);
            const axisHeight = read(scope, 'AXIS_HEIGHT');
            const laid = lone(plain.glyphs).pipe(
                Option.filter(() => single),
                Option.match({
                    onNone: () => plain,
                    onSome: (glyph) =>
                        Match.value({
                            constraint: scope.stretch.pipe(
                                Option.filter((held) => operator.stretchy && held.axis === operator.axis),
                                Option.getOrUndefined,
                            ),
                            display: !operator.stretchy && operator.largeop && scope.mathStyle === 'normal',
                        }).pipe(
                            Match.when({ constraint: { axis: 'horizontal' } }, ({ constraint }) => stretched(scope, glyph, constraint)),
                            Match.when({ constraint: { axis: 'vertical' } }, ({ constraint }) => {
                                const reach = Math.max(constraint.ascent - axisHeight, constraint.descent + axisHeight);
                                const [ascent, descent] = operator.symmetric ? [reach + axisHeight, reach - axisHeight] : [constraint.ascent, constraint.descent];
                                const least = Math.max(0, Option.match(Option.fromUndefinedOr(attributes.minsize), { onNone: () => plain.ascent + plain.descent, onSome: (em) => em * scope.size }));
                                const most = Math.max(least, (attributes.maxsize ?? globalThis.Number.POSITIVE_INFINITY) * scope.size);
                                const bounded = (size: number) => {
                                    const top = Math.max(0, ((ascent - axisHeight) * size) / (ascent + descent) + axisHeight);
                                    return [top, size - top] as const;
                                };
                                const [top, bottom] = Match.value(ascent + descent).pipe(
                                    Match.when(Number.isLessThanOrEqualTo(0), () => [least / 2 + axisHeight, least / 2 - axisHeight] as const),
                                    Match.when(Number.isLessThan(least), () => bounded(least)),
                                    Match.when(Number.isGreaterThan(most), () => bounded(most)),
                                    Match.orElse(() => [ascent, descent] as const),
                                );
                                return centered(stretched(scope, glyph, { axis: 'vertical', size: top + bottom }), (top - bottom) / 2);
                            }),
                            Match.when({ display: true }, () => {
                                const large = stretched(scope, glyph, { axis: 'vertical', size: read(scope, 'DISPLAY_OPERATOR_MIN_HEIGHT') });
                                return operator.symmetric ? centered(large, axisHeight) : large;
                            }),
                            Match.orElse(() => plain),
                        ),
                }),
            );
            return { ...laid, operator: Option.some(operator) };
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
            return assemble(scope, [{ laid: top, x: (width - top.width) / 2, y: up }, { laid: bottom, x: (width - bottom.width) / 2, y: -down }, { laid: blank(0), x: 0, y: 0 }, ...(rule > 0 ? [{ laid: bar(width, rule), x: 0, y: axisHeight - rule / 2 }] : [])], { width, operator: top.operator });
        },
        Msqrt: ({ base }) => radical(scope, base, Option.none()),
        Mroot: ({ base, index }) => radical(scope, base, Option.some(index)),
        Msub: ({ base, sub }) => scripted(scope, base, { prescripts: [], postscripts: [{ sub: Option.some(sub), sup: Option.none() }] }),
        Msup: ({ base, sup }) => scripted(scope, base, { prescripts: [], postscripts: [{ sub: Option.none(), sup: Option.some(sup) }] }),
        Msubsup: ({ base, sub, sup }) => scripted(scope, base, { prescripts: [], postscripts: [{ sub: Option.some(sub), sup: Option.some(sup) }] }),
        Mmultiscripts: ({ base, prescripts, postscripts }) => scripted(scope, base, Record.map({ prescripts, postscripts }, Array.map(Record.map(Option.orElseSome(() => Element.Mrow({ children: [] })))))),
        Munder: ({ base, under, accentunder }) => limits(scope, base, { under: Option.some({ element: under, accent: accentunder }), over: Option.none() }),
        Mover: ({ base, over, accent }) => limits(scope, base, { under: Option.none(), over: Option.some({ element: over, accent }) }),
        Munderover: ({ base, under, over, accentunder, accent }) => limits(scope, base, { under: Option.some({ element: under, accent: accentunder }), over: Option.some({ element: over, accent }) }),
        Mtable: ({ rows }) => {
            const inner = within(scope, { mathStyle: 'compact' });
            const padding = { inline: 0.4 * scope.size, block: 0.5 * scope.table.face.aspect('ex-height') * scope.size };
            const [, grid] = Array.mapAccum(rows, Array.empty<{ readonly column: number; readonly columns: number; readonly until: number }>(), (held, cells, line) => {
                const spanning = held.filter(({ until }) => until > line).toSorted(Order.mapInput(Order.Number, Struct.get('column')));
                const [, placed] = Array.mapAccum(cells, 0, (cursor, { children, attributes: { columnspan = 1, rowspan = 1 } }) => {
                    const column = spanning.reduce((at, taken) => (taken.column <= at && at < taken.column + taken.columns ? taken.column + taken.columns : at), cursor);
                    const columns = Number.clamp(Math.trunc(columnspan), { minimum: 1, maximum: 1000 });
                    const content = row(inner, children, false);
                    const lines = Match.value(Math.trunc(rowspan)).pipe(
                        Match.when(0, () => rows.length - line),
                        Match.orElse((count) => Number.clamp(count, { minimum: 1, maximum: rows.length - line })),
                    );
                    return [column + columns, { content, column, columns, line, lines, width: content.width + 2 * padding.inline, ascent: content.ascent + padding.block, descent: content.descent + padding.block }] as const;
                });
                return [spanning.concat(placed.filter(({ lines }) => lines > 1).map((cell) => ({ column: cell.column, columns: cell.columns, until: cell.line + cell.lines }))), placed] as const;
            });
            const cells = grid.flat();
            const starts = new Set(cells.map(Struct.get('column')));
            const widths = cells
                .filter(({ columns }) => columns > 1)
                .toSorted(Order.Struct({ columns: Order.Number, column: Order.Number }))
                .reduce(
                    (held, cell) => {
                        const shared = (index: number) => starts.has(index) && index >= cell.column && index < cell.column + cell.columns;
                        const spanned = held.filter((_, index) => shared(index));
                        const total = Number.sumAll(spanned);
                        return held.map((width, index) => (shared(index) ? width + Math.max(0, cell.width - total) * (total > 0 ? width / total : 1 / spanned.length) : width));
                    },
                    globalThis.Array.from({ length: largest(cells.map(({ column, columns }) => column + columns)) }, (_, index) => largest(cells.filter(({ column, columns }) => columns === 1 && column === index).map(Struct.get('width')))),
                );
            const enclosed = (nested: (typeof cells)[number], around: (typeof cells)[number]) => nested.line >= around.line && nested.line + nested.lines <= around.line + around.lines;
            const measured = grid.map((placed) => ({ baseline: largest(placed.map(Struct.get('ascent'))), descent: largest(placed.filter(({ lines }) => lines === 1).map(Struct.get('descent'))), spanning: placed.some(({ lines }) => lines > 1) }));
            const heights = cells
                .filter(({ lines }) => lines > 1)
                .toSorted(
                    Order.make((self, that) =>
                        Match.value({ same: self.line === that.line && self.lines === that.lines, inside: enclosed(self, that), outside: enclosed(that, self) }).pipe(
                            Match.when({ same: true }, () => Order.Number(that.ascent + that.descent, self.ascent + self.descent)),
                            Match.when({ inside: true }, () => -1 as const),
                            Match.when({ outside: true }, () => 1 as const),
                            Match.orElse(() => Order.Number(self.line, that.line)),
                        ),
                    ),
                )
                .reduce(
                    (held, cell) => {
                        const indices = Array.range(cell.line, cell.line + cell.lines - 1);
                        const weights = new Map(
                            Option.firstSomeOf([
                                Option.liftPredicate(
                                    indices.filter((index) => index !== cell.line && Array.getUnsafe(measured, index).spanning).map((index) => [index, 1] as const),
                                    Array.isArrayNonEmpty,
                                ),
                                Option.liftPredicate(
                                    indices.map((index) => [index, Array.getUnsafe(held, index)] as const).filter(([, height]) => height > 0),
                                    Array.isArrayNonEmpty,
                                ),
                            ]).pipe(Option.getOrElse(() => [[Array.lastNonEmpty(indices), 1] as const])),
                        );
                        const excess = Math.max(0, cell.ascent + cell.descent - Number.sumAll(indices.map((index) => Array.getUnsafe(held, index))));
                        return held.map((height, index) => height + (excess * (weights.get(index) ?? 0)) / Number.sumAll(weights.values()));
                    },
                    measured.map(({ baseline, descent }) => baseline + descent),
                );
            const [height, tops] = Array.mapAccum(heights, 0, (top, size) => [top + size, top] as const);
            const [width, lefts] = Array.mapAccum(widths, 0, (left, size) => [left + size, left] as const);
            const ascent = height / 2 + read(scope, 'AXIS_HEIGHT');
            return assemble(
                scope,
                [
                    { laid: blank(width, ascent, height - ascent), x: 0, y: 0 },
                    ...cells.map((cell) => ({
                        laid: cell.content,
                        x: Array.getUnsafe(lefts, cell.column) + (Number.sumAll(widths.slice(cell.column, cell.column + cell.columns)) - cell.content.width) / 2,
                        y: ascent - Array.getUnsafe(tops, cell.line) - Array.getUnsafe(measured, cell.line).baseline,
                    })),
                ],
                { width },
            );
        },
    });

// --- [EXPORTS] -------------------------------------------------------------------------

export { Formula };
