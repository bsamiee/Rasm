import { Buffer } from 'node:buffer';
import { Box } from '@rasm/vector/primitives/box';
import { Point } from '@rasm/vector/primitives/point';
import { Quad } from '@rasm/vector/primitives/quad';
import { Context, type Duration, Effect, Layer, Match, Option, PlatformError, Predicate, Record, Result, Schema, SchemaTransformation, Semaphore, Stream } from 'effect';
import { SecureRandom } from 'effect/crypto';
import { Ffi, ffiLayer } from '#/ffi';
import { CoreFoundation, coreFoundationLayer } from '#/frameworks/core-foundation';
import { Notifications, notificationsLayer } from '#/notifications';
import { sdk } from '#/sdk';

// --- [TYPES] ---------------------------------------------------------------------------

type Image = { readonly data: Uint8ClampedArray; readonly width: number; readonly height: number };
type Options<Input> = Omit<Input, 'languages'> & { readonly languages: readonly Intl.Locale[]; readonly timeout?: Duration.Input };

// --- [CONSTANTS] -----------------------------------------------------------------------

const MODULE = '@rasm/darwin/frameworks/vision';

// --- [MODELS] --------------------------------------------------------------------------

const Pair = Schema.Tuple([Schema.Finite, Schema.Finite]);

const Corner = Pair.pipe(Schema.decodeTo(Point, SchemaTransformation.transform<Point, typeof Pair.Type>({ decode: Point.fromTuple, encode: Point.toTuple })));

const QuadSchema = Schema.Struct(Record.map(Quad.fields, () => Corner)).pipe(Schema.decodeTo(Quad));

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
);

const Unit = Schema.Finite.check(Schema.isBetween({ minimum: 0, maximum: 1 }));
const Geometry = { quad: Schema.optionalKey(QuadSchema), confidence: Schema.optionalKey(Unit) };
const Word = Schema.Struct({ text: Schema.String, ...Geometry });
const Line = Schema.Struct({
    ...Word.fields,
    words: Schema.Array(Word),
    alternatives: Schema.Struct({ text: Schema.String, confidence: Geometry.confidence }).pipe(Schema.Array, Schema.optionalKey),
    languages: Schema.Array(Schema.String),
    direction: Schema.optionalKey(Schema.String),
    shouldWrapToNextLine: Schema.optionalKey(Schema.Boolean),
});

const Text = Schema.Struct({
    transcript: Schema.String,
    bounds: Schema.optionalKey(Bounds),
    alignment: Schema.optionalKey(Schema.String),
    lines: Schema.Array(Line),
    words: Word.pipe(Schema.Array, Schema.optionalKey),
});

const Child = Schema.suspend((): Schema.Codec<DocumentContainer, unknown> => DocumentContainer);
const Span = Schema.Tuple([Schema.Natural, Schema.Natural]);

class DocumentContainer extends Schema.Opaque<DocumentContainer>()(
    Schema.Struct({
        bounds: Schema.optionalKey(Bounds),
        text: Text,
        title: Schema.optionalKey(Text),
        paragraphs: Schema.Array(Text),
        barcodes: Schema.Array(Schema.Struct({ symbology: Schema.String, payloadText: Schema.optionalKey(Schema.String), payloadData: Schema.optionalKey(Schema.String), quad: Geometry.quad })),
        lists: Schema.Array(
            Schema.Struct({
                bounds: Schema.optionalKey(Bounds),
                items: Schema.Array(Schema.Struct({ marker: Schema.String, markerType: Schema.optionalKey(Schema.String), transcript: Schema.String, content: Child })),
            }),
        ),
        tables: Schema.Array(
            Schema.Struct({
                bounds: Schema.optionalKey(Bounds),
                cells: Schema.Array(Schema.Struct({ rows: Span, columns: Span, content: Child })),
            }),
        ),
    }),
) {}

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

const decodeVisionReply = Schema.decodeEffect(Schema.fromJsonString(Schema.Unknown));
const isFailure = Schema.is(Failure);

const DocumentSuccess = Schema.Struct({ documents: Schema.Array(DocumentContainer) });
const TextSuccess = Schema.Array(Line);

const RequestFields = {
    languages: Schema.Array(Schema.String),
    words: Schema.Array(Schema.String),
    automaticallyDetectsLanguage: Schema.optionalKey(Schema.Boolean),
    usesLanguageCorrection: Schema.optionalKey(Schema.Boolean),
    regionOfInterest: Schema.optionalKey(Schema.Struct({ x: Unit, y: Unit, width: Unit, height: Unit })),
    orientation: Schema.optionalKey(Schema.Literals([1, 2, 3, 4, 5, 6, 7, 8])),
};

const DocumentRequest = Schema.fromJsonString(
    Schema.Struct({
        ...RequestFields,
        minimumTextHeightFraction: Unit.pipe(Schema.NullOr, Schema.optionalKey),
        maximumCandidateCount: Schema.optionalKey(Schema.Int.check(Schema.isGreaterThan(0))),
        detectsBarcodes: Schema.optionalKey(Schema.Boolean),
    }),
);

const TextRequest = Schema.fromJsonString(Schema.Struct({ ...RequestFields, minimumTextHeightFraction: Schema.optionalKey(Unit), level: Schema.Literals(['Accurate', 'Fast']) }));

// --- [SERVICES] ------------------------------------------------------------------------

class Vision extends Context.Service<Vision>()(MODULE, {
    make: Effect.gen(function* () {
        const [{ ffi, functions, symbols }, cf, notifications, admission, random] = yield* Effect.all([Ffi, CoreFoundation, Notifications, Semaphore.make(1), SecureRandom.SecureRandom]);
        const { darwin_vision_status_pending, darwin_vision_status_ready, darwin_vision_status_failed } = sdk.enumerations.darwin_vision_status;
        const recognize = <Success, Input>({ method, start, requestSchema, successSchema }: { readonly method: string; readonly start: Ffi['Service']['functions']['darwin_vision_text_start']; readonly requestSchema: Schema.Codec<Input, string>; readonly successSchema: Schema.Codec<Success, unknown> }) =>
            Effect.fnUntraced(
                function* (image: Image, input: Input, timeout: Duration.Input = '1 minute') {
                    const call = (syscall: string) => ({ module: MODULE, method, syscall });
                    const invalid = (description: string, cause?: unknown) => PlatformError.systemError({ _tag: 'InvalidData', ...call(start.name), description, cause });
                    const stack = yield* Ffi.scopedStack;
                    const space = yield* cf.adoptOrFail(stack, functions.CGColorSpaceCreateWithName(ffi.getUint64(symbols.kCGColorSpaceSRGB())), call('CGColorSpaceCreateWithName'));
                    const channels = Number(functions.CGColorSpaceGetNumberOfComponents(space)) + 1;
                    const bits = sdk.constants.CHAR_BIT * image.data.BYTES_PER_ELEMENT;
                    yield* Effect.fromResult(
                        Result.liftPredicate(
                            image,
                            ({ width, height, data }) => Number.isSafeInteger(width) && Number.isSafeInteger(height) && width > 0 && height > 0 && data.length === width * height * channels,
                            ({ width, height, data }) => PlatformError.badArgument({ module: MODULE, method, description: `${data.length} samples hold no ${width}x${height} image of ${channels} channels` }),
                        ),
                    );
                    const bytes = yield* cf.adoptOrFail(stack, functions.CFDataCreate(null, image.data, image.data.byteLength), call('CFDataCreate'));
                    const provider = yield* cf.adoptOrFail(stack, functions.CGDataProviderCreateWithCFData(bytes), call('CGDataProviderCreateWithCFData'));
                    const cgImage = yield* cf.adoptOrFail(stack, functions.CGImageCreate(image.width, image.height, bits, bits * channels, image.data.byteLength / image.height, space, sdk.constants.kCGImageAlphaLast, provider, null, 0, sdk.constants.kCGRenderingIntentDefault), call('CGImageCreate'));
                    const request = yield* Schema.encodeEffect(requestSchema)(input).pipe(Effect.mapError((cause) => PlatformError.badArgument({ module: MODULE, method, cause })));
                    const payload = Buffer.from(request, 'utf-8');
                    const name = `${MODULE}/${yield* random.uuidV7()}`;
                    const events = yield* notifications.watch([name]);
                    const job = yield* Effect.acquireRelease(Effect.sync(() => start(cgImage, payload, payload.byteLength, name)).pipe(Effect.filterOrFail(Predicate.isTruthy, () => PlatformError.systemError({ _tag: 'BadResource', ...call(start.name), description: 'could not start recognition' }))), (held) =>
                        Effect.sync(() => functions.darwin_vision_request_close(held)),
                    );
                    const result = new BigUint64Array(1);
                    const { status, owned } = yield* events.pipe(
                        Stream.map(() => ({ status: functions.darwin_vision_request_copy_result(job, result), owned: cf.adopt(stack, result[0] ?? 0n) })),
                        Stream.filter((read) => read.status !== darwin_vision_status_pending),
                        Stream.runHead,
                        Effect.flatMap(Effect.fromOption(() => invalid('recognition notification stream ended'))),
                        Effect.timeoutOrElse({ duration: timeout, orElse: () => Effect.fail(PlatformError.systemError({ _tag: 'TimedOut', ...call(start.name), description: 'recognition deadline elapsed' })) }),
                    );
                    const text = yield* Match.value(status).pipe(
                        Match.when(darwin_vision_status_ready, () =>
                            Effect.fromOption(
                                Option.flatMap(owned, (held) => Option.filter(cf.readValue(held), Predicate.isString)),
                                () => invalid('recognition result was not a string'),
                            ),
                        ),
                        Match.when(darwin_vision_status_failed, () => Effect.fail(invalid('could not encode recognition result or error'))),
                        Match.orElse((value) => Effect.fail(invalid(`invalid recognition status ${value}`))),
                    );
                    const parsed = yield* decodeVisionReply(text).pipe(Effect.mapError((cause) => invalid(cause.message, cause)));
                    return yield* Match.value(parsed).pipe(
                        Match.when(isFailure, ({ $error }) =>
                            Effect.fail(
                                Match.value($error.reason).pipe(
                                    Match.when('unsupported', () => PlatformError.badArgument({ module: MODULE, method, description: $error.message, cause: $error })),
                                    Match.whenOr('malformed', 'encoding', () => invalid($error.message, $error)),
                                    Match.when('vision', () => PlatformError.systemError({ _tag: 'Unknown', ...call(start.name), description: $error.message, cause: $error })),
                                    Match.exhaustive,
                                ),
                            ),
                        ),
                        Match.orElse((value) => Schema.decodeUnknownEffect(successSchema)(value).pipe(Effect.mapError((cause) => invalid(cause.message, cause)))),
                    );
                },
                Effect.scoped,
                (effect) => admission.withPermit(effect),
            );
        return {
            recognizeText: Effect.fn('Vision.recognizeText')((image: Image, { languages, timeout, ...options }: Options<typeof TextRequest.Type>) =>
                recognize({ method: 'recognizeText', start: functions.darwin_vision_text_start, requestSchema: TextRequest, successSchema: TextSuccess })(image, { ...options, languages: languages.map(({ baseName }) => baseName) }, timeout),
            ),
            recognizeDocument: Effect.fn('Vision.recognizeDocument')((image: Image, { languages, timeout, ...options }: Options<typeof DocumentRequest.Type>) =>
                recognize({ method: 'recognizeDocument', start: functions.darwin_vision_document_start, requestSchema: DocumentRequest, successSchema: DocumentSuccess })(image, { ...options, languages: languages.map(({ baseName }) => baseName) }, timeout),
            ),
        };
    }),
}) {}

// --- [COMPOSITION] ---------------------------------------------------------------------

const visionLayer = Layer.effect(Vision, Vision.make).pipe(Layer.provide([coreFoundationLayer, notificationsLayer, ffiLayer, SecureRandom.layerWebCrypto]));

// --- [EXPORTS] -------------------------------------------------------------------------

export { Vision, visionLayer };
