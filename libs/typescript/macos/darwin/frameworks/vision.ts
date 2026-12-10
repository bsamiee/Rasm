import { Box } from '@rasm/vector/primitives/box';
import { Point } from '@rasm/vector/primitives/point';
import { Quad } from '@rasm/vector/primitives/quad';
import { Context, Effect, Layer, Match, Option, PlatformError, Predicate, Record, Schema, SchemaTransformation } from 'effect';
import { Ffi } from '#/ffi';
import { CoreFoundation } from '#/frameworks/core-foundation';
import { sdk } from '#/sdk';

// --- [TYPES] ---------------------------------------------------------------------------

type Image = { readonly data: Uint8ClampedArray; readonly width: number; readonly height: number };

// --- [CONSTANTS] -----------------------------------------------------------------------

const MODULE = '@rasm/darwin/frameworks/vision';

// --- [MODELS] --------------------------------------------------------------------------

const Pair = Schema.Tuple([Schema.Finite, Schema.Finite]);

const Corner = Pair.pipe(Schema.decodeTo(Point, SchemaTransformation.transform<Point, typeof Pair.Type>({ decode: Point.fromTuple, encode: Point.toTuple })));

const QuadSchema = Schema.Struct(Record.map(Quad.fields, () => Corner)).pipe(Schema.decodeTo(Quad));

const Word = Schema.Struct({ text: Schema.NonEmptyString, quad: QuadSchema });

const Line = Schema.Struct({ words: Schema.NonEmptyArray(Word), confidence: Schema.Finite });

const Span = Schema.Tuple([Schema.Int, Schema.Int]);

const Cell = Schema.Struct({
    rows: Span,
    columns: Span,
    bounds: Schema.Tuple([Pair, Pair]).pipe(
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
    ),
    lines: Schema.Array(Line),
});

const Block = Schema.TaggedUnion({
    title: { lines: Schema.Array(Line) },
    paragraph: { lines: Schema.Array(Line) },
    list: { items: Line.pipe(Schema.Array, Schema.Array) },
    table: { cells: Schema.Array(Cell) },
});

const Failure = Schema.Struct({
    $error: Schema.TaggedStruct('DarwinExportsError', {
        subject: Schema.String,
        reason: Schema.Literals(['malformed', 'unsupported', 'vision', 'encoding']),
        values: Schema.Array(Schema.String),
        message: Schema.String,
        recoverySuggestion: Schema.optionalKey(Schema.String),
        cause: Schema.optionalKey(Schema.Unknown),
    }),
});

const Json = Schema.fromJsonString(Schema.Unknown);

const DocumentSuccess = Schema.Struct({ blocks: Schema.Array(Block) });

const TextLine = Schema.Struct({ text: Schema.String, confidence: Schema.Finite, quad: QuadSchema, words: Schema.Array(Word) });

const TextSuccess = Schema.Array(TextLine);

const RecognitionLevel = Schema.Literals(['Accurate', 'Fast']);

const DocumentRequest = Schema.fromJsonString(Schema.Struct({ languages: Schema.Array(Schema.String), words: Schema.Array(Schema.String) }));

const TextRequest = Schema.fromJsonString(Schema.Struct({ languages: Schema.Array(Schema.String), words: Schema.Array(Schema.String), level: RecognitionLevel }));

// --- [SERVICES] ------------------------------------------------------------------------

class Vision extends Context.Service<Vision>()(MODULE, {
    make: Effect.gen(function* () {
        const [{ ffi, functions, symbols }, cf] = yield* Effect.all([Ffi, CoreFoundation]);
        const recognize = <Success, Input>({
            method,
            syscall,
            requestSchema,
            successSchema,
            run,
        }: {
            readonly method: string;
            readonly syscall: string;
            readonly requestSchema: Schema.Codec<Input, string>;
            readonly successSchema: Schema.Codec<Success, unknown>;
            readonly run: (image: bigint, request: string) => bigint;
        }) =>
            Effect.fnUntraced(function* (image: Image, input: Input) {
                const stack = yield* Ffi.scopedStack;
                const space = yield* cf.adoptOrFail(stack, functions.CGColorSpaceCreateWithName(ffi.getUint64(symbols.kCGColorSpaceSRGB())), { module: MODULE, method, syscall: 'CGColorSpaceCreateWithName' });
                const channels = Number(functions.CGColorSpaceGetNumberOfComponents(space)) + 1;
                const bits = sdk.constants.CHAR_BIT * image.data.BYTES_PER_ELEMENT;
                yield* Effect.succeed(image).pipe(
                    Effect.filterOrFail(
                        ({ data, width, height }) => width > 0 && height > 0 && data.length === width * height * channels,
                        ({ data, width, height }) => PlatformError.badArgument({ module: MODULE, method, description: `${data.length} samples hold no ${width}x${height} image of ${channels} channels` }),
                    ),
                );
                const provider = yield* cf.adoptOrFail(stack, functions.CGDataProviderCreateWithData(null, image.data, image.data.byteLength, null), { module: MODULE, method, syscall: 'CGDataProviderCreateWithData' });
                const cgImage = yield* cf.adoptOrFail(stack, functions.CGImageCreate(image.width, image.height, bits, bits * channels, image.data.byteLength / image.height, space, sdk.constants.kCGImageAlphaLast, provider, null, 0, sdk.constants.kCGRenderingIntentDefault), {
                    module: MODULE,
                    method,
                    syscall: 'CGImageCreate',
                });
                const request = yield* Schema.encodeEffect(requestSchema)(input).pipe(Effect.orDie);
                const failed = (description: string): PlatformError.PlatformError => PlatformError.systemError({ _tag: 'Unknown', module: MODULE, method, syscall, description });
                const decode = (cause: Schema.SchemaError): PlatformError.PlatformError => PlatformError.systemError({ _tag: 'InvalidData', module: MODULE, method, syscall, description: cause.message, cause });
                const parsed = yield* cf.adoptOrFail(stack, run(cgImage, request), { module: MODULE, method, syscall }).pipe(
                    Effect.flatMap((held) => Effect.fromOption(Option.filter(cf.readValue(held), Predicate.isString), () => failed('returned no string'))),
                    Effect.flatMap((text) => Schema.decodeEffect(Json)(text).pipe(Effect.mapError(decode))),
                );
                return yield* Match.value(parsed).pipe(
                    Match.when(Schema.is(Failure), ({ $error }) =>
                        Effect.fail(
                            Match.value($error.reason).pipe(
                                Match.when('unsupported', () => PlatformError.badArgument({ module: MODULE, method, description: $error.message })),
                                Match.orElse(() => failed($error.message)),
                            ),
                        ),
                    ),
                    Match.orElse((value) => Schema.decodeUnknownEffect(successSchema)(value).pipe(Effect.mapError(decode))),
                );
            }, Effect.scoped);
        return {
            recognizeText: Effect.fn('Vision.recognizeText')((image: Image, { languages, words, level }: { readonly languages: readonly Intl.Locale[]; readonly words: readonly string[]; readonly level: typeof RecognitionLevel.Type }) =>
                recognize({ method: 'recognizeText', syscall: 'rasm_recognize_text', requestSchema: TextRequest, successSchema: TextSuccess, run: functions.rasm_recognize_text })(image, { languages: languages.map(({ baseName }) => baseName), words, level }),
            ),
            recognizeDocument: Effect.fn('Vision.recognizeDocument')((image: Image, { languages, words }: { readonly languages: readonly Intl.Locale[]; readonly words: readonly string[] }) =>
                recognize({ method: 'recognizeDocument', syscall: 'rasm_recognize_document', requestSchema: DocumentRequest, successSchema: DocumentSuccess, run: functions.rasm_recognize_document })(image, { languages: languages.map(({ baseName }) => baseName), words }),
            ),
        };
    }),
}) {
    static readonly layer = Layer.effect(this, this.make).pipe(Layer.provide([CoreFoundation.layer, Ffi.layer]));
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Vision };
