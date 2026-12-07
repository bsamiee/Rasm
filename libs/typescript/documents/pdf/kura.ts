import { Context, Effect, Layer, Predicate, Struct } from 'effect';
import { binaryPath, check, type CheckOnlyLevel, convert, type KuraOptions, type Level } from 'kura-pdf';
import { PdfError } from '#/errors';

// --- [SERVICES] ------------------------------------------------------------------------

class Kura extends Context.Service<Kura>()('@rasm/pdf/kura', {
    make: Effect.gen(function* () {
        const wasm = yield* Effect.cached(
            Effect.tryPromise({ try: () => import('kura-pdf-wasm'), catch: PdfError.of({ _tag: 'Engine', engine: 'kura-pdf-wasm' }, 'Kura.load') }).pipe(Effect.tap((module) => Effect.tryPromise({ try: module.load, catch: PdfError.of({ _tag: 'Engine', engine: 'kura-pdf-wasm' }, 'Kura.load') }))),
        );
        const engines = {
            'kura-pdf': Effect.succeed({ check, convert }),
            'kura-pdf-wasm': Effect.map(wasm, (module) => ({
                check: module.check,
                convert: (input: Uint8Array, level: Level, { attachXml, ...options }: KuraOptions) =>
                    module.convert(input, level, { ...Struct.omit(options, ['embedSource', 'imageMaxPpi', 'sign', 'ocr', 'ocrEngine', 'fontFolder', 'timeoutMs']), ...(attachXml === undefined ? {} : { attachXml: Predicate.isString(attachXml) ? new TextEncoder().encode(attachXml) : attachXml }) }),
            })),
        };
        const fallback = binaryPath() === null ? 'kura-pdf-wasm' : 'kura-pdf';
        return {
            check: Effect.fn('Kura.check')(function* (input: Uint8Array, level: Level | CheckOnlyLevel, { engine = fallback, ...options }: Pick<KuraOptions, 'password'> & { readonly engine?: keyof typeof engines } = {}) {
                const runtime = yield* engines[engine];
                const result = yield* Effect.tryPromise({ try: () => runtime.check(input, level, { ...options, analyze: true }), catch: PdfError.of({ _tag: 'Engine', engine }, 'Kura.check') });
                return { engine, result };
            }),
            convert: Effect.fn('Kura.convert')(function* (input: Uint8Array, level: Level, { engine = fallback, ...options }: Omit<KuraOptions, 'analyze'> & { readonly engine?: keyof typeof engines } = {}) {
                const runtime = yield* engines[engine];
                const result = yield* Effect.tryPromise({ try: () => runtime.convert(input, level, options), catch: PdfError.of({ _tag: 'Engine', engine }, 'Kura.convert') });
                return { engine, result };
            }),
        };
    }),
}) {
    static readonly layer = Layer.effect(Kura, Kura.make);
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Kura };
