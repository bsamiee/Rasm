import { Length } from '@rasm/vector/primitives/length';
import { Point } from '@rasm/vector/primitives/point';
import { Quad } from '@rasm/vector/primitives/quad';
import { Array, Effect, Option, Order, Record, Result, Schema, SchemaTransformation, Stream, String, Struct } from 'effect';
import type { PDFDocument, PDFObject } from 'mupdf';
import { Raster } from '#/content/raster';
import { Text } from '#/content/text';
import { Document } from '#/document';
import { PdfError } from '#/errors';
import { Recognition } from '#/ocr/recognition';
import { Recognizer } from '#/ocr/recognizer';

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

class Options extends Schema.Opaque<Options>()(Schema.Struct({ recognition: Recognition, resolution: Raster.Options.fields.resolution, box: Schema.optionalKey(Document.Boundary) })) {}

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

const write = Effect.fn('TextLayer.write')(function* (document: PDFDocument, index: number, options: typeof Options.Encoded) {
    const { recognition, resolution, box } = yield* Schema.decodeEffect(Options)(options);
    const mupdf = yield* Document.mupdf;
    const page = yield* Document.page(document, index);
    const found = (yield* Text.extract({ document, index })).words().flatMap(({ characters }) => characters.map(({ quad }) => quad.bounds()));
    const { minX, minY } = Document.box.get(page.getBounds(box));
    const scale = Length.to({ _tag: 'Absolute', value: 1 / resolution, unit: 'in' }, 'pt');
    const [a, b, c, d, e, f] = mupdf.Matrix.invert(page.getTransform());
    const lines = recognition
        .lines()
        .map(({ words }) =>
            words.flatMap(({ text, quad }) => {
                const corners = Record.map(Struct.pick(quad, Struct.keys(Quad.fields)), ({ x, y }) => Point.of(minX + x * scale, minY + y * scale));
                const bounds = Quad.make(corners).bounds();
                return found.some((other) => Option.exists(bounds.intersect(other), ({ area }) => area > 0)) || bounds.isEmpty
                    ? []
                    : Array.match(Array.sortWith(Recognition.graphemes(text), Struct.get('slot'), Order.Number).map(Struct.get('text')), {
                          onEmpty: () => [],
                          onNonEmpty: (glyphs) => [{ glyphs, corners: Record.map(corners, ({ x, y }) => Point.of(a * x + c * y + e, b * x + d * y + f)) }],
                      });
            }),
        )
        .filter(Array.isReadonlyArrayNonEmpty);
    const words = lines.flat().length;
    yield* Effect.when(
        Effect.gen(function* () {
            const wanted = new Set(lines.flatMap((line) => [...line.flatMap(Struct.get('glyphs')), ...(line.length > 1 ? [SPACE] : [])]));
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
            const content = yield* Effect.forEach(
                lines.flatMap((line) => line.map((placed, at) => ({ ...placed, next: Array.get(line, at + 1) }))),
                ({ glyphs: texts, corners, next }) => {
                    const width = Point.distance(corners.lowerLeft, corners.lowerRight);
                    const size = Point.distance(corners.lowerLeft, corners.upperLeft);
                    const along = Point.scale(Point.subtract(corners.lowerRight, corners.lowerLeft), 1 / width);
                    const gap = Option.map(next, (following) => Math.max(Point.dot(Point.subtract(following.corners.lowerLeft, corners.lowerRight), along), 0));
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
                },
            );
            yield* Effect.try({
                try: () => {
                    page.getObject().put('Contents', [document.addStream('q', {}), ...items(page.getObject().get('Contents')), document.addStream('Q', {}), document.addStream(['q', '3 Tr', 'BT', ...content.flat(), 'ET', 'Q'].join('\n'), {})]);
                },
                catch: PdfError.of(ENGINE, `page ${index + 1} text layer`),
            });
        }),
        Effect.succeed(words > 0),
    );
    return { words };
}, Effect.scoped);

const recognize = (document: PDFDocument, { resolution, languages, pages }: { readonly resolution: number; readonly languages: readonly Intl.Locale[]; readonly pages?: readonly number[] }) =>
    Option.match(Option.fromUndefinedOr(pages), {
        onNone: () => Stream.fromIterable(Document.indices(document)).pipe(Stream.filterEffect((index) => Effect.map(Text.extract({ document, index }), (layout) => !String.isNonEmpty(layout.text().trim())))),
        onSome: Stream.fromIterable,
    }).pipe(
        Stream.mapEffect((page) =>
            Effect.gen(function* () {
                const pixmap = yield* Raster.render({ document, index: page }, { resolution, colorSpace: 'RGB' });
                const recognition = yield* Recognizer.use((recognizer) => Effect.flatMap(Raster.bitmap(pixmap), (bitmap) => recognizer.recognize(bitmap, { languages })));
                const { words } = yield* write(document, page, { recognition, resolution });
                return { page, words };
            }).pipe(Effect.scoped),
        ),
    );

// --- [COMPOSITION] ---------------------------------------------------------------------

const TextLayer = { Options, write, recognize } as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { TextLayer };
