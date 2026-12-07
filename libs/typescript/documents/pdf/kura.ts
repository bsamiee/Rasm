import { Boolean, Context, Effect, Layer, Option, Predicate, String, Struct } from 'effect';
import { binaryPath, check, type CheckOnlyLevel, convert, type KuraOptions, type Level } from 'kura-pdf';
import { PdfError } from '#/error';

// --- [TYPES] ---------------------------------------------------------------------------

type KuraEngineChoice = 'auto' | 'native' | 'wasm';
type KuraResolvedEngine = 'kura-pdf' | 'kura-pdf-wasm';
type KuraCheckLevel = Level | CheckOnlyLevel;
type KuraWasmModule = Effect.Success<typeof loadWasmModule>;

type KuraConvertOptions = Omit<KuraOptions, 'analyze'> & {
    readonly level: Level;
    readonly engine?: KuraEngineChoice | undefined;
};

type KuraCheckOptions = {
    readonly engine?: KuraEngineChoice | undefined;
    readonly password?: string | undefined;
};

// --- [CONSTANTS] -----------------------------------------------------------------------

const TEXT_ENCODER = new TextEncoder();

const KURA_ENGINE_RESOLVER = {
    native: () => 'kura-pdf' as const,
    wasm: () => 'kura-pdf-wasm' as const,
    auto: () => (binaryPath() === null ? ('kura-pdf-wasm' as const) : ('kura-pdf' as const)),
} as const satisfies Record<KuraEngineChoice, () => KuraResolvedEngine>;

// --- [SERVICES] ------------------------------------------------------------------------

class Kura extends Context.Service<Kura>()('@rasm/pdf/kura', {
    make: Effect.gen(function* () {
        const loadWasm = yield* Effect.cached(loadWasmModule);

        const invokeKura = <Output>(
            choice: KuraEngineChoice | undefined,
            operation: string,
            fallback: (engine: KuraResolvedEngine) => string,
            reason: (engine: KuraResolvedEngine, detail: string) => PdfError['reason'],
            handlers: { readonly native: () => Promise<Output>; readonly wasm: (module: KuraWasmModule) => Promise<Output> },
        ) => {
            const engine = KURA_ENGINE_RESOLVER[choice ?? 'auto']();
            const mapError = (error: unknown) => PdfError.of(reason(engine, formatKuraDetail(fallback(engine), error)), operation)(error);
            const run = Boolean.match(engine === 'kura-pdf', {
                onTrue: () => Effect.tryPromise({ try: handlers.native, catch: mapError }),
                onFalse: () => loadWasm.pipe(Effect.flatMap((module) => Effect.tryPromise({ try: () => handlers.wasm(module), catch: mapError }))),
            });
            return run.pipe(Effect.map((result) => ({ engine, result }) as const));
        };

        const runCheck = Effect.fn('Kura.check')(function* (bytes: Uint8Array, level: KuraCheckLevel, options?: KuraCheckOptions) {
            const checkOptions = { analyze: true, ...(options?.password === undefined ? {} : { password: options.password }) };
            return yield* invokeKura(
                options?.engine,
                'PdfPreflight.run',
                (engine) => `${engine} check failed for level ${level}`,
                (engine, detail) => ({ _tag: 'Preflight', engine, detail }),
                { native: () => check(bytes, level, checkOptions), wasm: (module) => module.check(bytes, level, checkOptions) },
            );
        });

        const runConvert = Effect.fn('Kura.convert')(function* (bytes: Uint8Array, options: KuraConvertOptions) {
            const { level, engine: requestedEngine, ...kuraOptions } = options;
            const { engine, result } = yield* invokeKura(
                requestedEngine,
                'PdfSeparation.convert',
                () => `conversion to ${level} failed`,
                (resolvedEngine, detail) => ({ _tag: 'Conversion', engine: resolvedEngine, level, detail }),
                { native: () => convert(bytes, level, kuraOptions), wasm: (module) => module.convert(bytes, level, toWasmOptions(kuraOptions)) },
            );
            return { pdf: new Uint8Array(result.pdf), level: result.level, engine: result.engine, resolvedEngine: engine, issues: result.issues.map(({ code, detail, fixed }) => ({ code, detail, fixed })) };
        });

        return { check: runCheck, convert: runConvert } as const;
    }),
}) {
    // --- [LAYERS]

    static readonly layer = Layer.effect(Kura, Kura.make);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const loadWasmModule = Effect.tryPromise({
    try: () => import('kura-pdf-wasm').then((wasm) => wasm.load().then(() => wasm)),
    catch: PdfError.of({ _tag: 'Engine', engine: 'kura-pdf-wasm', detail: 'failed to load kura-pdf-wasm runtime' }, 'Kura.loadWasm'),
});

const readStringProperty = (target: object, key: string): Option.Option<string> => (Predicate.hasProperty(target, key) && Predicate.isString(target[key]) && String.isNonEmpty(target[key]) ? Option.some(target[key]) : Option.none());

const formatKuraDetail = (fallback: string, error: unknown): string =>
    Option.fromNullishOr(Predicate.isObject(error) ? error : undefined).pipe(
        Option.flatMap((record) =>
            readStringProperty(record, 'code').pipe(
                Option.map((code) => {
                    const detail = Option.toArray(readStringProperty(record, 'message'));
                    const suggestion = Option.toArray(readStringProperty(record, 'suggestedLevel').pipe(Option.map((suggested) => `suggested level: ${suggested}`)));
                    return [`${fallback} [${code}]`, ...detail, ...suggestion].join(' — ');
                }),
            ),
        ),
        Option.getOrElse(() => fallback),
    );

const toWasmOptions = (options: Omit<KuraOptions, 'analyze'>) => ({
    ...Struct.omit(options, ['attachXml', 'embedSource', 'imageMaxPpi', 'sign', 'ocr', 'ocrEngine', 'fontFolder', 'timeoutMs']),
    ...(options.attachXml === undefined ? {} : { attachXml: Predicate.isString(options.attachXml) ? TEXT_ENCODER.encode(options.attachXml) : options.attachXml }),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { Kura };
