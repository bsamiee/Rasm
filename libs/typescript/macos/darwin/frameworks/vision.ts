import { Format } from '@rasm/format/format';
import { Box } from '@rasm/vector/primitives/box';
import { Point } from '@rasm/vector/primitives/point';
import { Quad } from '@rasm/vector/primitives/quad';
import { Array, Context, Effect, Equal, Equivalence, Formatter, Layer, Match, Option, PlatformError, Predicate, Record, Schema, SchemaTransformation } from 'effect';
import { Ffi } from '#/ffi';
import { CoreFoundation } from '#/frameworks/core-foundation';
import { sdk } from '#/sdk';

// --- [TYPES] ---------------------------------------------------------------------------

type Image = { readonly data: Uint8ClampedArray; readonly width: number; readonly height: number };

// --- [CONSTANTS] -----------------------------------------------------------------------

const CORNERS = { upperLeft: 'topLeft', upperRight: 'topRight', lowerLeft: 'bottomLeft', lowerRight: 'bottomRight' } as const satisfies Record<keyof typeof Quad.fields, keyof typeof sdk.strings.VNRectangleObservation>;
const WORD = /\S+/gu;
const SCRIPT = Equivalence.mapInput(Equal.asEquivalence(), (locale: Intl.Locale) => {
    const { language, script } = locale.maximize();
    return [language, script];
});

// --- [MODELS] --------------------------------------------------------------------------

const Pair = Schema.Tuple([Schema.Finite, Schema.Finite]);

const Corner = Pair.pipe(Schema.decodeTo(Point, SchemaTransformation.transform<Point, typeof Pair.Type>({ decode: Point.fromTuple, encode: Point.toTuple })));

const Line = Schema.Struct({ words: Schema.NonEmptyArray(Schema.Struct({ text: Schema.NonEmptyString, quad: Schema.Struct(Record.map(Quad.fields, () => Corner)).pipe(Schema.decodeTo(Quad)) })), confidence: Schema.Finite });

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

const Answer = Schema.fromJsonString(
    Schema.TaggedUnion({
        Success: {
            success: Schema.Struct({
                blocks: Schema.Array(Schema.TaggedUnion({ title: { lines: Schema.Array(Line) }, paragraph: { lines: Schema.Array(Line) }, list: { items: Line.pipe(Schema.Array, Schema.Array) }, table: { cells: Schema.Array(Cell) } })),
            }),
        },
        Failure: { failure: Schema.Struct({ subject: Schema.String, reason: Schema.Literals(['malformed', 'unsupported', 'vision']), values: Schema.Array(Schema.String) }) },
    }),
);

const Request = Schema.fromJsonString(Schema.Struct({ languages: Schema.Array(Schema.String), words: Schema.Array(Schema.String) }));

// --- [SERVICES] ------------------------------------------------------------------------

class Vision extends Context.Service<Vision>()('@rasm/darwin/frameworks/vision', {
    make: Effect.gen(function* () {
        const [{ ffi, functions, symbols, send }, cf] = yield* Effect.all([Ffi, CoreFoundation]);
        const point = Ffi.decodeStruct(sdk.structs.CGPoint.fields);
        const format = new Format({});
        const list = (array: bigint) =>
            Array.allocate(Number(functions.CFArrayGetCount(array)))
                .keys()
                .map((index) => functions.CFArrayGetValueAtIndex(array, index))
                .toArray();
        const scope = Effect.fnUntraced(function* (method: string) {
            const stack = yield* Ffi.scopedStack;
            const refused = (description: string): PlatformError.PlatformError => PlatformError.badArgument({ module: Vision.key, method, description });
            const failed = (syscall: string, description = 'returned a null reference'): PlatformError.PlatformError => PlatformError.systemError({ _tag: 'Unknown', module: Vision.key, method, syscall, description });
            const adopt = (syscall: string, ref: bigint) => Effect.fromOption(cf.adopt(stack, ref), () => failed(syscall));
            const space = yield* adopt('CGColorSpaceCreateWithName', functions.CGColorSpaceCreateWithName(ffi.getUint64(symbols.kCGColorSpaceSRGB())));
            const channels = Number(functions.CGColorSpaceGetNumberOfComponents(space)) + 1;
            return {
                stack,
                refused,
                failed,
                adopt,
                create: (value: Parameters<CoreFoundation['Service']['createValue']>[0]) => Effect.fromResult(cf.createValue(value, stack)),
                picture: Effect.fnUntraced(function* (image: Image) {
                    const bits = sdk.constants.CHAR_BIT * image.data.BYTES_PER_ELEMENT;
                    yield* Effect.succeed(image).pipe(
                        Effect.filterOrFail(
                            ({ data, width, height }) => data.length === width * height * channels,
                            ({ data, width, height }) => refused(`${data.length} samples hold no ${width}x${height} image of ${channels} channels`),
                        ),
                    );
                    const provider = yield* adopt('CGDataProviderCreateWithData', functions.CGDataProviderCreateWithData(null, image.data, image.data.byteLength, null));
                    return yield* adopt('CGImageCreate', functions.CGImageCreate(image.width, image.height, bits, bits * channels, image.data.byteLength / image.height, space, sdk.constants.kCGImageAlphaLast, provider, null, 0, sdk.constants.kCGRenderingIntentDefault));
                }),
            };
        });
        return {
            recognizeText: Effect.fn('Vision.recognizeText')(function* (image: Image, { languages, words, level }: { readonly languages: readonly Intl.Locale[]; readonly words: readonly string[]; readonly level: keyof typeof sdk.enumerations.VNRequestTextRecognitionLevel }) {
                const { stack, refused, failed, adopt, create, picture } = yield* scope('recognizeText');
                const pool = send['NSAutoreleasePool.new']();
                stack.defer(() => send.drain(pool));
                const request = yield* adopt('VNRecognizeTextRequest.new', send['VNRecognizeTextRequest.new']());
                send['setRecognitionLevel:'](request, sdk.enumerations.VNRequestTextRecognitionLevel[level]);
                const supported = cf.readValue(send['supportedRecognitionLanguagesAndReturnError:'](request, null)).pipe(Option.filter(Array.isArray<unknown>), Option.getOrElse(Array.empty), Array.filter(Predicate.isString));
                const unsupported = languages.filter((locale) => !supported.some((tag) => SCRIPT(locale, new Intl.Locale(tag))));
                yield* Effect.succeed(unsupported).pipe(Effect.filterOrFail(Array.isReadonlyArrayEmpty, (held) => refused(`${format.list(held.map(String), 'conjunction')} match none of ${format.list(supported, 'disjunction')}`)));
                yield* Array.match(languages, {
                    onEmpty: () => Effect.sync(() => send['setAutomaticallyDetectsLanguage:'](request, 1)),
                    onNonEmpty: (held) => Effect.map(create(held.map(({ baseName }) => baseName)), (tags) => send['setRecognitionLanguages:'](request, tags)),
                });
                send['setCustomWords:'](request, yield* create(words));
                const handler = yield* adopt('initWithCGImage:options:', send['initWithCGImage:options:'](send['VNImageRequestHandler.alloc'](), yield* picture(image), yield* create({})));
                const requests = yield* adopt('CFArrayCreate', functions.CFArrayCreate(null, BigUint64Array.of(request), 1, symbols.kCFTypeArrayCallBacks()));
                const error = new BigUint64Array(1);
                yield* Effect.succeed(send['performRequests:error:'](handler, requests, error)).pipe(
                    Effect.filterOrFail(
                        (performed) => performed !== 0,
                        () =>
                            failed(
                                'performRequests:error:',
                                Option.liftPredicate(error[0] ?? 0n, Predicate.isTruthy).pipe(
                                    Option.flatMap((held) => cf.adopt(stack, functions.CFErrorCopyDescription(held))),
                                    Option.flatMap(cf.readValue),
                                    Option.filter(Predicate.isString),
                                    Option.getOrElse(() => 'performed no request'),
                                ),
                            ),
                    ),
                );
                const keys = yield* Effect.all(Record.map(CORNERS, (name) => create(sdk.strings.VNRectangleObservation[name])));
                const quad = (observation: bigint) =>
                    Quad.make(
                        Record.map(keys, (key) => {
                            const bytes = new Uint8Array(sdk.structs.CGPoint.size);
                            send['getValue:size:'](send['valueForKey:'](observation, key), bytes, bytes.byteLength);
                            const { x, y } = point(bytes);
                            return Point.of(x * image.width, (1 - y) * image.height);
                        }),
                    );
                return list(send.results(request)).flatMap((observation) =>
                    list(send['topCandidates:'](observation, 1)).flatMap((candidate) =>
                        cf.readValue(send.string(candidate)).pipe(
                            Option.filter(Predicate.isString),
                            Option.map((text) => ({
                                text,
                                confidence: send.confidence(candidate),
                                quad: quad(observation),
                                words: text
                                    .matchAll(WORD)
                                    .flatMap(({ 0: word, index }) =>
                                        Option.liftPredicate(send['boundingBoxForRange:error:'](candidate, index, word.length, null), Predicate.isTruthy).pipe(
                                            Option.map((box) => ({ text: word, quad: quad(box) })),
                                            Option.toArray,
                                        ),
                                    )
                                    .toArray(),
                            })),
                            Option.toArray,
                        ),
                    ),
                );
            }, Effect.scoped),
            recognizeDocument: Effect.fn('Vision.recognizeDocument')(function* (image: Image, { languages, words }: { readonly languages: readonly Intl.Locale[]; readonly words: readonly string[] }) {
                const { refused, failed, adopt, picture } = yield* scope('recognizeDocument');
                const request = yield* Schema.encodeEffect(Request)({ languages: languages.map(({ baseName }) => baseName), words }).pipe(Effect.orDie);
                const answer = yield* adopt('rasm_recognize_document', functions.rasm_recognize_document(yield* picture(image), request)).pipe(
                    Effect.flatMap((held) => Effect.fromOption(Option.filter(cf.readValue(held), Predicate.isString), () => failed('rasm_recognize_document', 'returned no string'))),
                    Effect.flatMap(Schema.decodeEffect(Answer)),
                    Effect.mapError((cause): PlatformError.PlatformError => (Schema.isSchemaError(cause) ? PlatformError.systemError({ _tag: 'InvalidData', module: Vision.key, method: 'recognizeDocument', syscall: 'rasm_recognize_document', description: cause.message, cause }) : cause)),
                );
                return yield* Match.valueTags(answer, {
                    Success: ({ success }) => Effect.succeed(success),
                    Failure: ({ failure }) =>
                        Effect.fail(
                            Match.value(failure).pipe(
                                Match.when({ reason: 'unsupported' }, (held) => refused(Formatter.format(held))),
                                Match.orElse((held) => failed('rasm_recognize_document', Formatter.format(held))),
                            ),
                        ),
                });
            }, Effect.scoped),
        };
    }),
}) {
    static readonly layer = Layer.effect(this, this.make).pipe(Layer.provide([CoreFoundation.layer, Ffi.layer]));
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Vision };
