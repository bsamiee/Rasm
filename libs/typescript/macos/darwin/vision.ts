import { Buffer } from 'node:buffer';
import { Locale } from '@rasm/intl/locale';
import { Array, Context, type Duration, Effect, Layer, Match, Option, PlatformError, Schema, SchemaGetter, Semaphore, Stream, Struct } from 'effect';
import { Ffi } from '#/ffi';
import { RecognizedDocument } from '#/recognized-document';
import { sdk } from '#/sdk';

// --- [TYPES] ---------------------------------------------------------------------------

const Failure = Schema.Struct({
    $error: Schema.TaggedStruct('DarwinExportsError', { reason: Schema.Literals(['malformed', 'unsupported', 'cancelled', 'vision', 'encoding']), values: Schema.Array(Schema.String), message: Schema.String, recoverySuggestion: Schema.optionalKey(Schema.String), cause: Schema.optionalKey(Schema.Json) }),
});

const Languages = Schema.Array(Schema.String).pipe(Schema.decodeTo(Schema.Array(Locale), { decode: SchemaGetter.forbidden(() => 'Requests are written, never read'), encode: SchemaGetter.transform(Array.map(({ baseName }) => baseName)) }));

const requestFields = {
    languages: Languages,
    words: Schema.Array(Schema.String),
    ...Struct.Record(['automaticallyDetectsLanguage', 'usesLanguageCorrection'], Schema.optionalKey(Schema.Boolean)),
    regionOfInterest: Schema.optionalKey(Schema.Struct(Struct.Record(['x', 'y', 'width', 'height'], Schema.Finite))),
    orientation: Schema.optionalKey(Schema.Literals([1, 2, 3, 4, 5, 6, 7, 8])),
    minimumTextHeightFraction: Schema.optionalKey(Schema.Finite),
    maximumCandidateCount: Schema.optionalKey(Schema.Int),
};

const TextRequest = Schema.Struct({ ...requestFields, level: Schema.Literals(['Accurate', 'Fast']) });
const DocumentRequest = Schema.Struct({ ...requestFields, ...Struct.Record(['detectsBarcodes', 'coalesceCompositeSymbologies', 'detectsData'], Schema.optionalKey(Schema.Boolean)), barcodeSymbologies: Schema.optionalKey(Schema.Array(RecognizedDocument.fields.barcodes.value.fields.symbology)) });

class Vision extends Context.Service<Vision>()('@rasm/darwin/vision', {
    make: Effect.gen(function* () {
        const [{ ffi, functions, symbols, checkErrno, create, readCopied, readUtf8 }, admission] = yield* Effect.all([Ffi, Semaphore.make(1)]);
        const module: string = Vision.key;
        const describe = Ffi.describeCall(module);
        const { darwin_vision_status_ready } = sdk.enumerations.darwin_vision_status;
        const recognize = <Options extends object, Reply extends object>(method: string, start: typeof functions.darwin_vision_text_start, { defaults, request, reply }: { readonly defaults: NoInfer<Options>; readonly request: Schema.Codec<Options, unknown>; readonly reply: Schema.Codec<Reply, unknown> }) => {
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
            const encodeRequest = Schema.encodeEffect(Schema.fromJsonString(request));
            const decodeReply = Schema.decodeEffect(Schema.fromJsonString(Schema.Union([Failure, reply])));
            return Effect.fn(`Vision.${method}`)(
                function* ({ data, width, height }: { readonly data: Uint8ClampedArray; readonly width: number; readonly height: number }, options: Partial<Options> & { readonly timeout?: Duration.Input | undefined } = {}) {
                    const payload = Buffer.from(yield* encodeRequest({ ...defaults, ...Struct.omit(options, ['timeout']) }).pipe(Effect.mapError((cause) => badArgument({ cause }))));
                    const stack = yield* Ffi.scopedStack;
                    const space = yield* Effect.fromResult(create(stack, called, functions.CGColorSpaceCreateWithName, ffi.getUint64(symbols.kCGColorSpaceSRGB())));
                    const channels = Number(functions.CGColorSpaceGetNumberOfComponents(space)) + 1;
                    const isWhole = Number.isSafeInteger(width) && Number.isSafeInteger(height) && width > 0 && height > 0 && data.length === width * height * channels;
                    yield* isWhole ? Effect.void : Effect.fail(badArgument({ description: `${data.length} samples hold no ${width}x${height} image of ${channels} channels` }));
                    const bits = sdk.constants.CHAR_BIT * data.BYTES_PER_ELEMENT;
                    const pixels = yield* Effect.fromResult(create(stack, called, functions.CFDataCreate, null, data, data.byteLength));
                    const provider = yield* Effect.fromResult(create(stack, called, functions.CGDataProviderCreateWithCFData, pixels));
                    const image = yield* Effect.fromResult(create(stack, called, functions.CGImageCreate, width, height, bits, bits * channels, data.byteLength / height, space, sdk.constants.kCGImageAlphaLast, provider, null, 0, sdk.constants.kCGRenderingIntentDefault));
                    const completion = Int32Array.of(-1);
                    const started = checkErrno(
                        called,
                        () => start(image, payload, payload.byteLength, completion),
                        (handle) => handle === 0n,
                    );
                    const { job, bytes } = yield* Ffi.readDescriptor(
                        called,
                        Effect.map(started, (handle) => ({ job: stack.adopt(handle, functions.darwin_vision_request_close), fd: completion[0] ?? -1 })),
                    );
                    yield* Stream.runDrain(bytes);
                    const result = new BigUint64Array(1);
                    const status = functions.darwin_vision_request_copy_data(job, result);
                    const text = readCopied(result[0] ?? 0n, (replyData) => (status === darwin_vision_status_ready ? readUtf8(replyData) : Option.none()));
                    const json = yield* Effect.fromOption(text, () => invalid(`recognition returned no readable reply after EOF (status ${status})`));
                    const response = yield* Effect.mapError(decodeReply(json), invalid);
                    return yield* '$error' in response ? refuse(response.$error) : Effect.succeed(response);
                },
                Effect.scoped,
                (effect, ...[, options]) => Effect.timeoutOrElse(admission.withPermit(effect), { duration: options?.timeout ?? '1 minute', orElse: () => Effect.fail(PlatformError.systemError({ _tag: 'TimedOut', ...called, description: 'recognition deadline elapsed' })) }),
            );
        };
        const vocabulary = { languages: [], words: [] };
        return {
            recognizeText: recognize('recognizeText', functions.darwin_vision_text_start, { defaults: { ...vocabulary, level: 'Accurate' }, request: TextRequest, reply: Schema.Array(RecognizedDocument.Line) }),
            recognizeDocument: recognize('recognizeDocument', functions.darwin_vision_document_start, { defaults: vocabulary, request: DocumentRequest, reply: Schema.Struct({ documents: Schema.Array(RecognizedDocument) }) }),
        };
    }),
}) {
    static readonly layerNoDeps = Layer.effect(this, this.make);
    static readonly layer = this.layerNoDeps.pipe(Layer.provide(Ffi.layer));
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Vision };
