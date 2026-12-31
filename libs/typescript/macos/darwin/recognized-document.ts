import { Box } from '@rasm/vector/primitives/box';
import { Point } from '@rasm/vector/primitives/point';
import { Quad } from '@rasm/vector/primitives/quad';
import { Record, Schema, SchemaTransformation, Struct } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

const Pair = Schema.Tuple([Schema.Finite, Schema.Finite]);
const Corner = Pair.pipe(Schema.decodeTo(Point, SchemaTransformation.transform<Point, typeof Pair.Type>({ decode: Point.fromTuple, encode: Point.toTuple })));
const Corners = Schema.Struct(Record.map(Quad.fields, () => Corner)).pipe(Schema.decodeTo(Quad));

const Bounds = Schema.Tuple([Pair, Pair]).pipe(
    Schema.decodeTo(
        Box,
        SchemaTransformation.transform({
            decode: ([[x, y], [width, height]]) => ({ x, y, width, height }),
            encode: ({ x, y, width, height }) =>
                [
                    [x, y],
                    [width, height],
                ] as const,
        }),
    ),
    Schema.optionalKey,
);

const Word = Schema.Struct({ text: Schema.String, quad: Schema.optionalKey(Corners), confidence: Schema.optionalKey(Schema.Finite.check(Schema.isBetween({ minimum: 0, maximum: 1 }))) });
const Line = Schema.Struct({ ...Word.fields, words: Schema.Array(Word), alternatives: Schema.optionalKey(Schema.Array(Word)), languages: Schema.Array(Schema.String), direction: Schema.optionalKey(Schema.String), ...Struct.Record(['isTitle', 'shouldWrapToNextLine'], Schema.optionalKey(Schema.Boolean)) });

const Text = Schema.Struct({
    transcript: Schema.String,
    bounds: Bounds,
    alignment: Schema.optionalKey(Schema.String),
    lines: Schema.Array(Line),
    words: Schema.optionalKey(Line.fields.words),
    detectedData: Schema.optionalKey(Schema.Array(Schema.Struct({ text: Schema.optionalKey(Schema.String), details: Schema.Json, bounds: Bounds }))),
});

const Span = Schema.Tuple([Schema.Natural, Schema.Natural]).check(Schema.makeFilter(([first, last]) => first <= last && Number.isSafeInteger(last - first + 1), { expected: 'ordered inclusive range with a safe integer length' }));
const Content = Schema.suspend((): Schema.Codec<RecognizedDocument, unknown> => RecognizedDocument);

class RecognizedDocument extends Schema.Opaque<RecognizedDocument>()(
    Schema.Struct({
        bounds: Bounds,
        text: Text,
        title: Schema.optionalKey(Text),
        paragraphs: Schema.Array(Text),
        barcodes: Schema.Array(
            Schema.Struct({
                symbology: Schema.String,
                ...Struct.Record(['payloadText', 'supplementalPayloadText', 'supplementalCompositeType'], Schema.optionalKey(Schema.String)),
                ...Struct.Record(['payloadData', 'supplementalPayloadData'], Schema.optionalKey(Schema.Uint8ArrayFromBase64)),
                ...Struct.Record(['isGS1DataCarrier', 'isColorInverted'], Schema.optionalKey(Schema.Boolean)),
                ...Struct.pick(Word.fields, ['quad', 'confidence']),
            }),
        ),
        unexpandedListIndices: Schema.optionalKey(Schema.Array(Schema.Natural)),
        lists: Schema.Array(Schema.Struct({ bounds: Bounds, items: Schema.Array(Schema.Struct({ marker: Schema.String, markerType: Schema.optionalKey(Schema.String), transcript: Schema.String, content: Content })) })),
        tables: Schema.Array(Schema.Struct({ bounds: Bounds, cells: Schema.Array(Schema.Struct({ rows: Span, columns: Span, content: Content })) })),
    }),
) {
    static readonly Line = Line;
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { RecognizedDocument };
