import { Length } from '@rasm/vector/primitives/length';
import { Point } from '@rasm/vector/primitives/point';
import { Quad } from '@rasm/vector/primitives/quad';
import { Array, Effect, Equal, Optic, Option, Order, Record, Result, Schema, SchemaTransformation, Stream, String, Struct } from 'effect';
import type { PDFDocument, PDFObject } from 'mupdf';
import { Raster } from '#/content/raster';
import { Text } from '#/content/text';
import { Document } from '#/document';
import { PdfError } from '#/errors';
import { Role } from '#/interchange/role';
import { Structure } from '#/interchange/structure';
import { Recognition } from '#/ocr/recognition';
import { Recognizer } from '#/ocr/recognizer';

// --- [TYPES] ---------------------------------------------------------------------------

type Placed = { readonly glyphs: Array.NonEmptyReadonlyArray<string>; readonly corners: Record<keyof typeof Quad.fields, Point> };

type Unit = { readonly tag: Option.Option<{ readonly role: Role; readonly name: string; readonly alt: Option.Option<string>; readonly attributes: readonly (typeof Structure.Attribute.Type)[] }>; readonly lines: readonly (readonly Placed[])[]; readonly kids: readonly Unit[] };

// --- [CONSTANTS] -----------------------------------------------------------------------

const ENGINE = { _tag: 'Engine', engine: 'mupdf' } as const satisfies PdfError['reason'];
const CODES = 2 ** 8;
const HEX = (CODES - 1).toString(16).length;
const UNIT = 1;
const SYMBOLIC = 2 ** 2;
const PERCENT = 100;
const DIGITS = new Intl.NumberFormat('en-US', { useGrouping: false, maximumFractionDigits: 5 });
const SPACE = ' ';
const RESOURCE = 'GlyphLess';
const COMPONENT = /^(?:uni(?<sequence>(?:[\dA-F]{4})+)|u(?<single>[\dA-F]{4,6}))$/u;
const DOCUMENT = Role.cases.Standard.make({ type: 'Document' });
const BARE = { namespace: Option.none(), title: Option.none(), actualText: Option.none(), expansion: Option.none(), language: Option.none(), id: Option.none() } as const;

// --- [MODELS] --------------------------------------------------------------------------

const GlyphName = Schema.String.check(Schema.makeFilter((name) => name.split('_').every((part) => COMPONENT.test(part)) || `${name} spells no Adobe Glyph List Unicode sequence`)).pipe(
    Schema.decodeTo(
        Schema.String,
        SchemaTransformation.transform({
            decode: (name) =>
                name
                    .split('_')
                    .flatMap((part) => {
                        const { sequence, single } = COMPONENT.exec(part)?.groups ?? {};
                        return [...(sequence?.match(/[\dA-F]{4}/gu) ?? []), ...Option.toArray(Option.fromUndefinedOr(single))];
                    })
                    .map((hex) => globalThis.String.fromCodePoint(Number.parseInt(hex, 16)))
                    .join(''),
            encode: (text) =>
                Array.map(
                    Array.fromIterable(text),
                    (character) =>
                        `${character.length > 1 ? 'u' : 'uni'}${(character.codePointAt(0) ?? 0)
                            .toString(16)
                            .toUpperCase()
                            .padStart(HEX * 2, '0')}`,
                ).join('_'),
        }),
    ),
);

class Options extends Schema.Opaque<Options>()(Schema.Struct({ recognition: Recognition, resolution: Raster.Options.fields.resolution, box: Schema.optionalKey(Document.Boundary), tag: Schema.Boolean })) {}

// --- [OPERATIONS] ----------------------------------------------------------------------

const number = (value: number): string => DIGITS.format(value);

const items = (value: PDFObject): readonly PDFObject[] =>
    value.isArray()
        ? Array.allocate(value.length)
              .keys()
              .map((index) => value.get(index))
              .toArray()
        : [value].filter((single) => !single.isNull());

const entries = (dictionary: PDFObject): readonly (readonly [string, PDFObject])[] => {
    const held: (readonly [string, PDFObject])[] = [];
    dictionary.forEach((value, key) => {
        held.push([`${key}`, value]);
    });
    return held;
};

const nested = (holder: PDFObject, key: string): PDFObject =>
    Option.getOrElse(
        Option.liftPredicate(holder.getInheritable(key), (found) => found.isDictionary()),
        () => {
            holder.put(key, {});
            return holder.get(key);
        },
    );

const same = (left: PDFObject, right: PDFObject): boolean => left.isIndirect() && right.isIndirect() && left.asIndirect() === right.asIndirect();

const standard = (type: (typeof Role.cases.Standard.Type)['type']): Role => Role.cases.Standard.make({ type });

const single = (unit: Effect.Effect<Unit>): Effect.Effect<readonly Unit[]> => Effect.map(unit, Array.of);

const marks = (nodes: readonly (typeof Structure.Node.Type)[]): readonly (typeof Structure.Node.cases.Content.Type)[] => nodes.flatMap(Structure.Node.match({ Element: ({ kids }) => marks(kids), Content: (content) => [content], Object: () => [] }));

const tagged =
    ({ page, tag }: { readonly page: number; readonly tag: boolean }) =>
    (mcid: number, unit: Unit): readonly [number, { readonly segments: readonly { readonly open: Option.Option<string>; readonly lines: readonly (readonly Placed[])[] }[]; readonly elements: readonly (typeof Structure.Element.Type)[] }] => {
        const owned = tag && Option.isSome(unit.tag) && unit.lines.some(Array.isReadonlyArrayNonEmpty);
        const [next, kids] = Array.mapAccum(unit.kids, owned ? mcid + 1 : mcid, tagged({ page, tag }));
        const inner = kids.flatMap(Struct.get('elements'));
        return [
            next,
            {
                segments: [
                    {
                        open: unit.tag.pipe(
                            Option.match({
                                onNone: () => Option.some('/Artifact BMC').pipe(Option.filter(() => tag)),
                                onSome: ({ name }) => Option.some(`/${name} <</MCID ${mcid}>> BDC`).pipe(Option.filter(() => owned)),
                            }),
                        ),
                        lines: unit.lines,
                    },
                    ...kids.flatMap(Struct.get('segments')),
                ],
                elements: unit.tag.pipe(
                    Option.filter(() => tag && (owned || Array.isReadonlyArrayNonEmpty(inner))),
                    Option.match({
                        onNone: () => inner,
                        onSome: ({ role, name, alt, attributes }) => [Structure.Element.make({ ...BARE, role: Option.some(role), name, alt, attributes, kids: [...(owned ? [Structure.Node.cases.Content.make({ page, mcid, stream: Option.none() })] : []), ...inner] })],
                    }),
                ),
            },
        ];
    };

const write = Effect.fn('TextLayer.write')(function* (document: PDFDocument, index: number, options: typeof Options.Encoded) {
    const { recognition, resolution, box, tag } = yield* Schema.decodeEffect(Options)(options);
    const subject = `page ${index + 1} text layer`;
    const mupdf = yield* Document.mupdf;
    const page = yield* Document.page(document, index);
    const found = (yield* Text.extract({ document, index })).words().flatMap(({ characters }) => characters.map(({ quad }) => quad.bounds()));
    const tree = tag ? yield* Structure.read(document) : Option.none();
    const held = Option.match(tree, { onNone: () => [], onSome: marks }).filter((mark) => mark.page === index && Option.isNone(mark.stream));
    const { minX, minY } = Document.box.get(page.getBounds(box));
    const scale = Length.to({ _tag: 'Absolute', value: 1 / resolution, unit: 'in' }, 'pt');
    const [a, b, c, d, e, f] = mupdf.Matrix.invert(page.getTransform());
    const place = ({ words }: typeof Recognition.Line.Type): readonly Placed[] =>
        words.flatMap(({ text, quad }) => {
            const corners = Record.map(Struct.pick(quad, Struct.keys(Quad.fields)), ({ x, y }) => Point.of(minX + x * scale, minY + y * scale));
            const bounds = Quad.make(corners).bounds();
            return found.some((other) => Option.exists(bounds.intersect(other), ({ area }) => area > 0)) || bounds.isEmpty
                ? []
                : Array.match(Array.sortWith(Recognition.graphemes(text), Struct.get('slot'), Order.Number).map(Struct.get('text')), {
                      onEmpty: () => [],
                      onNonEmpty: (glyphs) => [{ glyphs, corners: Record.map(corners, ({ x, y }) => Point.of(a * x + c * y + e, b * x + d * y + f)) }],
                  });
        });
    const unit = ({
        role,
        lines = [],
        kids = [],
        alt = Option.none(),
        attributes = [],
    }: {
        readonly role: Role;
        readonly lines?: readonly (typeof Recognition.Line.Type)[];
        readonly kids?: readonly Unit[];
        readonly alt?: Option.Option<string>;
        readonly attributes?: readonly (typeof Structure.Attribute.Type)[];
    }): Effect.Effect<Unit> =>
        Schema.encodeEffect(Role.Name)(role).pipe(
            Effect.orDie,
            Effect.map((name) => ({ tag: Option.some({ role, name, alt, attributes }), lines: lines.map(place), kids })),
        );
    const [, ranked] = Array.mapAccum(
        recognition.blocks,
        tree.pipe(
            Option.flatMap((roots) => Array.last(Array.getSomes(Optic.getAll(Structure.elements)(roots).map(({ role }) => role.pipe(Option.filter(Role.guards.Heading), Option.map(Struct.get('level'))))))),
            Option.getOrElse(() => 0),
        ),
        (previous, block) => {
            const level = Recognition.Block.guards.Heading(block) ? Math.min(block.level, previous + 1) : previous;
            return [Recognition.Block.guards.Heading(block) && block.lines.some((line) => Array.isReadonlyArrayNonEmpty(place(line))) ? level : previous, { block, level }] as const;
        },
    );
    const built = yield* Effect.forEach(ranked, ({ block, level }) =>
        Recognition.Block.matchOrElse(
            block,
            {
                Heading: ({ lines }) => single(unit({ role: Role.cases.Heading.make({ level }), lines })),
                Artifact: ({ lines }) => Effect.succeed([{ tag: Option.none(), lines: lines.map(place), kids: [] }]),
                List: ({ items: listed }) =>
                    Effect.forEach(listed, (lines) => Effect.flatMap(unit({ role: standard('LBody'), lines }), (body) => unit({ role: standard('LI'), kids: [body] }))).pipe(
                        Effect.flatMap((kids) => unit({ role: standard('L'), kids })),
                        single,
                    ),
                Table: ({ cells }) =>
                    Effect.forEach(
                        Array.match(Array.sort(cells, Order.Struct({ row: Order.Number, column: Order.Number })), {
                            onEmpty: (): readonly (readonly (typeof Recognition.Cell.Type)[])[] => [],
                            onNonEmpty: Array.groupWith((next, head) => next.row === head.row),
                        }),
                        (row) =>
                            Effect.forEach(row, ({ header, rowSpan, columnSpan, lines }) => {
                                const values = Record.getSomes<string, typeof Structure.Value.Type>({
                                    Scope: Option.some(Structure.Name.make({ name: 'Column' })).pipe(Option.filter(() => header)),
                                    RowSpan: Option.liftPredicate(rowSpan, (span) => span > 1),
                                    ColSpan: Option.liftPredicate(columnSpan, (span) => span > 1),
                                });
                                return unit({ role: standard(header ? 'TH' : 'TD'), lines, attributes: Record.isEmptyRecord(values) ? [] : [Structure.Attribute.make({ owner: 'Table', values })] });
                            }).pipe(Effect.flatMap((kids) => unit({ role: standard('TR'), kids }))),
                    ).pipe(
                        Effect.flatMap((kids) => unit({ role: standard('Table'), kids })),
                        single,
                    ),
                Formula: ({ latex, lines }) => single(unit({ role: standard('Formula'), lines, alt: latex })),
            },
            ({ lines }) => single(unit({ role: standard('P'), lines })),
        ),
    ).pipe(Effect.map(Array.flatten));
    const [, laid] = Array.mapAccum(
        built,
        Array.reduce(held, 0, (next, { mcid }) => Math.max(next, mcid + 1)),
        tagged({ page: index, tag }),
    );
    const segments = laid.flatMap(Struct.get('segments')).filter(({ lines }) => lines.some(Array.isReadonlyArrayNonEmpty));
    const words = Array.reduce(segments, 0, (count, { lines }) => Array.reduce(lines, count, (sum, line) => sum + line.length));
    yield* Effect.when(
        Effect.gen(function* () {
            const wanted = new Set(segments.flatMap(({ lines }) => lines.flatMap((line) => [...line.flatMap(Struct.get('glyphs')), ...(line.length > 1 ? [SPACE] : [])])));
            const fonts = Array.dedupeWith(
                Document.indices(document).flatMap((at) => entries(document.findPage(at).getInheritable('Resources').get('Font')).map(([, font]) => font)),
                same,
            ).flatMap((font) => {
                const [start, ...names] = items(font.get('Encoding', 'Differences'));
                const shared = new Set(entries(font.get('CharProcs')).map(([, procedure]) => procedure.asIndirect())).size === 1;
                const zero = Option.exists(Option.fromUndefinedOr(start), (first) => first.isNumber() && first.asNumber() === 0);
                return Option.all(names.map((name) => (name.isName() ? Schema.decodeOption(GlyphName)(name.asName()) : Option.none()))).pipe(
                    Option.filter((glyphs) => Array.isReadonlyArrayNonEmpty(glyphs) && shared && zero),
                    Option.map((glyphs) => ({ font, glyphs })),
                    Option.toArray,
                );
            });
            const known = new Set(fonts.flatMap(Struct.get('glyphs')));
            const missing = [...wanted].filter((glyph) => !known.has(glyph));
            const partial = Array.last(fonts).pipe(Option.filter(({ glyphs }) => glyphs.length < CODES && Array.isReadonlyArrayNonEmpty(missing)));
            const [extending, rest] = Array.splitAt(missing, Option.match(partial, { onNone: () => 0, onSome: ({ glyphs }) => CODES - glyphs.length }));
            const changed = yield* Effect.forEach(
                [
                    ...partial.pipe(
                        Option.map(({ font, glyphs }) => ({ font: Option.some(font), glyphs: [...glyphs, ...extending] })),
                        Option.toArray,
                    ),
                    ...Array.chunksOf(rest, CODES).map((glyphs) => ({ font: Option.none<PDFObject>(), glyphs })),
                ],
                (entry) => Effect.forEach(entry.glyphs, (glyph) => Schema.encodeEffect(GlyphName)(glyph)).pipe(Effect.map((names) => ({ ...entry, names }))),
            ).pipe(Effect.orDie);
            const glyphs = yield* Effect.try({
                try: () => {
                    const written = Array.match(changed, {
                        onEmpty: (): readonly { readonly font: PDFObject; readonly glyphs: readonly string[] }[] => [],
                        onNonEmpty: (fresh) => {
                            const procedure = Array.head(fonts).pipe(
                                Option.flatMap(({ font }) => Array.head(entries(font.get('CharProcs')))),
                                Option.match({ onNone: () => document.addStream(`${UNIT} 0 d0`, {}), onSome: ([, stream]) => stream }),
                            );
                            return fresh.map(({ font, glyphs: allocated, names }) => {
                                const target = Option.getOrElse(font, () =>
                                    document.addObject({
                                        Type: 'Font',
                                        Subtype: 'Type3',
                                        Name: RESOURCE,
                                        FontBBox: [0, 0, UNIT, UNIT],
                                        FontMatrix: [UNIT, 0, 0, UNIT, 0, 0],
                                        FontDescriptor: document.addObject({ Type: 'FontDescriptor', FontName: RESOURCE, Flags: SYMBOLIC, FontBBox: [0, 0, UNIT, UNIT], ItalicAngle: 0, Ascent: UNIT, Descent: 0, CapHeight: UNIT, StemV: 0 }),
                                        Resources: {},
                                    }),
                                );
                                target.put(
                                    'CharProcs',
                                    Record.fromIterableWith(names, (name) => [name, procedure]),
                                );
                                target.put('Encoding', { Type: 'Encoding', Differences: [0, ...names.map((name) => document.newName(name))] });
                                target.put('FirstChar', 0);
                                target.put('LastChar', allocated.length - 1);
                                target.put(
                                    'Widths',
                                    allocated.map(() => UNIT),
                                );
                                target.put(
                                    'ToUnicode',
                                    document.addStream(
                                        [
                                            '/CIDInit /ProcSet findresource begin',
                                            '12 dict begin',
                                            'begincmap',
                                            '/CIDSystemInfo << /Registry (Adobe) /Ordering (UCS) /Supplement 0 >> def',
                                            '/CMapName /Adobe-Identity-UCS def',
                                            '/CMapType 2 def',
                                            '1 begincodespacerange',
                                            `<${(0).toString(16).padStart(HEX, '0')}> <${(CODES - 1).toString(16)}>`,
                                            'endcodespacerange',
                                            ...Array.chunksOf(
                                                allocated.map(
                                                    (glyph, code) =>
                                                        `<${code.toString(16).padStart(HEX, '0')}> <${Array.makeBy(glyph.length, (position) =>
                                                            glyph
                                                                .charCodeAt(position)
                                                                .toString(16)
                                                                .padStart(HEX * 2, '0'),
                                                        ).join('')}>`,
                                                ),
                                                100,
                                            ).flatMap((chunk) => [`${chunk.length} beginbfchar`, ...chunk, 'endbfchar']),
                                            'endcmap',
                                            'CMapName currentdict /CMap defineresource pop',
                                            'end',
                                            'end',
                                        ].join('\n'),
                                        {},
                                    ),
                                );
                                return { font: target, glyphs: allocated };
                            });
                        },
                    });
                    const dictionary = nested(nested(page.getObject(), 'Resources'), 'Font');
                    const present = entries(dictionary);
                    const [kept, fresh] = Array.partition(
                        [...fonts.filter(({ font }) => !written.some((entry) => same(entry.font, font))), ...written].filter((entry) => entry.glyphs.some((glyph) => wanted.has(glyph))),
                        (entry) =>
                            Option.match(
                                Array.findFirst(present, ([, value]) => same(value, entry.font)),
                                { onNone: () => Result.fail(entry), onSome: ([resource]) => Result.succeed({ ...entry, resource }) },
                            ),
                    );
                    return new Map(
                        [
                            ...kept,
                            ...Array.zipWith(
                                fresh,
                                Array.makeBy(present.length + fresh.length, (at) => `${RESOURCE}${at}`).filter((name) => !present.some(([key]) => key === name)),
                                (entry, resource) => {
                                    dictionary.put(resource, entry.font);
                                    return { ...entry, resource };
                                },
                            ),
                        ].flatMap((entry) => entry.glyphs.map((glyph, code) => [glyph, { resource: entry.resource, code }] as const)),
                    );
                },
                catch: PdfError.of(ENGINE, 'glyphless font'),
            });
            const run = (texts: Array.NonEmptyReadonlyArray<string>, size: number) =>
                Effect.forEach(texts, (text) => Effect.fromNullishOr(glyphs.get(text))).pipe(
                    Effect.map((resolved) => Array.groupWith(resolved, (next, head) => next.resource === head.resource).map((group) => `/${Array.headNonEmpty(group).resource} ${number(size)} Tf <${group.map(({ code }) => code.toString(16).padStart(HEX, '0')).join('')}> Tj`)),
                );
            const content = yield* Effect.forEach(segments, ({ open, lines }) =>
                Effect.forEach(lines, (line) =>
                    Effect.forEach(line, ({ glyphs: texts, corners }, at) => {
                        const width = Point.distance(corners.lowerLeft, corners.lowerRight);
                        const size = Point.distance(corners.lowerLeft, corners.upperLeft);
                        const along = Point.scale(Point.subtract(corners.lowerRight, corners.lowerLeft), 1 / width);
                        const gap = Array.get(line, at + 1).pipe(Option.map((next) => Math.max(Point.dot(Point.subtract(next.corners.lowerLeft, corners.lowerRight), along), 0)));
                        return Effect.all({
                            shown: run(texts, size),
                            space: gap.pipe(
                                Option.map((distance) => Effect.map(run([SPACE], size), (spaced) => [`${number((PERCENT * distance) / size)} Tz`, ...spaced])),
                                Effect.transposeOption,
                            ),
                        }).pipe(
                            Effect.map(({ shown, space }) => [
                                `${[...Point.toTuple(along), ...Point.toTuple(Point.scale(Point.subtract(corners.upperLeft, corners.lowerLeft), 1 / size)), ...Point.toTuple(corners.lowerLeft)].map(number).join(' ')} Tm`,
                                `${number((PERCENT * width) / (texts.length * size))} Tz`,
                                ...shown,
                                ...Option.getOrElse(space, () => []),
                            ]),
                        );
                    }),
                ).pipe(Effect.map((shown) => [...Option.toArray(open), 'BT', ...shown.flat().flat(), 'ET', ...open.pipe(Option.as('EMC'), Option.toArray)])),
            );
            const artifact = tag && !Array.isReadonlyArrayNonEmpty(held);
            yield* Effect.try({
                try: () => {
                    page.getObject().put('Contents', [document.addStream(artifact ? '/Artifact BMC q' : 'q', {}), ...items(page.getObject().get('Contents')), document.addStream(artifact ? 'Q EMC' : 'Q', {}), document.addStream(['q', '3 Tr', ...content.flat(), 'Q'].join('\n'), {})]);
                },
                catch: PdfError.of(ENGINE, subject),
            });
            const name = yield* Schema.encodeEffect(Role.Name)(DOCUMENT).pipe(Effect.orDie);
            yield* Option.liftPredicate(laid.flatMap(Struct.get('elements')), Array.isReadonlyArrayNonEmpty).pipe(
                Option.map((ours) =>
                    Structure.write(
                        document,
                        Option.match(tree, {
                            onNone: () => Array.of(Structure.Element.make({ ...BARE, role: Option.some(DOCUMENT), name, alt: Option.none(), attributes: [], kids: ours })),
                            onSome: (roots) =>
                                Option.match(
                                    Array.findFirstIndex(roots, ({ role }) => Option.exists(role, Equal.equals(DOCUMENT))),
                                    { onNone: () => Array.appendAll(roots, ours), onSome: (root) => Array.map(roots, (element, at) => (at === root ? Structure.Element.make({ ...element, kids: [...element.kids, ...ours] }) : element)) },
                                ),
                        }),
                    ),
                ),
                Effect.transposeOption,
            );
        }),
        Effect.succeed(words > 0),
    );
    return { words };
}, Effect.scoped);

const recognize = (document: PDFDocument, { resolution, languages, tag, pages }: { readonly resolution: number; readonly languages: readonly Intl.Locale[]; readonly tag: boolean; readonly pages?: readonly number[] }) =>
    Option.match(Option.fromUndefinedOr(pages), {
        onNone: () => Stream.fromIterable(Document.indices(document)).pipe(Stream.filterEffect((index) => Effect.map(Text.extract({ document, index }), (layout) => !String.isNonEmpty(layout.text().trim())))),
        onSome: Stream.fromIterable,
    }).pipe(
        Stream.mapEffect((page) =>
            Effect.gen(function* () {
                const pixmap = yield* Raster.render({ document, index: page }, { resolution, colorSpace: 'RGB' });
                const recognition = yield* Recognizer.use((recognizer) => Effect.flatMap(Raster.bitmap(pixmap), (bitmap) => recognizer.recognize(bitmap, { languages })));
                const { words } = yield* write(document, page, { recognition, resolution, tag });
                return { page, words };
            }).pipe(Effect.scoped),
        ),
    );

// --- [COMPOSITION] ---------------------------------------------------------------------

const TextLayer = { Options, write, recognize } as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { TextLayer };
