import { Buffer } from 'node:buffer';
import { Locale } from '@rasm/intl/locale';
import { Box } from '@rasm/vector/primitives/box';
import { Point } from '@rasm/vector/primitives/point';
import { Quad } from '@rasm/vector/primitives/quad';
import { Array, Context, type Duration, Effect, Layer, Match, Option, PlatformError, Predicate, Record, Schema, SchemaGetter, SchemaTransformation, Semaphore, Stream, Struct } from 'effect';
import { SecureRandom } from 'effect/crypto';
import { Ffi } from '#/ffi';
import { DarwinNotifications } from '#/notifications';
import { sdk } from '#/sdk';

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
const Line = Schema.Struct({ ...Word.fields, words: Schema.Array(Word), alternatives: Schema.optionalKey(Schema.Array(Word)), languages: Schema.Array(Schema.String), direction: Schema.optionalKey(Schema.String), isTitle: Schema.optionalKey(Schema.Boolean), shouldWrapToNextLine: Schema.optionalKey(Schema.Boolean) });

const Text = Schema.Struct({
    transcript: Schema.String,
    bounds: Bounds,
    alignment: Schema.optionalKey(Schema.String),
    lines: Schema.Array(Line),
    words: Schema.optionalKey(Line.fields.words),
    detectedData: Schema.Array(Schema.Struct({ text: Schema.optionalKey(Schema.String), details: Schema.Json, bounds: Bounds })).pipe(Schema.withDecodingDefaultKey(Effect.succeed([]))),
});

const Span = Schema.Tuple([Schema.Natural, Schema.Natural]);

const container = {
    bounds: Bounds,
    text: Text,
    title: Schema.optionalKey(Text),
    paragraphs: Schema.Array(Text),
    barcodes: Schema.Array(
        Schema.Struct({
            symbology: Schema.String,
            payloadText: Schema.optionalKey(Schema.String),
            payloadData: Schema.optionalKey(Schema.Uint8ArrayFromBase64),
            supplementalPayloadText: Schema.optionalKey(Schema.String),
            supplementalPayloadData: Schema.optionalKey(Schema.Uint8ArrayFromBase64),
            isGS1DataCarrier: Schema.optionalKey(Schema.Boolean),
            isColorInverted: Schema.optionalKey(Schema.Boolean),
            quad: Word.fields.quad,
        }),
    ),
};
interface Container extends Schema.Struct.Type<typeof container> {
    readonly lists: readonly { readonly bounds?: Box; readonly items: readonly { readonly marker: string; readonly markerType?: string; readonly transcript: string; readonly content: Container }[] }[];
    readonly tables: readonly { readonly bounds?: Box; readonly cells: readonly { readonly rows: typeof Span.Type; readonly columns: typeof Span.Type; readonly content: Container }[] }[];
}
const Child = Schema.suspend((): Schema.Codec<Container, unknown> => Container);
const Container: Schema.Codec<Container, unknown> = Schema.Struct({
    ...container,
    lists: Schema.Array(Schema.Struct({ bounds: Bounds, items: Schema.Array(Schema.Struct({ marker: Schema.String, markerType: Schema.optionalKey(Schema.String), transcript: Schema.String, content: Child })) })),
    tables: Schema.Array(Schema.Struct({ bounds: Bounds, cells: Schema.Array(Schema.Struct({ rows: Span, columns: Span, content: Child })) })),
});

const Failure = Schema.Struct({ $error: Schema.TaggedStruct('DarwinExportsError', { reason: Schema.Literals(['malformed', 'unsupported', 'cancelled', 'vision', 'encoding']), values: Schema.Array(Schema.String), message: Schema.String }) });

const Languages = Schema.Array(Schema.String).pipe(Schema.decodeTo(Schema.Array(Locale), { decode: SchemaGetter.forbidden(() => 'Requests are written, never read'), encode: SchemaGetter.transform(Array.map(({ baseName }) => baseName)) }));
const request = {
    languages: Languages,
    words: Schema.Array(Schema.String),
    automaticallyDetectsLanguage: Schema.optionalKey(Schema.Boolean),
    usesLanguageCorrection: Schema.optionalKey(Schema.Boolean),
    regionOfInterest: Schema.optionalKey(Schema.Struct(Struct.Record(['x', 'y', 'width', 'height'], Schema.Finite))),
    orientation: Schema.optionalKey(Schema.Literals([1, 2, 3, 4, 5, 6, 7, 8])),
    minimumTextHeightFraction: Schema.optionalKey(Schema.Finite),
    maximumCandidateCount: Schema.optionalKey(Schema.Int),
};
const TextRequest = Schema.Struct({ ...request, level: Schema.Literals(['Accurate', 'Fast']) });
const DocumentRequest = Schema.Struct({ ...request, detectsBarcodes: Schema.optionalKey(Schema.Boolean) });

class Vision extends Context.Service<Vision>()('@rasm/darwin/vision', {
    make: Effect.gen(function* () {
        const [{ ffi, functions, symbols, create, readCopied, readString }, notifications, admission] = yield* Effect.all([Ffi, DarwinNotifications, Semaphore.make(1)]);
        const module: string = Vision.key;
        const describe = Ffi.describeCall(module);
        const { darwin_vision_status_pending, darwin_vision_status_ready } = sdk.enumerations.darwin_vision_status;
        const recognize = <Options extends object, Reply>(method: string, start: typeof functions.darwin_vision_text_start, { defaults, request: requestSchema, reply: replySchema }: { readonly defaults: Options; readonly request: Schema.Codec<Options, unknown>; readonly reply: Schema.Codec<Reply, unknown> }) => {
            const called = describe(method, start);
            const invalid = (cause: string | Error) => Ffi.invalidError(called, cause);
            const badArgument = (reason: { readonly description?: string; readonly cause?: unknown }) => PlatformError.badArgument({ module, method, ...reason });
            const refuse = (error: (typeof Failure.Type)['$error']) => {
                const failure = { description: error.message, cause: error };
                return Match.value(error.reason).pipe(
                    Match.when('cancelled', () => Effect.interrupt),
                    Match.when('encoding', () => Effect.fail(PlatformError.systemError({ _tag: 'InvalidData', ...called, ...failure }))),
                    Match.when('vision', () => Effect.fail(PlatformError.systemError({ _tag: 'Unknown', ...called, ...failure }))),
                    Match.whenOr('unsupported', 'malformed', () => Effect.fail(badArgument(failure))),
                    Match.exhaustive,
                );
            };
            const encodeRequest = Schema.encodeEffect(Schema.fromJsonString(requestSchema));
            const decodeReply = Schema.decodeEffect(Schema.fromJsonString(Schema.Union([Failure, replySchema])));
            return Effect.fn(`Vision.${method}`)(
                function* ({ data, width, height }: { readonly data: Uint8ClampedArray; readonly width: number; readonly height: number }, options: Partial<Options> & { readonly timeout?: Duration.Input | undefined } = {}) {
                    const payload = Buffer.from(yield* encodeRequest({ ...defaults, ...Struct.omit(options, ['timeout']) }).pipe(Effect.mapError((cause) => badArgument({ cause }))));
                    const stack = yield* Ffi.scopedStack;
                    const space = yield* Effect.fromResult(create(stack, called, functions.CGColorSpaceCreateWithName, ffi.getUint64(symbols.kCGColorSpaceSRGB())));
                    const channels = Number(functions.CGColorSpaceGetNumberOfComponents(space)) + 1;
                    const isWhole = Number.isSafeInteger(width) && Number.isSafeInteger(height) && width > 0 && height > 0 && data.length === width * height * channels;
                    yield* isWhole ? Effect.void : Effect.fail(badArgument({ description: `${data.length} samples hold no ${width}x${height} image of ${channels} channels` }));
                    const bits = sdk.constants.CHAR_BIT * data.BYTES_PER_ELEMENT;
                    const bytes = yield* Effect.fromResult(create(stack, called, functions.CFDataCreate, null, data, data.byteLength));
                    const provider = yield* Effect.fromResult(create(stack, called, functions.CGDataProviderCreateWithCFData, bytes));
                    const image = yield* Effect.fromResult(create(stack, called, functions.CGImageCreate, width, height, bits, bits * channels, data.byteLength / height, space, sdk.constants.kCGImageAlphaLast, provider, null, 0, sdk.constants.kCGRenderingIntentDefault));
                    const name = `${module}/${SecureRandom.uuidV7Unsafe()}`;
                    const posted = yield* notifications.watch([name]);
                    const job = yield* Effect.acquireRelease(Effect.sync(() => start(image, payload, payload.byteLength, name)).pipe(Effect.filterOrFail(Predicate.isTruthy, () => PlatformError.systemError({ _tag: 'BadResource', ...called, description: 'could not start recognition' }))), (started) =>
                        Effect.sync(() => functions.darwin_vision_request_close(started)),
                    );
                    const result = new BigUint64Array(1);
                    const { status, text } = yield* posted.pipe(
                        Stream.mapEffect(() => Effect.sync(() => ({ status: functions.darwin_vision_request_copy_result(job, result), text: readCopied(result[0] ?? 0n, readString) }))),
                        Stream.filter((read) => read.status !== darwin_vision_status_pending),
                        Stream.runHead,
                        Effect.flatMap(Effect.fromOption(() => invalid('recognition notification stream ended'))),
                    );
                    const reply = yield* Effect.fromOption(
                        Option.filter(text, () => status === darwin_vision_status_ready),
                        () => invalid(`recognition ended with status ${status} and no reply`),
                    ).pipe(Effect.flatMap((json) => Effect.mapError(decodeReply(json), invalid)));
                    return yield* isFailure(reply) ? refuse(reply.$error) : Effect.succeed(reply);
                },
                Effect.scoped,
                (effect, ...[, options]) => Effect.timeoutOrElse(admission.withPermit(effect), { duration: options?.timeout ?? '1 minute', orElse: () => Effect.fail(PlatformError.systemError({ _tag: 'TimedOut', ...called, description: 'recognition deadline elapsed' })) }),
            );
        };
        return {
            recognizeText: recognize('recognizeText', functions.darwin_vision_text_start, { defaults: { languages: [], words: [], level: 'Accurate' }, request: TextRequest, reply: Schema.Array(Line) }),
            recognizeDocument: recognize('recognizeDocument', functions.darwin_vision_document_start, { defaults: { languages: [], words: [] }, request: DocumentRequest, reply: Schema.Struct({ documents: Schema.Array(Container) }) }),
        };
    }),
}) {
    static readonly Line = Line;
    static readonly Container = Container;
    static readonly layerNoDeps = Layer.effect(this, this.make);
    static readonly layer = this.layerNoDeps.pipe(Layer.provide([DarwinNotifications.layer, Ffi.layer]));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const isFailure = Schema.is(Failure);

// --- [EXPORTS] -------------------------------------------------------------------------

export { Vision };
