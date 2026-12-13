import { Box } from '@rasm/vector/primitives/box';
import { Point } from '@rasm/vector/primitives/point';
import { Array, Data, Effect, Function, Match, Number, Option, Order, Predicate, Record, Result, Struct, UndefinedOr } from 'effect';
import { OperatorDictionary } from '#/composition/operator-dictionary';
import { Paragraph } from '#/composition/paragraph';
import { TypographyError } from '#/errors';
import type { MathTable } from '#/font/math';
import { ShapedText } from '#/shaping/shaped-text';
import { CharacterStyle } from '#/style/character';
import { TextDirection } from '#/text/direction';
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
type Operator = Entry & { readonly axis: Axis };
type Stretch = { readonly axis: 'vertical'; readonly ascent: number; readonly descent: number } | { readonly axis: 'horizontal'; readonly size: number };
type Scope = {
    readonly table: MathTable;
    readonly style: CharacterStyle;
    readonly direction: TextDirection;
    readonly size: number;
    readonly depth: number;
    readonly mathStyle: keyof typeof STYLES;
    readonly mathShift: keyof typeof STYLES;
    readonly form: Form;
    readonly stretch: Option.Option<Stretch>;
};
type Laid = Record<'width' | 'ascent' | 'descent' | 'italic' | 'accent', number> & { readonly operator: Option.Option<Operator>; readonly glyphs: readonly (Point & { readonly glyph: number; readonly size: number })[]; readonly rules: readonly Box[]; readonly missing: readonly string[] };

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
        left: (script: Laid, italic: number) => italic / 2 - script.accent,
    },
} as const;
const AXES = { horizontal: 'x', vertical: 'y' } as const satisfies Record<Axis, keyof Point>;

// --- [MODELS] --------------------------------------------------------------------------

const Element = Data.taggedEnum<Element>();
const Scriptlevel = Data.taggedEnum<Scriptlevel>();

class Formula extends Data.Class<Pick<Laid, 'width' | 'ascent' | 'descent' | 'glyphs' | 'rules'>> {
    static readonly Element = Element;
    static readonly Scriptlevel = Scriptlevel;
    static readonly of = Effect.fn('Formula.of')(function* (element: Element, table: MathTable, { style = CharacterStyle.make({}), display = 'inline' }: { readonly style?: CharacterStyle; readonly display?: 'block' | 'inline' } = {}) {
        const scope: Scope = { table, style, direction: Option.getOrElse(style.direction, () => 'LTR' as const), size: style.size, depth: 0, mathStyle: ({ block: 'normal', inline: 'compact' } as const)[display], mathShift: 'normal', form: 'infix', stretch: Option.none() };
        const inner = row(scope, [element]);
        const laid = Option.match(inner.operator, { onNone: () => inner, onSome: ({ lspace, rspace }) => assemble(scope, [{ laid: inner, x: lspace, y: 0 }], { width: lspace + inner.width + rspace }) });
        return yield* Array.match(Array.dedupe(laid.missing), {
            onEmpty: () => Effect.succeed(new Formula(Struct.pick(laid, ['width', 'ascent', 'descent', 'glyphs', 'rules']))),
            onNonEmpty: (characters) => TypographyError.of({ _tag: 'Unmapped', characters }, `formula in ${table.face.name()}`),
        });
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
const deeper = (scope: Scope, by: number, changes: Partial<Scope> = {}): Scope => {
    const { SCRIPT_PERCENT_SCALE_DOWN: script, SCRIPT_SCRIPT_PERCENT_SCALE_DOWN: scriptScript } = scope.table.constants;
    const scale = Match.type<number>().pipe(
        Match.when(1, () => script),
        Match.when(Number.isGreaterThanOrEqualTo(2), (depth) => scriptScript * 0.71 ** (depth - 2)),
        Match.orElse((depth) => 0.71 ** depth),
    );
    const depth = scope.depth + by;
    return { ...scope, form: 'infix', stretch: Option.none(), depth, size: scope.size * (scale(depth) / scale(scope.depth)), mathStyle: 'compact', ...changes };
};
const blank = (fields: Pick<Laid, 'width'> & Partial<Laid>): Laid => ({ ascent: 0, descent: 0, italic: 0, accent: fields.width / 2, operator: Option.none(), glyphs: [], rules: [], missing: [], ...fields });
const bar = (width: number, thickness: number) => blank({ width, ascent: thickness, rules: [Box.make({ x: 0, y: 0, width, height: thickness })] });
const lone = (glyphs: Laid['glyphs']) => Option.map(Option.liftPredicate(glyphs, Predicate.isTupleOf(1)), ([only]) => only.glyph);
const stretchable = (laid: Laid, axis: Axis) => Option.exists(laid.operator, (operator) => operator.stretchy && operator.axis === axis);
const centered = (laid: Laid, middle: number): Laid => {
    const by = (laid.ascent - laid.descent) / 2 - middle;
    return Struct.evolve(laid, { ascent: Number.subtract(by), descent: Number.sum(by), glyphs: Array.map((glyph) => ({ ...glyph, y: glyph.y - by })) });
};
const assemble = (scope: Scope, parts: readonly { readonly laid: Laid; readonly x: number; readonly y: number }[], fields: Parameters<typeof blank>[0]) => {
    const placed = parts.map((part) => ({ ...part, x: TextDirection.toVisual(scope.direction, part.x, fields.width - part.x - part.laid.width)[0] }));
    return blank({
        ascent: largest(placed.map(({ laid, y }) => y + laid.ascent)),
        descent: largest(placed.map(({ laid, y }) => laid.descent - y)),
        glyphs: placed.flatMap(({ laid, x, y }) => laid.glyphs.map((glyph) => ({ ...glyph, x: glyph.x + x, y: glyph.y + y }))),
        rules: placed.flatMap(({ laid, x, y }) => laid.rules.map((rule) => Box.make({ ...rule, x: rule.x + x, y: rule.y + y }))),
        missing: placed.flatMap(({ laid }) => laid.missing),
        ...fields,
    });
};
const token = (scope: Scope, text: string, transform = scope.style.transform) => {
    const mapped = TextTransform.of(text, [{ span: Span.of(text), style: { transform, language: scope.style.language } }]).text;
    const shaped = ShapedText.of(scope.table.face, ShapedText.Run.make({ text: mapped, direction: [...mapped].length === 1 ? Option.some(scope.direction) : Option.none() }), CharacterStyle.make({ ...scope.style, size: scope.size, direction: Option.none() }));
    const glyphs = shaped.placed(Point.zero).map(({ glyph, pen, xOffset, yOffset }) => ({ glyph, x: pen.x + xOffset, y: pen.y + yOffset, size: scope.size }));
    const ink = Option.getOrElse(shaped.extents(), () => Box.zero);
    return blank({
        width: shaped.advance(),
        ascent: ink.maxY,
        descent: -ink.minY,
        ...Option.match(lone(glyphs), { onNone: () => ({}), onSome: (glyph) => ({ italic: scope.table.italicCorrection(glyph) * scope.size, accent: scope.table.topAccent(glyph) * scope.size }) }),
        glyphs,
        missing: shaped.missing,
    });
};
const stretched = (scope: Scope, glyph: number, { axis, size }: { readonly axis: Axis; readonly size: number }) => {
    const { glyphs, advance, ascent, descent, italicCorrection } = scope.table.stretch(glyph, axis, size / scope.size);
    return blank({
        width: advance * scope.size,
        ascent: ascent * scope.size,
        descent: descent * scope.size,
        italic: italicCorrection * scope.size,
        glyphs: glyphs.map((part) => ({ glyph: part.glyph, size: scope.size, x: 0, y: 0, [AXES[axis]]: part.offset * scope.size })),
    });
};
const row = (scope: Scope, elements: readonly Element[]): Laid => {
    const solid = elements.flatMap((element, index) => (spaceLike(element) ? [] : [index]));
    const children = elements.map((element, index) => {
        const form = Match.value({ count: solid.length, first: index === solid[0], last: index === solid.at(-1) }).pipe(
            Match.when({ count: 1 }, () => scope.form),
            Match.when({ first: true }, () => 'prefix' as const),
            Match.when({ last: true }, () => 'postfix' as const),
            Match.orElse(() => 'infix' as const),
        );
        return (stretch: Option.Option<Stretch>) => lay(element, { ...scope, stretch, form });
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
    const operator = Option.flatMap(Option.liftPredicate(solid, Predicate.isTupleOf(1)), ([only]) => Array.getUnsafe(laids, only).operator);
    const [end, parts] = Array.mapAccum(laids, { offset: 0, italic: 0 }, (state, laid) => {
        const italic = Option.match(laid.operator, { onNone: () => laid.italic, onSome: () => 0 });
        const { lspace, rspace } = Option.getOrElse(Option.isNone(operator) ? laid.operator : Option.none(), () => ({ lspace: 0, rspace: 0 }));
        const x = state.offset + (italic === 0 ? state.italic : 0) + lspace;
        return [
            { offset: x + laid.width + rspace, italic },
            { laid, x, y: 0 },
        ] as const;
    });
    return assemble(scope, parts, { width: end.offset + end.italic, italic: end.italic, operator });
};
const attach = (scope: Scope, base: Laid, scripts: Record<'prescripts' | 'postscripts', readonly Scripts<Laid>[]>): Laid => {
    const italic = Option.exists(base.operator, Struct.get('largeop')) ? { sub: -base.italic, sup: 0 } : { sub: 0, sup: base.italic };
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
    const y = { sub: -largest(Array.filterMap(shifts, ({ sub }) => Result.fromOption(sub, Function.constVoid))), sup: largest(Array.filterMap(shifts, ({ sup }) => Result.fromOption(sup, Function.constVoid))) };
    const place = (pair: Scripts<Laid>, at: (laid: Laid, key: keyof Scripts<Laid>) => number) => Array.getSomes(Record.collect(pair, (key, script) => Option.map(script, (laid) => ({ laid, x: at(laid, key), y: y[key] }))));
    const [start, before] = Array.mapAccum(scripts.prescripts, 0, (offset, pair) => {
        const end = offset + space + largest(Array.getSomes(Record.values(pair)).map(Struct.get('width')));
        return [end, place(pair, (laid) => end - laid.width)] as const;
    });
    const [width, after] = Array.mapAccum(scripts.postscripts, start + base.width, (offset, pair) => {
        const placed = place(pair, (_, key) => offset + italic[key]);
        return [largest([offset, ...placed.map(({ laid, x }) => x + laid.width)]) + space, placed] as const;
    });
    return assemble(scope, [...before.flat(), { laid: base, x: start, y: 0 }, ...after.flat()], { width, operator: base.operator });
};
const scripted = (scope: Scope, base: Element, scripts: Record<'prescripts' | 'postscripts', readonly Scripts<Element>[]>) => {
    const inner = { sub: deeper(scope, 1, { form: 'postfix', mathShift: 'compact' }), sup: deeper(scope, 1, { form: 'postfix' }) };
    return attach(
        scope,
        lay(base, scope),
        Record.map(scripts, (pairs) => pairs.map((pair) => Record.map(pair, (script, key) => Option.map(script, (element) => lay(element, inner[key]))))),
    );
};
const limits = (scope: Scope, base: Element, scripts: Record<keyof typeof SIDES, Option.Option<{ readonly element: Element; readonly accent: boolean }>>): Laid => {
    const nucleus = (stretch: Option.Option<Stretch>) => lay(base, { ...scope, stretch, mathShift: Option.exists(scripts.over, Struct.get('accent')) ? 'compact' : scope.mathShift });
    const first = nucleus(scope.stretch);
    const loose = Record.map(
        scripts,
        Option.map(({ element, accent }) => {
            const again = (stretch: Option.Option<Stretch>) => lay(element, deeper(scope, 1, { form: 'postfix', stretch, ...(accent && { size: scope.size }) }));
            return { accent, again, laid: again(Option.none()) };
        }),
    );
    const candidates = [...(Option.isSome(scope.stretch) ? [] : [first]), ...Array.getSomes(Record.values(loose)).map(Struct.get('laid'))];
    const target = Option.some<Stretch>({ axis: 'horizontal', size: largest(candidates.flatMap((laid) => (stretchable(laid, 'horizontal') ? [] : [laid.width]))) });
    const body = Option.isNone(scope.stretch) && stretchable(first, 'horizontal') ? nucleus(target) : first;
    const italic = Option.exists(body.operator, Struct.get('largeop')) ? body.italic : 0;
    const kind = Option.flatMap(body.operator, limitKind);
    const placed = Array.prepend(
        Array.getSomes(
            Record.collect(loose, (key, script) =>
                Option.map(script, ({ accent, again, laid: settled }) => {
                    const side = SIDES[key];
                    const laid = stretchable(settled, 'horizontal') ? again(target) : settled;
                    const { shift, extra } = Option.match(kind, {
                        onNone: () => ({ shift: laid[side.inner] + (accent ? side.accent(scope, body) : read(scope, side.bar.gap)), extra: read(scope, side.bar.extra) }),
                        onSome: (limit) => ({ shift: Math.max(read(scope, side[limit].shift), read(scope, side[limit].gap) + laid[side.inner]), extra: 0 }),
                    });
                    return { laid: { ...laid, [side.edge]: laid[side.edge] + extra }, left: side.left(laid, italic), y: side.sign * (body[side.edge] + shift) };
                }),
            ),
        ),
        { laid: body, left: -body.width / 2, y: 0 },
    );
    const start = Array.min(Array.map(placed, Struct.get('left')), Order.Number);
    return Option.exists(first.operator, Struct.get('movablelimits')) && scope.mathStyle === 'compact'
        ? attach(scope, first, { prescripts: [], postscripts: [{ sub: Option.map(loose.under, Struct.get('laid')), sup: Option.map(loose.over, Struct.get('laid')) }] })
        : assemble(
              scope,
              placed.map(({ laid, left, y }) => ({ laid, x: left - start, y })),
              { width: largest(placed.map(({ laid, left }) => left + laid.width)) - start, operator: body.operator },
          );
};
const radical = (scope: Scope, base: Element, index: Option.Option<Element>): Laid => {
    const inner = deeper(scope, 0, { mathStyle: scope.mathStyle, mathShift: 'compact' });
    const body = lay(base, inner);
    const gap = read(scope, STYLES[scope.mathStyle].radicalGap);
    const rule = read(scope, 'RADICAL_RULE_THICKNESS');
    const extra = read(scope, 'RADICAL_EXTRA_ASCENDER');
    const sign = token(scope, '√');
    const surd = Option.match(lone(sign.glyphs), { onNone: () => sign, onSome: (glyph) => stretched(scope, glyph, { axis: 'vertical', size: rule + gap + body.ascent + body.descent }) });
    const ascent = body.ascent + gap + rule + extra;
    const root = assemble(
        scope,
        [
            { laid: surd, x: 0, y: ascent - extra - surd.ascent },
            { laid: body, x: surd.width, y: 0 },
            { laid: bar(body.width, rule), x: surd.width, y: ascent - extra - rule },
            { laid: blank({ width: 0, ascent }), x: 0, y: 0 },
        ],
        { width: surd.width + body.width },
    );
    return Option.match(index, {
        onNone: () => root,
        onSome: (element) => {
            const degree = lay(element, deeper(inner, 2));
            const before = Math.max(0, read(scope, 'RADICAL_KERN_BEFORE_DEGREE'));
            const after = Math.max(-degree.width, read(scope, 'RADICAL_KERN_AFTER_DEGREE'));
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
        Mn: ({ text }) => token(scope, text),
        Mtext: ({ text }) => token(scope, text),
        Mspace: ({ attributes: { width = 0, height = 0, depth = 0 } }) => blank({ width: Math.max(0, width) * scope.size, ascent: Math.max(0, height) * scope.size, descent: (Math.max(0, height + depth) - Math.max(0, height)) * scope.size }),
        Mrow: ({ children }) => row(scope, children),
        Mstyle: ({ children, attributes: { displaystyle = scope.mathStyle === 'normal', scriptlevel = Scriptlevel.Add({ by: 0 }) } }) =>
            row(deeper(scope, Scriptlevel.$match(scriptlevel, { Add: Struct.get('by'), Set: ({ level }) => level - scope.depth }), { ...Struct.pick(scope, ['form', 'stretch']), mathStyle: displaystyle ? 'normal' : 'compact' }), children),
        Mphantom: ({ children }) => ({ ...row(scope, children), glyphs: [], rules: [] }),
        Mpadded: ({ children, attributes: { width, height, depth, lspace = 0, voffset = 0 } }) => {
            const inner = row(scope, children);
            const requested = UndefinedOr.map((em: number) => Math.max(0, em * scope.size));
            return assemble(scope, [{ laid: inner, x: Math.max(0, lspace * scope.size), y: voffset * scope.size }], { width: requested(width) ?? inner.width, ascent: requested(height) ?? inner.ascent, descent: requested(depth) ?? inner.descent, operator: inner.operator });
        },
        Mo: ({ text, attributes: { form, minsize, maxsize = Infinity, ...stated } }) => {
            const content = text.length === 2 && OVERLAYS.has(text.charAt(1)) ? text.charAt(0) : text;
            const entry = Array.findFirst(UndefinedOr.match(form, { onUndefined: () => [scope.form, 'infix', 'postfix', 'prefix'] as const, onDefined: Array.of }), (key) => Option.fromUndefinedOr(OperatorDictionary.entries[content]?.[key]));
            const single = Predicate.isTupleOf(Array.fromIterable(text), 1);
            const operator: Operator = {
                ...Struct.evolve({ ...Option.getOrElse(entry, () => OperatorDictionary.fallback), ...stated }, { lspace: Number.multiply(scope.size), rspace: Number.multiply(scope.size) }),
                axis: single && OperatorDictionary.inline.has(text.codePointAt(0) ?? 0) ? 'horizontal' : 'vertical',
            };
            const plain = token(scope, text);
            const axisHeight = read(scope, 'AXIS_HEIGHT');
            const laid = (single ? lone(plain.glyphs) : Option.none()).pipe(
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
                                const { ascent, descent } = operator.symmetric ? { ascent: reach + axisHeight, descent: reach - axisHeight } : constraint;
                                const least = Math.max(0, UndefinedOr.map(minsize, Number.multiply(scope.size)) ?? plain.ascent + plain.descent);
                                const bounds = { minimum: least, maximum: Math.max(least, maxsize * scope.size) };
                                const [top, bottom] = Match.value(ascent + descent).pipe(
                                    Match.when(Number.isLessThanOrEqualTo(0), () => [least / 2 + axisHeight, least / 2 - axisHeight] as const),
                                    Match.when(Number.between(bounds), () => [ascent, descent] as const),
                                    Match.orElse((total) => {
                                        const size = Number.clamp(total, bounds);
                                        const upper = Math.max(0, ((ascent - axisHeight) * size) / total + axisHeight);
                                        return [upper, size - upper] as const;
                                    }),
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
            const inner = deeper(scope, { normal: 0, compact: 1 }[scope.mathStyle]);
            const top = lay(numerator, { ...inner, ...Struct.pick(scope, ['form', 'stretch']) });
            const bottom = lay(denominator, { ...inner, mathShift: 'compact' });
            const width = Math.max(top.width, bottom.width);
            const rule = Math.max(0, Option.match(thickness, { onNone: () => read(scope, 'FRACTION_RULE_THICKNESS'), onSome: Number.multiply(scope.size) }));
            const axisHeight = read(scope, 'AXIS_HEIGHT');
            const names = STYLES[scope.mathStyle];
            const lacking = Math.max(0, read(scope, names.stackGap) - (read(scope, names.bottom) - bottom.ascent + read(scope, names.top) - top.descent));
            const { up, down, bars } =
                rule > 0
                    ? {
                          up: Math.max(read(scope, names.numerator), axisHeight + rule / 2 + read(scope, names.numeratorGap) + top.descent),
                          down: Math.max(read(scope, names.denominator), rule / 2 + read(scope, names.denominatorGap) + bottom.ascent - axisHeight),
                          bars: [{ laid: bar(width, rule), x: 0, y: axisHeight - rule / 2 }],
                      }
                    : { up: read(scope, names.top) + lacking / 2, down: read(scope, names.bottom) + lacking / 2, bars: [] };
            return assemble(scope, [{ laid: top, x: (width - top.width) / 2, y: up }, { laid: bottom, x: (width - bottom.width) / 2, y: -down }, { laid: blank({ width: 0 }), x: 0, y: 0 }, ...bars], { width, operator: top.operator });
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
            const inner = deeper(scope, 0);
            const padding = { inline: 0.4 * scope.size, block: 0.5 * scope.table.face.aspect('ex-height') * scope.size };
            const [, grid] = Array.mapAccum(rows, Array.empty<{ readonly column: number; readonly columns: number; readonly until: number }>(), (held, cells, line) => {
                const spanning = held.filter(({ until }) => until > line).toSorted(Order.mapInput(Order.Number, Struct.get('column')));
                const [, placed] = Array.mapAccum(cells, 0, (cursor, { children, attributes: { columnspan = 1, rowspan = 1 } }) => {
                    const column = spanning.reduce((at, taken) => (taken.column <= at && at < taken.column + taken.columns ? taken.column + taken.columns : at), cursor);
                    const columns = Number.clamp(Math.trunc(columnspan), { minimum: 1, maximum: 1000 });
                    const content = row(inner, children);
                    const count = Math.trunc(rowspan);
                    const lines = Number.clamp(count === 0 ? rows.length : count, { minimum: 1, maximum: rows.length - line });
                    return [column + columns, { content, column, columns, line, lines, until: line + lines, width: content.width + 2 * padding.inline, ascent: content.ascent + padding.block, descent: content.descent + padding.block }] as const;
                });
                return [spanning.concat(placed), placed] as const;
            });
            const cells = grid.flat();
            const starts = Map.groupBy(cells, Struct.get('column'));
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
                    globalThis.Array.from({ length: largest(cells.map(({ column, columns }) => column + columns)) }, (_, index) => largest((starts.get(index) ?? []).flatMap(({ columns, width }) => (columns === 1 ? [width] : [])))),
                );
            const enclosed = (nested: (typeof cells)[number], around: (typeof cells)[number]) => nested.line >= around.line && nested.until <= around.until;
            const measured = grid.map((placed) => ({ baseline: largest(placed.map(Struct.get('ascent'))), descent: largest(placed.flatMap(({ lines, descent }) => (lines === 1 ? [descent] : []))), spanning: placed.some(({ lines }) => lines > 1) }));
            const heights = cells
                .filter(({ lines }) => lines > 1)
                .toSorted(Order.combineAll([Order.make((self, that) => Order.Boolean(enclosed(that, self), enclosed(self, that))), Order.mapInput(Order.Number, Struct.get('line')), Order.mapInput(Order.flip(Order.Number), ({ ascent, descent }) => ascent + descent)]))
                .reduce(
                    (held, cell) => {
                        const indices = Array.range(cell.line, cell.until - 1);
                        const weights = new Map(
                            Array.findFirst(
                                [
                                    indices.flatMap((index) => (index !== cell.line && Array.getUnsafe(measured, index).spanning ? [[index, 1] as const] : [])),
                                    indices.flatMap((index) => {
                                        const height = Array.getUnsafe(held, index);
                                        return height > 0 ? [[index, height] as const] : [];
                                    }),
                                ],
                                Array.isArrayNonEmpty,
                            ).pipe(Option.getOrElse(() => [[Array.lastNonEmpty(indices), 1] as const])),
                        );
                        const total = Number.sumAll(weights.values());
                        const excess = Math.max(0, cell.ascent + cell.descent - Number.sumAll(held.slice(cell.line, cell.until)));
                        return held.map((height, index) => height + (excess * (weights.get(index) ?? 0)) / total);
                    },
                    measured.map(({ baseline, descent }) => baseline + descent),
                );
            const [height, tops] = Array.mapAccum(heights, 0, (top, size) => [top + size, top] as const);
            const [width, lefts] = Array.mapAccum(widths, 0, (left, size) => [left + size, left] as const);
            const ascent = height / 2 + read(scope, 'AXIS_HEIGHT');
            return assemble(
                scope,
                [
                    { laid: blank({ width, ascent, descent: height - ascent }), x: 0, y: 0 },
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

const limitKind = Match.type<Operator>().pipe(
    Match.when({ largeop: true }, () => 'largeop' as const),
    Match.when({ stretchy: true, axis: 'horizontal' }, () => 'stretchy' as const),
    Match.option,
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { Formula };
