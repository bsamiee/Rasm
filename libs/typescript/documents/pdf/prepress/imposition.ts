import { Box } from '@rasm/vector/primitives/box';
import { Transform } from '@rasm/vector/primitives/transform';
import { Array, Effect, flow, Number, Option, Order, Result, Schema, type Scope, Struct } from 'effect';
import { PdfDocument } from '#/document';
import { PdfObject } from '#/engines/object';
import { PdfError } from '#/errors';

// --- [VALUES] --------------------------------------------------------------------------

const AXES = { Vertical: { position: 'x', extent: 'width', flip: 'mirrored' }, Horizontal: { position: 'y', extent: 'height', flip: 'inverted' } } as const;
const LARGEST = Struct.makeReducer<typeof Box.Size.Type>({ width: Number.ReducerMax, height: Number.ReducerMax });

// --- [TYPES] ---------------------------------------------------------------------------

type Stack = { readonly extent: typeof Box.Size.Type; readonly layers: number; readonly panels: readonly { readonly column: number; readonly row: number; readonly x: number; readonly y: number; readonly z: number; readonly mirrored: boolean; readonly inverted: boolean }[] };
type Slot = Omit<typeof Cell.Type, 'page'> & { readonly offset: number };

const Count = Schema.Int.check(Schema.isGreaterThan(0));
const Folds = Count.check(Schema.makeFilter((count: number) => Number.Number.isInteger(Math.log2(count)), { expected: 'power of 2' }));

const Spacing = Schema.Struct({ bleed: Box.Extent, gutter: Box.Extent, margin: Box.Extent });

const Layout = Schema.Struct({ columns: Count, rows: Count, rotated: Schema.Boolean, waste: Schema.Finite });

const Folding = Schema.Literals(['Flat', 'Folded']);

const Side = Schema.Literals(['Front', 'Back']);

const Cell = Schema.Struct({ page: Schema.Option(Schema.Int), side: Side, column: Schema.Int, row: Schema.Int, turns: Schema.Int });

const Plan = Schema.Struct({ signatures: Count, pagesPerSignature: Count, blanks: Schema.Int, order: Cell.pipe(Schema.Array, Schema.Array) });

const Scheme = Schema.TaggedUnion({ StepAndRepeat: { page: Schema.Natural, layout: Layout }, NUp: { layout: Layout, folding: Folding }, Booklet: { creep: Box.Extent } });

const Signature = Schema.Struct({ columns: Folds.check(Schema.isGreaterThanOrEqualTo(2)), rows: Folds });

class Imposition extends Schema.Class<Imposition, { readonly brand: unique symbol }>('Imposition')({ sheet: Box.Size, scheme: Scheme, spacing: Spacing }) {
    static readonly Layout = Layout;
    static readonly Scheme = Scheme;
    static readonly Plan = Plan;

    static readonly fit = (trim: typeof Box.Size.Type, sheet: typeof Box.Size.Type, { rotate = true, ...spacing }: typeof Spacing.Type & { readonly rotate?: boolean }): Result.Result<typeof Layout.Type, PdfError> =>
        decodeSpacing(spacing).pipe(
            Result.flatMap(({ bleed, gutter, margin }) => {
                const across = (along: number, extent: number) => Math.floor((extent - 2 * margin + gutter) / (along + 2 * bleed + gutter));
                const layouts = Array.map([false, ...(rotate ? [true] : [])], (rotated) => {
                    const { width, height } = rotated ? { width: trim.height, height: trim.width } : trim;
                    const columns = across(width, sheet.width);
                    const rows = across(height, sheet.height);
                    return { columns, rows, rotated, waste: 1 - (columns * rows * trim.width * trim.height) / (sheet.width * sheet.height) };
                });
                return decodeLayout(
                    Array.isArrayNonEmpty(layouts)
                        ? Array.max(
                              layouts,
                              Order.mapInput(Order.Number, ({ columns, rows }) => columns * rows),
                          )
                        : layouts[0],
                );
            }),
            Result.mapError(PdfError.from({ _tag: 'Invalid' }, 'sheet layout')),
        );

    static readonly plan = flow((...input: Parameters<typeof planned>) => planned(...input), Result.mapError(PdfError.from({ _tag: 'Invalid' }, 'signature plan')));

    impose(document: PdfDocument): Effect.Effect<PdfDocument, PdfError, Scope.Scope> {
        return Effect.gen({ self: this }, function* () {
            const { sheet, spacing } = this;
            const invalid = Effect.mapError(PdfError.from({ _tag: 'Invalid' }, 'sheet layout'));
            const trims = yield* Effect.forEach(document.indices, (index) =>
                document.page(index).pipe(
                    Effect.map(({ boundaries }) => boundaries.TrimBox),
                    Effect.scoped,
                ),
            );
            const span = (turns: number, used: readonly Box[]): typeof Box.Size.Type => LARGEST.combineAll(used.map((trim) => trim.transform(quarter(turns)).size));
            const placePage = (page: number, turns: number, target: Box, clip: Box) =>
                Array.fromNullishOr(trims[page]).map((trim) => {
                    const turn = quarter(turns);
                    const turned = trim.transform(turn);
                    return { page, clip, matrix: Transform.make({ ...turn, e: target.x + (target.width - turned.width) / 2 - turned.x, f: target.y + (target.height - turned.height) / 2 - turned.y }) };
                });
            const grid = (layout: typeof Layout.Type, slot: typeof Box.Size.Type) => {
                const pitch = { width: slot.width + 2 * spacing.bleed + spacing.gutter, height: slot.height + 2 * spacing.bleed + spacing.gutter };
                const extent = { width: layout.columns * pitch.width - spacing.gutter, height: layout.rows * pitch.height - spacing.gutter };
                return decodeFitting(this)(extent).pipe(
                    invalid,
                    Effect.as((column: number, row: number) => Box.make({ x: (sheet.width - extent.width) / 2 + spacing.bleed + column * pitch.width, y: (sheet.height - extent.height) / 2 + spacing.bleed + row * pitch.height, ...slot })),
                );
            };
            const sheets = yield* Scheme.match(this.scheme, {
                StepAndRepeat: Effect.fnUntraced(function* ({ page, layout }) {
                    const trim = yield* Effect.fromOption(Array.get(trims, page), () => PdfError.of({ _tag: 'Missing' }, `page index ${page}`));
                    const slot = yield* grid(layout, span(Number.Number(layout.rotated), [trim]));
                    return [Array.makeBy(layout.columns * layout.rows, (index) => slot(index % layout.columns, Math.floor(index / layout.columns))).flatMap((target) => placePage(page, Number.Number(layout.rotated), target, target.pad(spacing.bleed)))];
                }),
                NUp: Effect.fnUntraced(function* ({ layout, folding }) {
                    const { order } = yield* Effect.fromResult(Imposition.plan(trims.length, layout, folding));
                    const slot = yield* grid(layout, span(Number.Number(layout.rotated), trims));
                    return order.flatMap((cells) =>
                        Side.literals
                            .map((side) => cells.filter((cell) => cell.side === side))
                            .filter(Array.isReadonlyArrayNonEmpty)
                            .map((side) => side.flatMap(({ page, turns, column, row }) => Option.toArray(page).flatMap((index) => placePage(index, turns, slot(column, row), slot(column, row).pad(spacing.bleed))))),
                    );
                }),
                Booklet: Effect.fnUntraced(function* ({ creep }) {
                    const count = 4 * Math.ceil((yield* invalid(decodePageCount(trims.length))) / 4);
                    const slot = span(0, trims);
                    yield* invalid(decodeFitting({ sheet, spacing })({ width: 2 * (slot.width + spacing.bleed), height: slot.height + 2 * spacing.bleed }));
                    const half = (side: -1 | 0) => {
                        const held = Box.make({ x: sheet.width / 2 + side * slot.width, y: (sheet.height - slot.height) / 2, ...slot });
                        const outer = held.pad(spacing.bleed);
                        return { held, toward: side === 0 ? -1 : 1, clip: Box.fromBounds({ minX: side === 0 ? held.minX : outer.minX, minY: outer.minY, maxX: side === 0 ? outer.maxX : held.maxX, maxY: outer.maxY }) };
                    };
                    const halves = { left: half(-1), right: half(0) };
                    return Array.makeBy(count / 4, (leaf) =>
                        [
                            { left: count - 1 - 2 * leaf, right: 2 * leaf },
                            { left: 2 * leaf + 1, right: count - 2 - 2 * leaf },
                        ].map((pair) =>
                            Struct.keys(halves).flatMap((side) => {
                                const { held, toward, clip } = halves[side];
                                return placePage(pair[side], 0, Box.make({ ...held, x: held.x + toward * leaf * creep }), clip);
                            }),
                        ),
                    ).flat();
                }),
            });
            const output = yield* PdfDocument.create;
            const used = Array.dedupe(sheets.flatMap((placements) => placements.map(Struct.get('page'))));
            const embedded = yield* output.embed(document, used, 'MediaBox');
            const forms = new Map(Array.zip(used, embedded));
            yield* Effect.forEach(
                sheets,
                (placements, index) =>
                    output.insert(sheet).pipe(
                        Effect.andThen(output.page(index)),
                        Effect.flatMap((page) =>
                            page.paint((register) =>
                                [
                                    `${PdfObject.operands(page.user.toTuple())} cm`,
                                    ...placements.flatMap(({ page: source, clip, matrix }) =>
                                        Array.fromNullishOr(forms.get(source)).map(({ form, transform }) => `q ${PdfObject.operands([clip.x, clip.y, clip.width, clip.height])} re W n ${PdfObject.operands(transform.compose(matrix).toTuple())} cm /${register('XObject', form)} Do Q`),
                                    ),
                                ].join('\n'),
                            ),
                        ),
                        Effect.scoped,
                    ),
                { discard: true },
            );
            return output;
        });
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeSignature = Schema.decodeResult(Signature);
const decodeCount = Schema.decodeResult(Count);
const decodeSpacing = Schema.decodeResult(Spacing);
const decodeLayout = Schema.decodeUnknownResult(Layout);
const decodePageCount = Schema.decodeEffect(Count);

const quarter = (turns: number): Transform => Transform.rotate((-turns * Math.PI) / 2);

const decodeFitting = ({ sheet, spacing }: Pick<Imposition, 'sheet' | 'spacing'>) => Schema.decodeEffect(Schema.Struct({ width: Schema.Finite.check(Schema.isLessThanOrEqualTo(sheet.width - 2 * spacing.margin)), height: Schema.Finite.check(Schema.isLessThanOrEqualTo(sheet.height - 2 * spacing.margin)) }));

const FOLDINGS = {
    Flat: (layout: typeof Layout.Type): Result.Result<readonly Slot[], Schema.SchemaError> => Result.succeed(Array.makeBy(layout.columns * layout.rows, (offset) => ({ offset, side: 'Front', column: offset % layout.columns, row: Math.floor(offset / layout.columns), turns: layout.rotated ? 1 : 0 }))),
    Folded: (layout: typeof Layout.Type): Result.Result<readonly Slot[], Schema.SchemaError> =>
        decodeSignature(layout.rotated ? { columns: layout.rows, rows: layout.columns } : { columns: layout.columns, rows: layout.rows }).pipe(
            Result.map(({ columns, rows }) => {
                const vertical = Math.log2(columns);
                const horizontal = Math.log2(rows);
                const crossings = 2 * Math.min(vertical, horizontal);
                const stack = Array.makeBy(vertical + horizontal, (index): keyof typeof AXES => ((index < crossings && index % 2 === 0) || (index >= crossings && vertical > horizontal) ? 'Vertical' : 'Horizontal'))
                    .toReversed()
                    .reduce(
                        (folded: Stack, axis): Stack => {
                            const { position, extent, flip } = AXES[axis];
                            const half = folded.extent[extent] / 2;
                            return {
                                extent: { ...folded.extent, [extent]: half },
                                layers: folded.layers * 2,
                                panels: folded.panels.map((panel) => (panel[position] < half ? { ...panel, [position]: half - 1 - panel[position], z: 2 * folded.layers - 1 - panel.z, [flip]: !panel[flip] } : { ...panel, [position]: panel[position] - half })),
                            };
                        },
                        { extent: { width: columns, height: rows }, layers: 1, panels: Array.makeBy(columns * rows, (index) => ({ column: index % columns, row: Math.floor(index / columns), x: index % columns, y: Math.floor(index / columns), z: 0, mirrored: false, inverted: false })) },
                    );
                return stack.panels.flatMap(({ column, row, z, mirrored, inverted }): readonly Slot[] => {
                    const leaf = 2 * (stack.layers - 1 - z);
                    const recto = mirrored === inverted ? 0 : 1;
                    const at = layout.rotated ? { column: row, row: columns - 1 - column } : { column, row };
                    const turns = (layout.rotated ? 1 : 0) + (inverted ? 2 : 0);
                    return [
                        { offset: leaf + recto, side: 'Front', ...at, turns },
                        { offset: leaf + 1 - recto, side: 'Back', column: layout.columns - 1 - at.column, row: at.row, turns: (4 - turns) % 4 },
                    ];
                });
            }),
        ),
} as const satisfies Record<typeof Folding.Type, (layout: typeof Layout.Type) => Result.Result<readonly Slot[], Schema.SchemaError>>;

const planned = (pages: number, layout: typeof Layout.Type, folding: typeof Folding.Type): Result.Result<typeof Plan.Type, Schema.SchemaError> =>
    Result.all([decodeCount(pages), FOLDINGS[folding](layout)]).pipe(
        Result.map(([count, slots]) => {
            const signatures = Math.ceil(count / slots.length);
            const ordered = Array.sort(slots, Order.Struct({ side: Order.mapInput(Order.Number, (side: typeof Side.Type) => Side.literals.indexOf(side)), row: Order.Number, column: Order.Number }));
            return { signatures, pagesPerSignature: slots.length, blanks: signatures * slots.length - count, order: Array.makeBy(signatures, (signature) => ordered.map(({ offset, ...slot }) => ({ ...slot, page: Option.liftPredicate(signature * slots.length + offset, (page) => page < count) }))) };
        }),
    );

// --- [EXPORTS] -------------------------------------------------------------------------

export { Imposition };
