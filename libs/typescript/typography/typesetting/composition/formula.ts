import { Box } from '@rasm/vector/primitives/box';
import { Point } from '@rasm/vector/primitives/point';
import { Array, Effect, Match, Number, Option, Order, Predicate, Record, Struct } from 'effect';
import { Xml } from 'effect/encoding';
import { OperatorDictionary } from '#/composition/operator-dictionary';
import { Drawing } from '#/drawing';
import { TypesettingError } from '#/errors';
import type { FontFace } from '#/font/face';
import type { MathTable } from '#/font/math-table';
import { CharacterStyle } from '#/style/character';
import { TextDirection } from '#/text/direction';

// --- [VALUES] --------------------------------------------------------------------------

const OVERLAYS = new Set(['\u{338}', '\u{20D2}']);
const FORMS = ['prefix', 'infix', 'postfix'] as const;
const LENGTH = /^(?<amount>[+\-]?(?:\d+(?:\.\d*)?|\.\d+))(?<unit>em|ex|px|%)?$/v;
const TRUTHS = new Map([
    ['true', true],
    ['false', false],
]);
const LENGTHS = new Set(['width', 'height', 'depth', 'lspace', 'rspace', 'voffset', 'minsize', 'maxsize', 'linethickness']);
const PARTS = new Set(['mtr', 'mtd', 'mprescripts', 'none']);
const GROUPS = new Set(['mrow', 'mstyle', 'mphantom', 'mpadded', 'merror', 'math']);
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
        left: (script: MathBox, italic: number) => -(script.width + italic) / 2,
    },
    over: {
        sign: 1,
        edge: 'ascent',
        inner: 'descent',
        largeop: { shift: 'UPPER_LIMIT_BASELINE_RISE_MIN', gap: 'UPPER_LIMIT_GAP_MIN' },
        stretchy: { shift: 'STRETCH_STACK_TOP_SHIFT_UP', gap: 'STRETCH_STACK_GAP_BELOW_MIN' },
        bar: { gap: 'OVERBAR_VERTICAL_GAP', extra: 'OVERBAR_EXTRA_ASCENDER' },
        accent: (scope: Scope, base: MathBox) => Math.max(0, read(scope, 'ACCENT_BASE_HEIGHT') - base.ascent),
        left: (script: MathBox, italic: number) => italic / 2 - script.accent,
    },
} as const;

// --- [TYPES] ---------------------------------------------------------------------------

type Constant = keyof MathTable['constants'];
type Axis = Parameters<MathTable['stretch']>[1];
type Form = (typeof FORMS)[number];
type Scripts<A> = Record<'sub' | 'sup', Option.Option<A>>;
type Operator = typeof OperatorDictionary.fallback & { readonly axis: Axis };
type Stretch = { readonly axis: 'vertical'; readonly ascent: number; readonly descent: number } | { readonly axis: 'horizontal'; readonly size: number };
type Scope = { readonly table: MathTable; readonly style: CharacterStyle; readonly direction: TextDirection; readonly size: number; readonly depth: number; readonly mathStyle: keyof typeof STYLES; readonly mathShift: keyof typeof STYLES; readonly form: Form; readonly stretch: Option.Option<Stretch> };
type Symbol = Extract<Drawing['items'][number], { readonly _tag: 'Glyphs' }>;
type MathBox = Record<'width' | 'ascent' | 'descent' | 'italic' | 'accent', number> & { readonly operator: Option.Option<Operator>; readonly drawing: Drawing; readonly missing: readonly string[] };

// --- [OPERATIONS] ----------------------------------------------------------------------

const elementsOf = ({ children }: Xml.Element) => children.filter((child): child is Xml.Element => !Predicate.isString(child));
const nameOf = ({ name }: Xml.Element) => name.slice(name.indexOf(':') + 1);
const contentOf = (element: Xml.Element) =>
    Xml.text(element)
        .replaceAll(/[\t\n\r ]+/gv, ' ')
        .replaceAll(/^ | $/gv, '');
const spaceLike = (element: Xml.Element): boolean => ['mtext', 'mspace'].includes(nameOf(element)) || (GROUPS.has(nameOf(element)) && elementsOf(element).every(spaceLike));
const read = (scope: Scope, name: Constant) => scope.table.constants[name] * scope.size;
const measured = (scope: Scope, value: string | undefined, reference = 0): number | undefined => {
    const { amount, unit = '' } = LENGTH.exec(value?.trim() ?? '')?.groups ?? {};
    const units: Record<string, number | undefined> = { em: scope.size, ex: scope.table.font.face.aspect('ex-height') * scope.size, px: 1, '%': reference / 100, '': globalThis.Number(amount) === 0 ? 0 : undefined };
    const factor = units[unit];
    return amount === undefined || factor === undefined ? undefined : globalThis.Number(amount) * factor;
};
const largest = (values: readonly number[]) => Array.match(values, { onEmpty: () => 0, onNonEmpty: Array.max(Order.Number) });
const deeper = (scope: Scope, by: number, changes: Partial<Scope> = {}): Scope => {
    const { SCRIPT_PERCENT_SCALE_DOWN: script, SCRIPT_SCRIPT_PERCENT_SCALE_DOWN: scriptScript } = scope.table.constants;
    const scale = (depth: number) => [1, script, scriptScript][depth] ?? (depth < 0 ? 0.71 ** depth : scriptScript * 0.71 ** (depth - 2));
    const depth = scope.depth + by;
    return { ...scope, form: 'infix', stretch: Option.none(), depth, size: scope.size * (scale(depth) / scale(scope.depth)), mathStyle: 'compact', ...changes };
};
const blank = (fields: Pick<MathBox, 'width'> & Partial<MathBox>): MathBox => ({ ascent: 0, descent: 0, italic: 0, accent: fields.width / 2, operator: Option.none(), drawing: Drawing.empty, missing: [], ...fields });
const bar = (width: number, thickness: number) => blank({ width, ascent: thickness, drawing: new Drawing({ items: [Drawing.Item.Rule({ box: Box.make({ x: 0, y: 0, width, height: thickness }) })] }) });
const stretchable = (box: MathBox, axis: Axis) => Option.exists(box.operator, (operator) => operator.stretchy && operator.axis === axis);
const centered = (box: MathBox, middle: number): MathBox => {
    const by = (box.ascent - box.descent) / 2 - middle;
    return Struct.evolve(box, { ascent: Number.subtract(by), descent: Number.sum(by), drawing: (drawing) => drawing.place(Point.of(0, -by)) });
};
const assemble = (scope: Scope, parts: readonly { readonly box: MathBox; readonly x: number; readonly y: number }[], fields: Parameters<typeof blank>[0]) => {
    const positions = parts.map((part) => ({ ...part, x: TextDirection.toVisual(scope.direction, part.x, fields.width - part.x - part.box.width)[0] }));
    return blank({ ascent: largest(positions.map(({ box, y }) => y + box.ascent)), descent: largest(positions.map(({ box, y }) => box.descent - y)), drawing: Drawing.concat(...positions.map(({ box, x, y }) => box.drawing.place(Point.of(x, y)))), missing: positions.flatMap(({ box }) => box.missing), ...fields });
};
const token = (scope: Scope, text: string, transform = scope.style.transform) => {
    const font = scope.table.font.restyle(CharacterStyle.make({ ...scope.style, transform, size: scope.size, direction: Option.none() }));
    const shaped = font.shape(text, [...text].length === 1 ? { direction: scope.direction } : {});
    const ink = Option.getOrElse(shaped.extents(), () => Box.zero);
    const attached = Option.map(Option.liftPredicate(shaped.glyphs, Predicate.isTupleOf(1)), ([{ glyph }]) => ({ italic: scope.table.italicCorrection(glyph) * scope.size, accent: scope.table.topAccent(glyph) * scope.size }));
    return blank({ width: shaped.advance(), ascent: ink.maxY, descent: -ink.minY, ...Option.getOrUndefined(attached), drawing: shaped.drawing, missing: shaped.missing() });
};
const symbolOf = ({ drawing: { items } }: MathBox) => Option.flatMap(Option.liftPredicate(items.filter(Drawing.Item.$is('Glyphs')), Predicate.isTupleOf(1)), ([symbol]) => (symbol.glyphs.length === 1 ? Option.some(symbol) : Option.none()));
const stretched = (scope: Scope, symbol: Symbol, { axis, size }: { readonly axis: Axis; readonly size: number }) => {
    const { glyphs, advance, ascent, descent, italicCorrection } = scope.table.stretch(symbol.glyphs[0]?.glyph ?? 0, axis, size / scope.size);
    const parts = glyphs.map((part) => ({ glyph: part.glyph, cluster: 0, scale: Point.of(scope.size, scope.size), ...{ horizontal: Point.of(part.offset * scope.size, 0), vertical: Point.of(0, part.offset * scope.size) }[axis] }));
    return blank({ width: advance * scope.size, ascent: ascent * scope.size, descent: descent * scope.size, italic: italicCorrection * scope.size, drawing: new Drawing({ items: [{ ...symbol, glyphs: parts }] }) });
};
const row = (scope: Scope, elements: readonly Xml.Element[]): MathBox => {
    const solid = elements.flatMap((element, index) => (spaceLike(element) ? [] : [index]));
    const children = elements.map((element, index) => {
        const position = { [solid.at(-1) ?? -1]: 'postfix', [solid[0] ?? -1]: 'prefix' } as const;
        const form: Form = solid.length === 1 ? scope.form : (position[index] ?? 'infix');
        return (stretch: Option.Option<Stretch>) => layout(element, { ...scope, stretch, form });
    });
    const loose = children.map((child) => child(Option.none()));
    const target = Option.orElse(scope.stretch, () => {
        const rigid = loose.filter((box) => !stretchable(box, 'vertical'));
        const measuring = rigid.length > 0 ? rigid : children.map((child) => child(Option.some({ axis: 'vertical', ascent: 0, descent: 0 })));
        return Option.some<Stretch>({ axis: 'vertical', ascent: largest(measuring.map(Struct.get('ascent'))), descent: largest(measuring.map(Struct.get('descent'))) });
    });
    const boxes = Array.zipWith(loose, children, (box, child) => ((Option.isSome(scope.stretch) ? Option.isSome(box.operator) : stretchable(box, 'vertical')) ? child(target) : box));
    const operator = Option.flatMap(Option.liftPredicate(solid, Predicate.isTupleOf(1)), ([only]) => Array.getUnsafe(boxes, only).operator);
    const [end, parts] = Array.mapAccum(boxes, { offset: 0, italic: 0 }, (state, box) => {
        const italic = Option.isSome(box.operator) ? 0 : box.italic;
        const { lspace, rspace } = Option.getOrElse(Option.isNone(operator) ? box.operator : Option.none(), () => ({ lspace: 0, rspace: 0 }));
        const x = state.offset + (italic === 0 ? state.italic : 0) + lspace;
        return [
            { offset: x + box.width + rspace, italic },
            { box, x, y: 0 },
        ] as const;
    });
    return assemble(scope, parts, { width: end.offset + end.italic, italic: end.italic, operator });
};
const attach = (scope: Scope, base: MathBox, scripts: Record<'prescripts' | 'postscripts', readonly Scripts<MathBox>[]>): MathBox => {
    const italic = Option.exists(base.operator, Struct.get('largeop')) ? { sub: -base.italic, sup: 0 } : { sub: 0, sup: base.italic };
    const space = read(scope, 'SPACE_AFTER_SCRIPT');
    const shifts = [...scripts.prescripts, ...scripts.postscripts].map(({ sub, sup }) => {
        const low = Option.map(sub, (box) => ({ box, shift: Math.max(read(scope, 'SUBSCRIPT_SHIFT_DOWN'), box.ascent - read(scope, 'SUBSCRIPT_TOP_MAX'), read(scope, 'SUBSCRIPT_BASELINE_DROP_MIN') + base.descent) }));
        const high = Option.map(sup, (box) => ({ box, shift: Math.max(read(scope, STYLES[scope.mathShift].superscript), read(scope, 'SUPERSCRIPT_BOTTOM_MIN') + box.descent, base.ascent - read(scope, 'SUPERSCRIPT_BASELINE_DROP_MAX')) }));
        return Option.match(Option.all([low, high]), {
            onNone: () => ({ sub: Option.map(low, Struct.get('shift')), sup: Option.map(high, Struct.get('shift')) }),
            onSome: ([subscript, superscript]) => {
                const shortfall = Math.max(0, read(scope, 'SUB_SUPERSCRIPT_GAP_MIN') - (subscript.shift - subscript.box.ascent + superscript.shift - superscript.box.descent));
                const raise = Number.clamp(read(scope, 'SUPERSCRIPT_BOTTOM_MAX_WITH_SUBSCRIPT') - (superscript.shift - superscript.box.descent), { minimum: 0, maximum: shortfall });
                return { sub: Option.some(subscript.shift + shortfall - raise), sup: Option.some(superscript.shift + raise) };
            },
        });
    });
    const y = { sub: -largest(Array.getSomes(shifts.map(Struct.get('sub')))), sup: largest(Array.getSomes(shifts.map(Struct.get('sup')))) };
    const place = (pair: Scripts<MathBox>, xOf: (box: MathBox, key: keyof Scripts<MathBox>) => number) => Array.getSomes(Record.collect(pair, (key, script) => Option.map(script, (box) => ({ box, x: xOf(box, key), y: y[key] }))));
    const [start, before] = Array.mapAccum(scripts.prescripts, 0, (offset, pair) => {
        const end = offset + space + largest(Array.getSomes(Record.values(pair)).map(Struct.get('width')));
        return [end, place(pair, (box) => end - box.width)] as const;
    });
    const [width, after] = Array.mapAccum(scripts.postscripts, start + base.width, (offset, pair) => {
        const parts = place(pair, (_, key) => offset + italic[key]);
        return [largest([offset, ...parts.map(({ box, x }) => x + box.width)]) + space, parts] as const;
    });
    return assemble(scope, [...before.flat(), { box: base, x: start, y: 0 }, ...after.flat()], { width, operator: base.operator });
};
const scripted = (scope: Scope, base: Xml.Element | undefined, scripts: Record<'prescripts' | 'postscripts', readonly Scripts<Xml.Element>[]>) => {
    const inner = { sub: deeper(scope, 1, { form: 'postfix', mathShift: 'compact' }), sup: deeper(scope, 1, { form: 'postfix' }) };
    return attach(
        scope,
        layout(base, scope),
        Record.map(scripts, (pairs) => pairs.map((pair) => Record.map(pair, (script, key) => Option.map(script, (element) => layout(element, inner[key]))))),
    );
};
const limits = (scope: Scope, { attributes }: Xml.Element, base: Xml.Element | undefined, scripts: Record<keyof typeof SIDES, Xml.Element | undefined>): MathBox => {
    const accents = { under: TRUTHS.get(attributes['accentunder'] ?? '') === true, over: TRUTHS.get(attributes['accent'] ?? '') === true };
    const nucleus = (stretch: Option.Option<Stretch>) => layout(base, { ...scope, stretch, mathShift: scripts.over !== undefined && accents.over ? 'compact' : scope.mathShift });
    const first = nucleus(scope.stretch);
    const loose = Record.map(scripts, (element, key) =>
        Option.map(Option.fromUndefinedOr(element), (script) => {
            const again = (stretch: Option.Option<Stretch>) => layout(script, deeper(scope, 1, { form: 'postfix', stretch, ...(accents[key] && { size: scope.size }) }));
            return { again, box: again(Option.none()) };
        }),
    );
    const rigid = [...(Option.isSome(scope.stretch) ? [] : [first]), ...Array.getSomes(Record.values(loose)).map(Struct.get('box'))].filter((box) => !stretchable(box, 'horizontal'));
    const target = Option.some<Stretch>({ axis: 'horizontal', size: largest(rigid.map(Struct.get('width'))) });
    const body = Option.isNone(scope.stretch) && stretchable(first, 'horizontal') ? nucleus(target) : first;
    const large = Option.exists(body.operator, Struct.get('largeop'));
    const limit = large ? 'largeop' : 'stretchy';
    const bounded = large || stretchable(body, 'horizontal');
    const parts = Array.prepend(
        Array.getSomes(
            Record.collect(loose, (key, script) =>
                Option.map(script, ({ again, box: initialBox }) => {
                    const side = SIDES[key];
                    const box = stretchable(initialBox, 'horizontal') ? again(target) : initialBox;
                    const { shift, extra } = bounded ? { shift: Math.max(read(scope, side[limit].shift), read(scope, side[limit].gap) + box[side.inner]), extra: 0 } : { shift: box[side.inner] + (accents[key] ? side.accent(scope, body) : read(scope, side.bar.gap)), extra: read(scope, side.bar.extra) };
                    return { box: { ...box, [side.edge]: box[side.edge] + extra }, left: side.left(box, large ? body.italic : 0), y: side.sign * (body[side.edge] + shift) };
                }),
            ),
        ),
        { box: body, left: -body.width / 2, y: 0 },
    );
    const start = Number.ReducerMin.combineAll(parts.map(Struct.get('left')));
    return Option.exists(first.operator, Struct.get('movablelimits')) && scope.mathStyle === 'compact'
        ? attach(scope, first, { prescripts: [], postscripts: [{ sub: Option.map(loose.under, Struct.get('box')), sup: Option.map(loose.over, Struct.get('box')) }] })
        : assemble(
              scope,
              parts.map(({ box, left, y }) => ({ box, x: left - start, y })),
              { width: largest(parts.map(({ box, left }) => left + box.width)) - start, operator: body.operator },
          );
};
const radical = (scope: Scope, base: readonly Xml.Element[], index?: Xml.Element): MathBox => {
    const inner = deeper(scope, 0, { mathStyle: scope.mathStyle, mathShift: 'compact' });
    const body = row(inner, base);
    const gap = read(scope, STYLES[scope.mathStyle].radicalGap);
    const rule = read(scope, 'RADICAL_RULE_THICKNESS');
    const extra = read(scope, 'RADICAL_EXTRA_ASCENDER');
    const sign = token(scope, '√');
    const surd = Option.match(symbolOf(sign), { onNone: () => sign, onSome: (symbol) => stretched(scope, symbol, { axis: 'vertical', size: rule + gap + body.ascent + body.descent }) });
    const ascent = body.ascent + gap + rule + extra;
    const root = assemble(
        scope,
        [
            { box: surd, x: 0, y: ascent - extra - surd.ascent },
            { box: body, x: surd.width, y: 0 },
            { box: bar(body.width, rule), x: surd.width, y: ascent - extra - rule },
            { box: blank({ width: 0, ascent }), x: 0, y: 0 },
        ],
        { width: surd.width + body.width },
    );
    const indexed = (element: Xml.Element) => {
        const degree = layout(element, deeper(inner, 2));
        const before = Math.max(0, read(scope, 'RADICAL_KERN_BEFORE_DEGREE'));
        const x = before + degree.width + Math.max(-degree.width, read(scope, 'RADICAL_KERN_AFTER_DEGREE'));
        const raise = scope.table.constants.RADICAL_DEGREE_BOTTOM_RAISE_PERCENT * (root.ascent + root.descent);
        return assemble(
            scope,
            [
                { box: degree, x: before, y: raise - root.descent + degree.descent },
                { box: root, x, y: 0 },
            ],
            { width: x + root.width },
        );
    };
    return index === undefined ? root : indexed(index);
};
const operate = (scope: Scope, symbol: Symbol, operator: Operator, plain: MathBox, bounds: { readonly minimum: number; readonly maximum: number }): MathBox => {
    const axisHeight = read(scope, 'AXIS_HEIGHT');
    const constraint = scope.stretch.pipe(
        Option.filter(({ axis }) => operator.stretchy && axis === operator.axis),
        Option.getOrUndefined,
    );
    const sized = (extent: { readonly ascent: number; readonly descent: number }) => {
        const reach = Math.max(extent.ascent - axisHeight, extent.descent + axisHeight);
        const { ascent, descent } = operator.symmetric ? { ascent: reach + axisHeight, descent: reach - axisHeight } : extent;
        const total = ascent + descent;
        const size = Number.clamp(total, bounds);
        const upper = total > 0 ? Math.max(0, ((ascent - axisHeight) * size) / total + axisHeight) : bounds.minimum / 2 + axisHeight;
        const top = total > 0 && size === total ? ascent : upper;
        return centered(stretched(scope, symbol, { axis: 'vertical', size }), (2 * top - size) / 2);
    };
    const displayed = () => {
        const large = stretched(scope, symbol, { axis: 'vertical', size: read(scope, 'DISPLAY_OPERATOR_MIN_HEIGHT') });
        return operator.symmetric ? centered(large, axisHeight) : large;
    };
    const unstretched = !operator.stretchy && operator.largeop && scope.mathStyle === 'normal' ? displayed() : plain;
    return Match.value(constraint).pipe(
        Match.when({ axis: 'horizontal' }, (stretch) => stretched(scope, symbol, stretch)),
        Match.when({ axis: 'vertical' }, sized),
        Match.orElse(() => unstretched),
    );
};
const table = (scope: Scope, rows: readonly (readonly Xml.Element[])[]): MathBox => {
    const inner = deeper(scope, 0);
    const padding = { inline: 0.4 * scope.size, block: 0.5 * scope.table.font.face.aspect('ex-height') * scope.size };
    const [, grid] = Array.mapAccum(rows, Array.empty<{ readonly column: number; readonly columns: number; readonly until: number }>(), (openCells, cells, line) => {
        const spanning = openCells.filter(({ until }) => until > line).toSorted(Order.mapInput(Order.Number, Struct.get('column')));
        const [, rowCells] = Array.mapAccum(cells, 0, (cursor, cell) => {
            const column = spanning.reduce((index, spanningCell) => (spanningCell.column <= index && index < spanningCell.column + spanningCell.columns ? spanningCell.column + spanningCell.columns : index), cursor);
            const columns = Number.clamp(spanOf(cell, 'columnspan'), { minimum: 1, maximum: 1000 });
            const content = row(inner, elementsOf(cell));
            const count = spanOf(cell, 'rowspan');
            const lines = Number.clamp(count === 0 ? rows.length : count, { minimum: 1, maximum: rows.length - line });
            return [column + columns, { content, column, columns, line, lines, until: line + lines, width: content.width + 2 * padding.inline, ascent: content.ascent + padding.block, descent: content.descent + padding.block }] as const;
        });
        return [spanning.concat(rowCells), rowCells] as const;
    });
    const cells = grid.flat();
    const starts = Map.groupBy(cells, Struct.get('column'));
    const widths = cells
        .filter(({ columns }) => columns > 1)
        .toSorted(Order.Struct({ columns: Order.Number, column: Order.Number }))
        .reduce(
            (columnWidths, cell) => {
                const shared = (index: number) => starts.has(index) && index >= cell.column && index < cell.column + cell.columns;
                const spanned = columnWidths.filter((_, index) => shared(index));
                const total = Number.sumAll(spanned);
                return columnWidths.map((width, index) => (shared(index) ? width + Math.max(0, cell.width - total) * (total > 0 ? width / total : 1 / spanned.length) : width));
            },
            globalThis.Array.from({ length: largest(cells.map(({ column, columns }) => column + columns)) }, (_, index) => largest((starts.get(index) ?? []).flatMap(({ columns, width }) => (columns === 1 ? [width] : [])))),
        );
    const enclosed = (nested: (typeof cells)[number], outer: (typeof cells)[number]) => nested.line >= outer.line && nested.until <= outer.until;
    const tracks = grid.map((rowCells) => ({ baseline: largest(rowCells.map(Struct.get('ascent'))), descent: largest(rowCells.flatMap(({ lines, descent }) => (lines === 1 ? [descent] : []))), spanning: rowCells.some(({ lines }) => lines > 1) }));
    const heights = cells
        .filter(({ lines }) => lines > 1)
        .toSorted(Order.combineAll([Order.make((self, that) => Order.Boolean(enclosed(that, self), enclosed(self, that))), Order.mapInput(Order.Number, Struct.get('line')), Order.mapInput(Order.flip(Order.Number), ({ ascent, descent }) => ascent + descent)]))
        .reduce(
            (rowHeights, cell) => {
                const indices = Array.range(cell.line, cell.until - 1);
                const weights = new Map(
                    Array.findFirst(
                        [
                            indices.flatMap((index) => (index !== cell.line && Array.getUnsafe(tracks, index).spanning ? [[index, 1] as const] : [])),
                            indices.flatMap((index) => {
                                const height = Array.getUnsafe(rowHeights, index);
                                return height > 0 ? [[index, height] as const] : [];
                            }),
                        ],
                        Array.isArrayNonEmpty,
                    ).pipe(Option.getOrElse(() => [[Array.lastNonEmpty(indices), 1] as const])),
                );
                const total = Number.sumAll(weights.values());
                const excess = Math.max(0, cell.ascent + cell.descent - Number.sumAll(rowHeights.slice(cell.line, cell.until)));
                return rowHeights.map((height, index) => height + (excess * (weights.get(index) ?? 0)) / total);
            },
            tracks.map(({ baseline, descent }) => baseline + descent),
        );
    const [height, tops] = Array.mapAccum(heights, 0, (top, size) => [top + size, top] as const);
    const [width, lefts] = Array.mapAccum(widths, 0, (left, size) => [left + size, left] as const);
    const ascent = height / 2 + read(scope, 'AXIS_HEIGHT');
    return assemble(
        scope,
        [
            { box: blank({ width, ascent, descent: height - ascent }), x: 0, y: 0 },
            ...cells.map((cell) => ({ box: cell.content, x: Array.getUnsafe(lefts, cell.column) + (Number.sumAll(widths.slice(cell.column, cell.column + cell.columns)) - cell.content.width) / 2, y: ascent - Array.getUnsafe(tops, cell.line) - Array.getUnsafe(tracks, cell.line).baseline })),
        ],
        { width },
    );
};
const spanOf = ({ attributes }: Xml.Element, name: 'columnspan' | 'rowspan') => Math.trunc(globalThis.Number(attributes[name] ?? 1)) || (name === 'rowspan' && attributes[name]?.trim() === '0' ? 0 : 1);
const ARITIES = new Map([...['mfrac', 'mroot', 'msub', 'msup', 'munder', 'mover'].map((name) => [name, 2] as const), ['msubsup', 3], ['munderover', 3]]);
const LAYOUTS: Record.ReadonlyRecord<string, (scope: Scope, element: Xml.Element, children: readonly Xml.Element[]) => MathBox> = {
    mi: (scope, element) => token(scope, contentOf(element), { case: element.attributes['mathvariant'] === 'normal' ? 'none' : 'math-auto', fullWidth: false, fullSizeKana: false }),
    mn: (scope, element) => token(scope, contentOf(element)),
    mtext: (scope, element) => token(scope, contentOf(element)),
    ms: (scope, element) => token(scope, contentOf(element)),
    mspace: (scope, { attributes: { width, height, depth } }) => {
        const [spaceWidth = 0, above = 0, below = 0] = [width, height, depth].map((value) => measured(scope, value));
        return blank({ width: Math.max(0, spaceWidth), ascent: Math.max(0, above), descent: Math.max(0, above + below) - Math.max(0, above) });
    },
    mo: (scope, element) => {
        const { attributes } = element;
        const text = contentOf(element);
        const characters = [...text];
        const content = characters.length === 2 && OVERLAYS.has(characters[1] ?? '') ? (characters[0] ?? '') : text;
        const forms = FORMS.filter((form) => form === attributes['form']);
        const entries = OperatorDictionary.entries[content];
        const entry = (forms.length > 0 ? forms : ([scope.form, 'infix', 'postfix', 'prefix'] as const)).flatMap((form) => Array.fromNullishOr(entries?.[form]))[0] ?? OperatorDictionary.fallback;
        const operator: Operator = {
            ...Record.map(Struct.omit(entry, ['lspace', 'rspace']), (value, property) => TRUTHS.get(attributes[property] ?? '') ?? value),
            lspace: measured(scope, attributes['lspace']) ?? entry.lspace * scope.size,
            rspace: measured(scope, attributes['rspace']) ?? entry.rspace * scope.size,
            axis: characters.length === 1 && OperatorDictionary.inline.has(text.codePointAt(0) ?? 0) ? 'horizontal' : 'vertical',
        };
        const plain = token(scope, text);
        const natural = plain.ascent + plain.descent;
        const minimum = Math.max(0, measured(scope, attributes['minsize'], natural) ?? natural);
        const bounds = { minimum, maximum: Math.max(minimum, measured(scope, attributes['maxsize'], natural) ?? Infinity) };
        const box = Option.match(characters.length === 1 ? symbolOf(plain) : Option.none(), { onNone: () => plain, onSome: (symbol) => operate(scope, symbol, operator, plain, bounds) });
        return { ...box, operator: Option.some(operator) };
    },
    mphantom: (scope, _, children) => ({ ...row(scope, children), drawing: Drawing.empty }),
    mpadded: (scope, { attributes: { width, height, depth, lspace, voffset } }, children) => {
        const inner = row(scope, children);
        const size = (value: string | undefined, natural: number) => Math.max(0, measured(scope, value, natural) ?? natural);
        return assemble(scope, [{ box: inner, x: Math.max(0, measured(scope, lspace) ?? 0), y: measured(scope, voffset) ?? 0 }], { width: size(width, inner.width), ascent: size(height, inner.ascent), descent: size(depth, inner.descent), operator: inner.operator });
    },
    semantics: (scope, _, [first]) => layout(first, scope),
    maction: (scope, _, [first]) => layout(first, scope),
    mfrac: (scope, { attributes: { linethickness } }, [numerator, denominator]) => {
        const inner = deeper(scope, { normal: 0, compact: 1 }[scope.mathStyle]);
        const top = layout(numerator, { ...inner, ...Struct.pick(scope, ['form', 'stretch']) });
        const bottom = layout(denominator, { ...inner, mathShift: 'compact' });
        const width = Math.max(top.width, bottom.width);
        const thickness = read(scope, 'FRACTION_RULE_THICKNESS');
        const rule = Math.max(0, measured(scope, linethickness, thickness) ?? thickness);
        const axisHeight = read(scope, 'AXIS_HEIGHT');
        const names = STYLES[scope.mathStyle];
        const shortfall = Math.max(0, read(scope, names.stackGap) - (read(scope, names.bottom) - bottom.ascent + read(scope, names.top) - top.descent));
        const { up, down, bars } =
            rule > 0
                ? {
                      up: Math.max(read(scope, names.numerator), axisHeight + rule / 2 + read(scope, names.numeratorGap) + top.descent),
                      down: Math.max(read(scope, names.denominator), rule / 2 + read(scope, names.denominatorGap) + bottom.ascent - axisHeight),
                      bars: [{ box: bar(width, rule), x: 0, y: axisHeight - rule / 2 }],
                  }
                : { up: read(scope, names.top) + shortfall / 2, down: read(scope, names.bottom) + shortfall / 2, bars: [] };
        return assemble(scope, [{ box: top, x: (width - top.width) / 2, y: up }, { box: bottom, x: (width - bottom.width) / 2, y: -down }, { box: blank({ width: 0 }), x: 0, y: 0 }, ...bars], { width, operator: top.operator });
    },
    msqrt: (scope, _, children) => radical(scope, children),
    mroot: (scope, _, [base, index]) => radical(scope, Array.fromNullishOr(base), index),
    msub: (scope, _, [base, sub]) => scripted(scope, base, { prescripts: [], postscripts: [{ sub: Option.fromUndefinedOr(sub), sup: Option.none() }] }),
    msup: (scope, _, [base, sup]) => scripted(scope, base, { prescripts: [], postscripts: [{ sub: Option.none(), sup: Option.fromUndefinedOr(sup) }] }),
    msubsup: (scope, _, [base, sub, sup]) => scripted(scope, base, { prescripts: [], postscripts: [{ sub: Option.fromUndefinedOr(sub), sup: Option.fromUndefinedOr(sup) }] }),
    mmultiscripts: (scope, _, [base, ...scripts]) => {
        const separator = scripts.findIndex((script) => nameOf(script) === 'mprescripts');
        const pairs = (elements: readonly Xml.Element[]) => Array.chunksOf(elements, 2).map(([sub, sup]): Scripts<Xml.Element> => ({ sub: Option.some(sub), sup: Option.fromUndefinedOr(sup) }));
        const split = separator === -1 ? scripts.length : separator;
        return scripted(scope, base, { postscripts: pairs(scripts.slice(0, split)), prescripts: pairs(scripts.slice(split + 1)) });
    },
    munder: (scope, element, [base, under]) => limits(scope, element, base, { under, over: undefined }),
    mover: (scope, element, [base, over]) => limits(scope, element, base, { under: undefined, over }),
    munderover: (scope, element, [base, under, over]) => limits(scope, element, base, { under, over }),
    mtable: (scope, _, children) => table(scope, children.map(elementsOf)),
};
const styled = (scope: Scope, { displaystyle, scriptlevel }: Xml.Element['attributes']): Scope => {
    const { sign, level } = /^(?<sign>[+\-]?)(?<level>\d+)$/v.exec(scriptlevel?.trim() ?? '')?.groups ?? { sign: '+', level: '0' };
    const by = globalThis.Number(`${sign}${level}`) - (sign === '' ? scope.depth : 0);
    const normal = TRUTHS.get(displaystyle ?? '') ?? scope.mathStyle === 'normal';
    return displaystyle === undefined && scriptlevel === undefined ? scope : deeper(scope, by, { ...Struct.pick(scope, ['form', 'stretch']), mathStyle: normal ? 'normal' : 'compact' });
};
const layout = (element: Xml.Element | undefined, scope: Scope): MathBox => {
    const children = element === undefined ? [] : elementsOf(element);
    const name = element === undefined ? '' : nameOf(element);
    const elementScope = styled(scope, element?.attributes ?? {});
    const algorithm = children.length === (ARITIES.get(name) ?? children.length) ? LAYOUTS[name] : undefined;
    return element === undefined || algorithm === undefined ? row(elementScope, children) : algorithm(elementScope, element, children);
};

const unknownIn = (element: Xml.Element): readonly string[] => {
    const name = nameOf(element);
    const children = elementsOf(element);
    const invalidLengths = Struct.keys(element.attributes).filter((attribute) => LENGTHS.has(attribute) && !LENGTH.test(element.attributes[attribute]?.trim() ?? ''));
    const isSupported = (LAYOUTS[name] !== undefined || GROUPS.has(name) || PARTS.has(name)) && children.length === (ARITIES.get(name) ?? children.length);
    return [...(isSupported ? [] : [`<${name}> of ${children.length} children`]), ...invalidLengths.map((attribute) => `${attribute}="${element.attributes[attribute]}" of <${name}>`), ...(name === 'semantics' ? children.slice(0, 1) : children).flatMap(unknownIn)];
};
const formula = Effect.fn('formula')(function* (mathml: string | Xml.Element, face: FontFace, { character, display }: { readonly character?: Parameters<typeof CharacterStyle.of>[0]; readonly display?: 'block' | 'inline' } = {}) {
    const element = Predicate.isString(mathml) ? yield* Effect.mapError(Effect.fromResult(Xml.parse(mathml)), TypesettingError.from({ _tag: 'Unreadable' }, 'MathML')) : mathml;
    const unknown = unknownIn(element);
    yield* unknown.length === 0 ? Effect.void : TypesettingError.of({ _tag: 'Unsupported' }, unknown.join(', '));
    const style = CharacterStyle.of(character);
    const constants = yield* Effect.fromOption(face.at(style).math(), () => TypesettingError.of({ _tag: 'Unsupported' }, `mathematics in ${face.name()}`));
    const block = (display ?? element.attributes['display']) === 'block';
    const scope: Scope = { table: constants, style, direction: Option.getOrElse(style.direction, () => 'LTR' as const), size: style.size, depth: 0, mathStyle: block ? 'normal' : 'compact', mathShift: 'normal', form: 'infix', stretch: Option.none() };
    const inner = row(scope, [element]);
    const box = Option.match(inner.operator, { onNone: () => inner, onSome: ({ lspace, rspace }) => assemble(scope, [{ box: inner, x: lspace, y: 0 }], { width: lspace + inner.width + rspace }) });
    return yield* Array.match(Array.dedupe(box.missing), {
        onEmpty: () => Effect.succeed({ _tag: 'Inline' as const, text: contentOf(element), ...Struct.pick(box, ['width', 'ascent', 'descent', 'drawing']) }),
        onNonEmpty: (characters) => TypesettingError.of({ _tag: 'Unmapped', characters }, `formula in ${face.name()}`),
    });
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { formula };
