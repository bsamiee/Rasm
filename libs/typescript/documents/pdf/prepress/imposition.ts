import type { PDFEmbeddedPage } from '@libpdf/core';
import { Box } from '@rasm/vector/primitives/box';
import { Length } from '@rasm/vector/primitives/length';
import { Transform } from '@rasm/vector/primitives/transform';
import { Array, Effect, Match, Number, Option, Order, Record, Result, Schema, Struct } from 'effect';
import { find, type PaperSize } from 'papersizes-guide';
import { get_custom_dimensions, get_service, type GetBindingTypesArgs, type GetCustomDimensionsArgs, type GetDimensionsArgs, type GetDimensionsResult, type GetInkTypesArgs, type GetPaperTypesArgs, type GetSizesArgs } from 'printing-services';
import { PdfError } from '#/errors';
import { Libpdf } from '#/libpdf';

// --- [TYPES] ---------------------------------------------------------------------------

type ServiceId = Parameters<typeof get_service>[0];
type Stack = { readonly extent: typeof Box.Size.Type; readonly layers: number; readonly panels: readonly { readonly column: number; readonly row: number; readonly x: number; readonly y: number; readonly z: number; readonly mirrored: boolean; readonly inverted: boolean }[] };
type Slot = Omit<Cell, 'page'> & { readonly offset: number };
type Placement = { readonly page: number; readonly clip: Box; readonly matrix: Transform };

// --- [CONSTANTS] -----------------------------------------------------------------------

const CENTIMETERS_PER_METER = 100;
const AXES = {
    Vertical: { position: 'x', extent: 'width', flip: 'mirrored' },
    Horizontal: { position: 'y', extent: 'height', flip: 'inverted' },
} as const;
const LARGEST = Struct.makeReducer<typeof Box.Size.Type>({ width: Number.ReducerMax, height: Number.ReducerMax });

// --- [MODELS] --------------------------------------------------------------------------

const Count = Schema.Int.check(Schema.isGreaterThan(0));
const Folds = Count.check(Schema.makeFilter((count: number) => Number.Number.isInteger(Math.log2(count)), { expected: 'power of 2' }));

class Spacing extends Schema.Opaque<Spacing>()(Schema.Struct({ bleed: Box.Extent, gutter: Box.Extent, margin: Box.Extent })) {}

class Fit extends Schema.Opaque<Fit>()(Schema.Struct({ columns: Count, rows: Count, rotated: Schema.Boolean, waste: Schema.Finite })) {}

const Folding = Schema.Literals(['Flat', 'Folded']);

const Side = Schema.Literals(['Front', 'Back']);

class Cell extends Schema.Opaque<Cell>()(Schema.Struct({ page: Schema.Option(Schema.Int), side: Side, column: Schema.Int, row: Schema.Int, turns: Schema.Int })) {}

class Plan extends Schema.Opaque<Plan>()(Schema.Struct({ signatures: Count, perSignature: Count, blanks: Schema.Int, order: Cell.pipe(Schema.Array, Schema.Array) })) {}

const Scheme = Schema.TaggedUnion({
    StepAndRepeat: { page: Schema.Natural, layout: Fit },
    NUp: { layout: Fit, folding: Folding },
    Booklet: { creep: Box.Extent },
});

class Job extends Schema.Opaque<Job>()(Schema.Struct({ sheet: Box.Size, scheme: Scheme, spacing: Spacing })) {}

const Signature = Schema.Struct({ columns: Folds.check(Schema.isGreaterThanOrEqualTo(2)), rows: Folds });

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeSignature = Schema.decodeResult(Signature);
const decodeCount = Schema.decodeResult(Count);
const decodeSpacing = Schema.decodeResult(Spacing);
const decodeFit = Schema.decodeResult(Fit);
const decodeJob = Schema.decodeEffect(Job);
const decodePageCount = Schema.decodeEffect(Count);

const quarter = (turns: number): Transform => {
    const angle = (turns * Math.PI) / 2;
    const cos = Math.round(Math.cos(angle));
    const sin = Math.round(Math.sin(angle));
    return Transform.make({ a: cos, b: sin, c: -sin, d: cos, e: 0, f: 0 });
};

const fits = ({ sheet, spacing }: Pick<Job, 'sheet' | 'spacing'>) => Schema.decodeEffect(Schema.Struct({ width: Schema.Finite.check(Schema.isLessThanOrEqualTo(sheet.width - 2 * spacing.margin)), height: Schema.Finite.check(Schema.isLessThanOrEqualTo(sheet.height - 2 * spacing.margin)) }));

const grid = (job: Pick<Job, 'sheet' | 'spacing'>, layout: Fit, slot: typeof Box.Size.Type): Effect.Effect<(column: number, row: number) => Box, Schema.SchemaError> => {
    const { bleed, gutter } = job.spacing;
    const pitch = { width: slot.width + 2 * bleed + gutter, height: slot.height + 2 * bleed + gutter };
    const extent = { width: layout.columns * pitch.width - gutter, height: layout.rows * pitch.height - gutter };
    return fits(job)(extent).pipe(Effect.as((column: number, row: number) => Box.make({ x: (job.sheet.width - extent.width) / 2 + bleed + column * pitch.width, y: (job.sheet.height + extent.height) / 2 - bleed - row * pitch.height - slot.height, ...slot })));
};

const FOLDINGS = {
    Flat: (layout: Fit): Result.Result<readonly Slot[], Schema.SchemaError> => Result.succeed(Array.makeBy(layout.columns * layout.rows, (offset) => ({ offset, side: 'Front', column: offset % layout.columns, row: Math.floor(offset / layout.columns), turns: layout.rotated ? 1 : 0 }))),
    Folded: (layout: Fit): Result.Result<readonly Slot[], Schema.SchemaError> =>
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
} as const satisfies Record<typeof Folding.Type, (layout: Fit) => Result.Result<readonly Slot[], Schema.SchemaError>>;

const plan = (pages: number, layout: Fit, folding: typeof Folding.Type): Result.Result<Plan, Schema.SchemaError> =>
    Result.all([decodeCount(pages), FOLDINGS[folding](layout)]).pipe(
        Result.map(([count, slots]) => {
            const signatures = Math.ceil(count / slots.length);
            const ordered = Array.sort(slots, Order.Struct({ side: Order.mapInput(Order.Number, (side: typeof Side.Type) => Side.literals.indexOf(side)), row: Order.Number, column: Order.Number }));
            return {
                signatures,
                perSignature: slots.length,
                blanks: signatures * slots.length - count,
                order: Array.makeBy(signatures, (signature) => ordered.map(({ offset, ...slot }) => ({ ...slot, page: Option.liftPredicate(signature * slots.length + offset, (page) => page < count) }))),
            };
        }),
    );

// --- [COMPOSITION] ---------------------------------------------------------------------

const Imposition = {
    Spacing,
    Fit,
    Folding,
    Cell,
    Plan,
    Scheme,
    Job,
    fit: (trim: typeof Box.Size.Type, sheet: typeof Box.Size.Type, { rotate = true, ...spacing }: Spacing & { readonly rotate?: boolean }): Result.Result<Fit, Schema.SchemaError> =>
        decodeSpacing(spacing).pipe(
            Result.flatMap(({ bleed, gutter, margin }) => {
                const across = (along: number, extent: number) => Math.floor((extent - 2 * margin + gutter) / (along + 2 * bleed + gutter));
                const layout = (rotated: boolean) => {
                    const [width, height] = rotated ? [trim.height, trim.width] : [trim.width, trim.height];
                    const columns = across(width, sheet.width);
                    const rows = across(height, sheet.height);
                    return { columns, rows, rotated, waste: 1 - (columns * rows * trim.width * trim.height) / (sheet.width * sheet.height) };
                };
                return decodeFit(
                    Array.max(
                        [layout(false), ...(rotate ? [layout(true)] : [])],
                        Order.mapInput(Order.Number, ({ columns, rows }) => columns * rows),
                    ),
                );
            }),
        ),
    plan,
    impose: Effect.fn('Imposition.impose')(function* (bytes: Uint8Array, job: Job) {
        const { sheet, scheme, spacing } = yield* decodeJob(job);
        const { PDF, ops } = yield* Libpdf.engine;
        const source = yield* Libpdf.load(bytes, 'imposition source');
        const pages = yield* Effect.try({
            try: () =>
                source.getPages().map((page) => {
                    const { x, y, width, height } = page.getTrimBox();
                    return { trim: Box.fromBounds({ minX: x, minY: y, maxX: x + width, maxY: y + height }), turns: (4 - page.rotation / 90) % 4 };
                }),
            catch: PdfError.from({ _tag: 'Malformed' }, 'imposition source pages'),
        });
        const span = (turns: number, used: readonly (typeof pages)[number][]): typeof Box.Size.Type => LARGEST.combineAll(used.map((geometry) => quarter(geometry.turns + turns).applyBox(geometry.trim).size));
        const at = (page: number, turns: number, { target, clip }: { readonly target: Box; readonly clip: Box }): Option.Option<Placement> =>
            Option.map(Array.get(pages, page), ({ trim, turns: own }) => {
                const turn = quarter(own + turns);
                const turned = turn.applyBox(trim);
                return { page, clip, matrix: Transform.make({ ...turn, e: target.x + (target.width - turned.width) / 2 - turned.x, f: target.y + (target.height - turned.height) / 2 - turned.y }) };
            });
        const sheets: readonly (readonly Placement[])[] = yield* Scheme.match(scheme, {
            StepAndRepeat: Effect.fnUntraced(function* ({ page, layout }) {
                const turns = layout.rotated ? 1 : 0;
                const slot = yield* grid({ sheet, spacing }, layout, span(turns, [yield* Effect.fromOption(Array.get(pages, page))]));
                return [Array.makeBy(layout.columns * layout.rows, (index) => slot(index % layout.columns, Math.floor(index / layout.columns))).flatMap((target) => Option.toArray(at(page, turns, { target, clip: target.pad(spacing.bleed) })))];
            }),
            NUp: Effect.fnUntraced(function* ({ layout, folding }) {
                const { order } = yield* Effect.fromResult(plan(pages.length, layout, folding));
                const slot = yield* grid({ sheet, spacing }, layout, span(layout.rotated ? 1 : 0, pages));
                return order.flatMap((cells) =>
                    Record.values<string, Array.NonEmptyReadonlyArray<Cell>>(Array.groupBy(cells, Struct.get('side'))).map((side) =>
                        side.flatMap(({ page, turns, column, row }) =>
                            page.pipe(
                                Option.flatMap((index) => at(index, turns, { target: slot(column, row), clip: slot(column, row).pad(spacing.bleed) })),
                                Option.toArray,
                            ),
                        ),
                    ),
                );
            }),
            Booklet: Effect.fnUntraced(function* ({ creep }) {
                const count = 4 * Math.ceil((yield* decodePageCount(pages.length)) / 4);
                const slot = span(0, pages);
                yield* fits({ sheet, spacing })({ width: 2 * (slot.width + spacing.bleed), height: slot.height + 2 * spacing.bleed });
                const left = Box.make({ x: sheet.width / 2 - slot.width, y: (sheet.height - slot.height) / 2, ...slot });
                const right = Box.make({ ...left, x: sheet.width / 2 });
                const halves = {
                    left: { slot: left, toward: 1, clip: Box.fromBounds({ minX: left.minX - spacing.bleed, minY: left.minY - spacing.bleed, maxX: left.maxX, maxY: left.maxY + spacing.bleed }) },
                    right: { slot: right, toward: -1, clip: Box.fromBounds({ minX: right.minX, minY: right.minY - spacing.bleed, maxX: right.maxX + spacing.bleed, maxY: right.maxY + spacing.bleed }) },
                };
                return Array.makeBy(count / 4, (leaf) =>
                    [
                        { left: count - 1 - 2 * leaf, right: 2 * leaf },
                        { left: 2 * leaf + 1, right: count - 2 - 2 * leaf },
                    ].map((pair) => Struct.keys(halves).flatMap((half) => Option.toArray(at(pair[half], 0, { target: Box.make({ ...halves[half].slot, x: halves[half].slot.x + halves[half].toward * leaf * creep }), clip: halves[half].clip })))),
                ).flat();
            }),
        });
        const output = PDF.create();
        const forms = new Map<number, PDFEmbeddedPage>(
            yield* Effect.forEach(Array.dedupe(sheets.flatMap((placements) => placements.map(Struct.get('page')))), (page) =>
                Effect.tryPromise({ try: () => output.embedPage(source, page), catch: PdfError.from({ _tag: 'Engine', engine: 'libpdf' }, `page ${page + 1} embedding`) }).pipe(Effect.map((form) => [page, form] as const)),
            ),
        );
        yield* Effect.try({
            try: () => {
                sheets.forEach((placements) => {
                    const drawn = output.addPage({ width: sheet.width, height: sheet.height });
                    drawn.drawOperators(
                        placements.flatMap(({ page, clip, matrix: { a, b, c, d, e, f } }) =>
                            Option.toArray(Option.fromUndefinedOr(forms.get(page))).flatMap((form) => [ops.pushGraphicsState(), ops.rectangle(clip.x, clip.y, clip.width, clip.height), ops.clip(), ops.endPath(), ops.concatMatrix(a, b, c, d, e, f), ops.paintXObject(drawn.registerXObject(form)), ops.popGraphicsState()]),
                        ),
                    );
                });
            },
            catch: PdfError.from({ _tag: 'Engine', engine: 'libpdf' }, 'sheet drawing'),
        });
        return yield* Libpdf.save(output, 'imposed document write');
    }),
    paper: {
        find: (size: typeof Box.Size.Type, tolerance: number): Option.Option<{ readonly size: PaperSize; readonly deviation: number; readonly rotated: boolean }> =>
            Option.liftThrowable(find)(size.width, size.height, { unit: 'pt', limit: 1 }).pipe(
                Option.flatMap(Array.head),
                Option.map(({ size: format, diffMm, rotated }) => ({ size: format, deviation: Length.to({ _tag: 'Absolute', value: diffMm, unit: 'mm' }, 'pt'), rotated })),
                Option.filter(({ deviation }) => deviation <= tolerance),
            ),
        weight: (size: typeof Box.Size.Type, grammage: number): number => (Length.to({ _tag: 'Absolute', value: size.width, unit: 'pt' }, 'cm') / CENTIMETERS_PER_METER) * (Length.to({ _tag: 'Absolute', value: size.height, unit: 'pt' }, 'cm') / CENTIMETERS_PER_METER) * grammage,
    } as const,
    cover: (request: ({ readonly _tag: 'Service'; readonly service: ServiceId } & Omit<GetDimensionsArgs, 'numbers'>) | ({ readonly _tag: 'Custom' } & Omit<GetCustomDimensionsArgs, 'numbers'>)): Result.Result<GetDimensionsResult<number>, PdfError> =>
        Result.try({
            try: () =>
                Match.valueTags(request, {
                    Service: ({ service, ...book }) => get_service(service).get_dimensions({ ...book, numbers: 'number' }),
                    Custom: (book) => get_custom_dimensions({ ...book, numbers: 'number' }),
                }),
            catch: PdfError.from({ _tag: 'Engine', engine: 'printing-services' }, 'book cover'),
        }),
    services: (service: ServiceId, query: Omit<GetSizesArgs, 'numbers'> & GetBindingTypesArgs & GetPaperTypesArgs & GetInkTypesArgs = {}) => {
        const provider = get_service(service);
        return { provider, sizes: provider.get_sizes({ ...query, numbers: 'number' }), bindings: provider.get_binding_types(query), papers: provider.get_paper_types(query), inks: provider.get_ink_types(query), covers: provider.get_cover_types(query) };
    },
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Imposition };
