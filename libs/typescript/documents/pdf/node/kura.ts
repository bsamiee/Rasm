import { Config, Context, Effect, Layer, Predicate, Struct } from 'effect';
import { binaryPath, check, type CheckOnlyLevel, convert, type KuraOptions, type Level } from 'kura-pdf';
import { PdfError } from '#/errors';

// --- [SERVICES] ------------------------------------------------------------------------

class Kura extends Context.Service<Kura>()('@rasm/pdf/node/kura', {
    make: Effect.gen(function* () {
        const engine = yield* Config.Literals(['kura-pdf', 'kura-pdf-wasm'], 'engine').pipe(Config.nested('kura'), Config.withDefault(binaryPath() === null ? 'kura-pdf-wasm' : 'kura-pdf'));
        const load = {
            'kura-pdf': Effect.succeed({ check, convert }),
            'kura-pdf-wasm': yield* Effect.cached(
                Effect.tryPromise({ try: () => import('kura-pdf-wasm'), catch: PdfError.of({ _tag: 'Engine', engine: 'kura' }, 'Kura.load') }).pipe(
                    Effect.tap((module) => Effect.tryPromise({ try: module.load, catch: PdfError.of({ _tag: 'Engine', engine: 'kura' }, 'Kura.load') })),
                    Effect.map((module) => ({
                        check: module.check,
                        convert: (input: Uint8Array, level: Level, { attachXml, ...options }: KuraOptions) =>
                            module.convert(input, level, { ...Struct.omit(options, ['embedSource', 'imageMaxPpi', 'sign', 'ocr', 'ocrEngine', 'fontFolder', 'timeoutMs']), ...(attachXml === undefined ? {} : { attachXml: Predicate.isString(attachXml) ? new TextEncoder().encode(attachXml) : attachXml }) }),
                    })),
                ),
            ),
        }[engine];
        return {
            engine,
            check: Effect.fn('Kura.check')(function* (input: Uint8Array, level: Level | CheckOnlyLevel, options: Pick<KuraOptions, 'password'> = {}) {
                const runtime = yield* load;
                return yield* Effect.tryPromise({ try: () => runtime.check(input, level, { ...options, analyze: true }), catch: PdfError.of({ _tag: 'Engine', engine: 'kura' }, 'Kura.check') });
            }),
            convert: Effect.fn('Kura.convert')(function* (input: Uint8Array, level: Level, options: Omit<KuraOptions, 'analyze'> = {}) {
                const runtime = yield* load;
                return yield* Effect.tryPromise({ try: () => runtime.convert(input, level, options), catch: PdfError.of({ _tag: 'Engine', engine: 'kura' }, 'Kura.convert') });
            }),
        };
    }),
}) {
    static readonly layer = Layer.effect(Kura, Kura.make);
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Kura };
