import type { ContentOperation, Op } from '@libpdf/core';
import { Box } from '@rasm/vector/primitives/box';
import { Array, Effect, Number, Option, Order, Predicate, Record, Result, String, Struct } from 'effect';
import { TextLayout } from '#/content/text-layout';
import { PdfDocument } from '#/document';
import { Libpdf } from '#/engines/libpdf';
import { PdfError } from '#/errors';
import { Role } from '#/interchange/role';
import { StructureElement } from '#/interchange/structure-element';
import { PdfObject } from '#/object';
import { Recognition } from '#/ocr/recognition';

// --- [TYPES] ---------------------------------------------------------------------------

type Span = { readonly start: number; readonly end: number };
type Walk = { readonly cursor: number; readonly depth: number; readonly sequence: number; readonly path: Option.Option<number>; readonly tagged: boolean; readonly unbalanced: boolean };
type Step = (walk: Walk, operation: ContentOperation, end: number) => readonly [Walk, Option.Option<Span>];
type Marked = { readonly index: number; readonly bytes: Uint8Array; readonly spans: readonly Span[] };

// --- [OPERATIONS] ----------------------------------------------------------------------

const { cases, guards, matchOrElse } = Recognition.Block;

const autotag = Effect.fn('autotag')(function* (document: PdfDocument, options: Parameters<typeof Recognition.of>[1]) {
    const roots = yield* StructureElement.read(document);
    const untaggedPages = (yield* Effect.forEach(document.indices, (index) => readContent(document, index))).filter(({ spans }) => spans.length > 0);
    const recognizedPages = yield* Effect.forEach(untaggedPages, (target) =>
        Effect.gen(function* () {
            const page = yield* document.page(target.index);
            const recognition = yield* Recognition.of(page, options);
            const words = (yield* TextLayout.of(page)).hasText ? 0 : yield* recognition.write(page);
            const content = words > 0 ? yield* readContent(document, target.index) : target;
            const { blocks } = yield* Effect.scoped(Effect.flatMap(document.page(target.index), (reloaded) => TextLayout.of(reloaded, { order: 'Geometric' })));
            return { target: content, blocks, recognition, regions: recognition.blocks.flatMap((block) => listRegions(block).map((box) => ({ block, box: Option.map(box, (bounds) => bounds.transform(recognition.pageTransform)) }))) };
        }).pipe(Effect.scoped),
    );
    const places = yield* measureSpans(
        document,
        recognizedPages.map(({ target }) => target),
    );
    const [, offsets] = Array.mapAccum(recognizedPages, 0, (start, { target }) => [start + target.spans.length, start]);
    const tagged = Array.zipWith(recognizedPages, offsets, ({ target, blocks, recognition, regions }, offset) => {
        const [texts, pictures] = Array.partition(
            target.spans.flatMap((_, local) => Array.fromNullishOr(places.get(offset + local)).map((place) => ({ local, ...place }))),
            ({ isPicture, ...unit }) => (isPicture ? Result.fail(unit) : Result.succeed({ ...unit, region: Array.findFirst(regions, ({ box }) => Option.exists(box, (area) => area.containsPoint(unit.bounds.center))) })),
        );
        const units = [
            ...texts.map((unit) => ({
                ...unit,
                rank: Option.getOrElse(
                    Array.findFirstIndex(blocks, ({ bounds }) => bounds.containsPoint(unit.bounds.center)),
                    () => blocks.length,
                ),
            })),
            ...pictures
                .filter(({ bounds }) => !texts.some((text) => bounds.containsPoint(text.bounds.center) && !Option.exists(text.region, ({ block }) => guards.Figure(block))))
                .map(({ local, bounds }) => ({
                    local,
                    bounds,
                    region: Option.orElseSome(
                        Array.findFirst(regions, ({ block, box }) => Option.exists(box, (area) => (area.containsPoint(bounds.center) && (guards.Artifact(block) || guards.Figure(block))) || (bounds.containsPoint(area.center) && guards.Figure(block)))),
                        () => ({ block: cases.Figure.make({ lines: [] }), box: Option.some(bounds) }),
                    ),
                    rank: rankPicture(blocks, bounds),
                })),
        ];
        const contents = Array.sortWith(units, Struct.get('local'), Order.Number)
            .filter(({ region }) => !Option.exists(region, ({ block }) => guards.Artifact(block)))
            .map((unit, mcid) => ({ ...unit, content: StructureElement.Content.make({ page: target.index, mcid, stream: Option.none() }) }));
        const [regionUnits, unassignedUnits] = Array.partition(contents, ({ region, ...unit }) => Option.match(region, { onNone: () => Result.fail(unit), onSome: (owner) => Result.succeed({ ...unit, owner }) }));
        const owners = Map.groupBy(regionUnits, ({ owner }) => owner);
        const groups = [
            ...recognition.blocks.map((block) => ({ block, owned: regions.filter((region) => region.block === block).map((region) => owners.get(region) ?? []) })),
            ...owners
                .entries()
                .filter(([owner]) => !regions.includes(owner))
                .map(([{ block }, line]) => ({ block, owned: [line] })),
            ...Map.groupBy(unassignedUnits, ({ rank }) => rank)
                .values()
                .map((line) => ({ block: cases.Paragraph.make({ lines: [] }), owned: [line] })),
        ];
        const rankedGroups = groups
            .filter(({ owned }) => owned.some(Array.isReadonlyArrayNonEmpty))
            .map(({ block, owned }) => ({ block, contents: owned.map((line) => line.map(({ content }) => content)), rank: Number.ReducerMin.combineAll(owned.flat().map(({ rank }) => rank)), top: Number.ReducerMin.combineAll(owned.flat().map(({ bounds }) => bounds.minY)) }));
        return { target, contents, groups: Array.sort(rankedGroups, Order.Struct({ rank: Order.Number, top: Order.Number })) };
    });
    const last = Option.match(roots, { onNone: () => 0, onSome: (forest) => StructureElement.elementsOf(forest).reduce((before, { role }) => Option.getOrElse(Option.flatMap(role, Role.level), () => before), 0) });
    const [, pageElements] = Array.mapAccum(
        tagged.flatMap(({ target, groups }) => groups.map((group) => ({ ...group, index: target.index }))),
        last,
        (before, { index, block, contents }) => {
            const level = guards.Heading(block) ? Math.min(block.level, before + 1) : before;
            const element = matchOrElse(
                block,
                {
                    Heading: () => StructureElement.of(`H${level}`, contents.flat()),
                    List: () =>
                        StructureElement.of(
                            'L',
                            contents.map((item) => StructureElement.of('LI', [StructureElement.of('LBody', item)])),
                        ),
                    Table: ({ cells }) => tagTable(cells, contents),
                    Formula: ({ latex }) => StructureElement.of('Formula', contents.flat(), { alt: latex }),
                    Figure: ({ lines }) => StructureElement.of('Figure', contents.flat(), { alt: Option.liftPredicate(lines.flatMap(({ words }) => words.map(Struct.get('text'))).join(' '), String.isNonEmpty) }),
                },
                () => StructureElement.of('P', contents.flat()),
            );
            return [level, { index, element }] as const;
        },
    );
    const elements = Map.groupBy(pageElements, ({ index }) => index);
    yield* Effect.forEach(
        tagged,
        ({ target, contents }) => {
            const names = new Map(StructureElement.elementsOf((elements.get(target.index) ?? []).map(Struct.get('element'))).flatMap(({ name, kids }) => kids.flatMap((kid) => (kid._tag === 'Content' ? [[contents[kid.mcid]?.local, { name, mcid: kid.mcid }] as const] : []))));
            return writeMarks(document, target, (local) => Option.fromUndefinedOr(names.get(local)));
        },
        { discard: true },
    );
    const newElements = pageElements.map(Struct.get('element'));
    yield* Effect.forEach(
        Array.isReadonlyArrayNonEmpty(newElements) ? [newElements] : [],
        (added) => {
            const forest = Option.getOrElse(roots, () => Array.of(StructureElement.of('Document', [])));
            const documentIndex = forest.findIndex(({ role }) => Option.contains(role, 'Document'));
            return StructureElement.write(document, documentIndex === -1 ? Array.appendAll(forest, added) : Array.map(forest, (root, index) => (index === documentIndex ? StructureElement.make({ ...root, kids: [...root.kids, ...added] }) : root)));
        },
        { discard: true },
    );
    return { pages: tagged.map(({ target }) => target.index), undescribed: Array.dedupe(pageElements.filter(({ element: { role, alt } }) => Option.isNone(alt) && (Option.contains(role, 'Figure') || Option.contains(role, 'Formula'))).map(Struct.get('index'))) };
});

// --- [CONTENT]

const openSequence: Step = (walk, operation) => [{ ...walk, depth: walk.depth + 1, sequence: walk.depth === 0 ? walk.cursor : walk.sequence, tagged: walk.tagged || ('operands' in operation && operation.operands.some((token) => Predicate.hasProperty(token, 'entries') && token.entries.has('MCID'))) }, Option.none()];
const closeSequence: Step = (walk, _, end) => [{ ...walk, depth: walk.depth - 1, unbalanced: walk.unbalanced || walk.depth === 0 }, walk.depth === 1 ? Option.some({ start: walk.sequence, end }) : Option.none()];
const startPath: Step = (walk) => [{ ...walk, path: walk.depth === 0 ? Option.orElse(walk.path, () => Option.some(walk.cursor)) : walk.path }, Option.none()];
const paintPath: Step = (walk, _, end) => [{ ...walk, path: Option.none() }, Option.map(walk.path, (start) => ({ start, end }))];
const paintObject: Step = (walk, _, end) => [walk, walk.depth === 0 ? Option.some({ start: walk.cursor, end }) : Option.none()];

const STEPS = new Map<string, Step>(
    (
        [
            [openSequence, ['BMC', 'BDC']],
            [closeSequence, ['EMC']],
            [startPath, ['m', 're']],
            [paintPath, ['S', 's', 'f', 'F', 'f*', 'B', 'B*', 'b', 'b*', 'n']],
            [paintObject, ['Tj', 'TJ', "'", '"', 'Do', 'sh', 'BI']],
        ] as const satisfies readonly (readonly [Step, readonly Op[]])[]
    ).flatMap(([step, operators]) => operators.map((operator) => [operator, step] as const)),
);

const readContent = Effect.fnUntraced(function* (document: PdfDocument, index: number) {
    const { ContentStreamParser } = yield* Libpdf.library;
    const subject = `page ${index + 1} marked content`;
    const { bytes, operations } = yield* document.use(
        subject,
        (pdf, { Buffer }, own) => {
            const buffer = own(new Buffer());
            PdfObject.items(pdf.findPage(index).get('Contents')).forEach((stream) => {
                buffer.writeLine('');
                buffer.writeBuffer(own(stream.readStream()));
            });
            const source = buffer.asUint8Array().slice();
            const parser = new ContentStreamParser(source);
            return {
                bytes: source,
                operations: Iterator.from(parser)
                    .map((operation) => ({ operation, end: parser.tokenizer.position }))
                    .toArray(),
            };
        },
        { _tag: 'Malformed' },
    );
    const [walked, spans] = Array.mapAccum(operations, { cursor: 0, depth: 0, sequence: 0, path: Option.none<number>(), tagged: false, unbalanced: false }, (walk: Walk, { operation, end }): readonly [Walk, Option.Option<Span>] => {
        const [next, span] = STEPS.get(operation.operator)?.(walk, operation, end) ?? [walk, Option.none()];
        return [{ ...next, cursor: end }, span];
    });
    return yield* walked.unbalanced || walked.depth !== 0 ? PdfError.of({ _tag: 'Malformed' }, subject) : Effect.succeed<Marked>({ index, bytes, spans: walked.tagged ? [] : Array.getSomes(spans) });
});

const writeMarks = Effect.fnUntraced(function* (document: PdfDocument, { index, bytes, spans }: Marked, tag: (span: number) => Option.Option<{ readonly name: string; readonly mcid: number }>) {
    const { ops, PdfDict, PdfNumber } = yield* Libpdf.library;
    yield* document.use(`page ${index + 1} marked content`, (pdf, { Buffer }, own) => {
        const buffer = own(new Buffer());
        const rest = spans.reduce((cursor, { start, end }, span) => {
            const beginMarkedContent = Option.match(tag(span), { onNone: () => ops.beginMarkedContent('/Artifact'), onSome: ({ name, mcid }) => ops.beginMarkedContentProps(`/${name}`, PdfDict.of({ MCID: PdfNumber.of(mcid) })) });
            [bytes.subarray(cursor, start), beginMarkedContent.toBytes(), bytes.subarray(start, end), ops.endMarkedContent().toBytes()].forEach((part) => {
                buffer.writeLine('');
                buffer.writeBuffer(part);
            });
            return end;
        }, 0);
        buffer.writeBuffer(bytes.subarray(rest));
        pdf.findPage(index).put('Contents', pdf.addStream(buffer, {}));
    });
});

const measureSpans = Effect.fnUntraced(function* (document: PdfDocument, targets: readonly Marked[]) {
    const units = targets.flatMap(({ index, spans }) => spans.map((_, mcid) => StructureElement.of('Span', [StructureElement.Content.make({ page: index, mcid, stream: Option.none() })])));
    const copy = yield* PdfDocument.open(yield* document.decrypted);
    yield* Effect.forEach(targets, (target) => writeMarks(copy, target, (mcid) => Option.some({ name: 'Span', mcid })), { discard: true });
    yield* Effect.forEach(Array.isReadonlyArrayNonEmpty(units) ? [units] : [], (roots) => StructureElement.write(copy, roots), { discard: true });
    const layouts = yield* Effect.forEach(targets, ({ index }) => Effect.scoped(Effect.flatMap(copy.page(index), (page) => TextLayout.of(page, { order: 'Structure', preserveImages: true }))));
    const blocks = layouts.flatMap((layout) => layout.blocks);
    return new Map([blocks.filter(TextLayout.Block.guards.Image), blocks.filter(TextLayout.Block.guards.Text)].flatMap((kind) => kind.flatMap(({ _tag, bounds, structure }) => structure.slice(0, 1).map((span) => [span.index, { isPicture: _tag === 'Image', bounds: _tag === 'Image' ? bounds : span.bounds }] as const))));
}, Effect.scoped);

// --- [STRUCTURE]

const boundLines = (lines: readonly (typeof Recognition.Line.Type)[]): Option.Option<Box> => Box.unionAll(lines.flatMap(({ words }) => words.map(({ quad }) => quad.bounds)));
const listRegions = matchOrElse({ List: ({ items }): readonly Option.Option<Box>[] => items.map(boundLines), Table: ({ cells }) => cells.map(({ bounds }) => Option.some(bounds)) }, ({ lines }) => [boundLines(lines)]);

const rankPicture = (blocks: TextLayout['blocks'], picture: Box): number => {
    const isBeside = ({ bounds }: TextLayout['blocks'][number]) => bounds.minX < picture.maxX && picture.minX < bounds.maxX;
    return Array.findFirstIndex(blocks, (block) => isBeside(block) && block.bounds.center.y > picture.center.y).pipe(
        Option.map((index) => index - 0.5),
        Option.orElse(() => Option.map(Array.findLastIndex(blocks, isBeside), (index) => index + 0.5)),
        Option.getOrElse(() => blocks.length),
    );
};

const tagTable = (cells: (typeof Recognition.Block.cases.Table.Type)['cells'], contents: readonly (readonly (typeof StructureElement.Content.Type)[])[]): StructureElement => {
    const ordered = Array.sort(
        Array.zipWith(cells, contents, (cell, kids) => ({ ...cell, kids })),
        Order.Struct({ row: Order.Number, column: Order.Number }),
    );
    const rows = Map.groupBy(ordered, ({ row }) => row)
        .values()
        .map((row) =>
            StructureElement.of(
                'TR',
                row.map(({ header, rowSpan, columnSpan, kids }) => {
                    const values = Record.getSomes<string, (typeof StructureElement.Attribute.Type)['values'][string]>({
                        Scope: header ? Option.some(StructureElement.Name.make({ name: 'Column' })) : Option.none(),
                        RowSpan: Option.liftPredicate(rowSpan, (span) => span > 1),
                        ColSpan: Option.liftPredicate(columnSpan, (span) => span > 1),
                    });
                    return StructureElement.of(header ? 'TH' : 'TD', kids, { attributes: Record.isEmptyRecord(values) ? [] : [StructureElement.Attribute.make({ owner: 'Table', values })] });
                }),
            ),
        );
    return StructureElement.of('Table', rows.toArray());
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { autotag };
