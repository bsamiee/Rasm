import { Boolean, Effect, Option, Predicate, String, Struct } from 'effect';
import { binaryPath, check, type CheckOnlyLevel, convert, type KuraOptions, type Level } from 'kura-pdf';
import { PdfError } from '#/error';

// --- [TYPES] ---------------------------------------------------------------------------

type KuraEngineChoice = 'auto' | 'native' | 'wasm';
type KuraResolvedEngine = 'kura-pdf' | 'kura-pdf-wasm';
type KuraCheckLevel = Level | CheckOnlyLevel;

type KuraConvertOptions = Omit<KuraOptions, 'analyze'> & {
    readonly level: Level;
    readonly engine?: KuraEngineChoice | undefined;
};

type KuraCheckOptions = {
    readonly engine?: KuraEngineChoice | undefined;
    readonly password?: string | undefined;
};

// --- [CONSTANTS] -----------------------------------------------------------------------

const KURA_ENGINE_RESOLVER = {
    native: () => 'kura-pdf' as const,
    wasm: () => 'kura-pdf-wasm' as const,
    auto: () => (binaryPath() === null ? ('kura-pdf-wasm' as const) : ('kura-pdf' as const)),
} as const satisfies Record<KuraEngineChoice, () => KuraResolvedEngine>;

// --- [SERVICES] ------------------------------------------------------------------------

const Kura = {
    make: Effect.gen(function* () {
        const loadWasm = yield* Effect.cached(loadWasmModule);

        const runCheck = Effect.fn('Kura.check')(function* (bytes: Uint8Array, level: KuraCheckLevel, options?: KuraCheckOptions) {
            const engine = KURA_ENGINE_RESOLVER[options?.engine ?? 'auto']();
            const checkOptions = { analyze: true, ...(options?.password === undefined ? {} : { password: options.password }) };
            const result = yield* Boolean.match(engine === 'kura-pdf', {
                onTrue: () =>
                    Effect.tryPromise({
                        try: () => check(bytes, level, checkOptions),
                        catch: mapKuraError('Preflight', 'kura-pdf', `kura-pdf check failed for level ${level}`, 'PdfPreflight.run'),
                    }),
                onFalse: () =>
                    loadWasm.pipe(
                        Effect.flatMap((wasm) =>
                            Effect.tryPromise({
                                try: () => wasm.check(bytes, level, checkOptions),
                                catch: mapKuraError('Preflight', 'kura-pdf-wasm', `kura-pdf-wasm check failed for level ${level}`, 'PdfPreflight.run'),
                            }),
                        ),
                    ),
            });
            return { engine, result } as const;
        });

        const runConvert = Effect.fn('Kura.convert')(function* (bytes: Uint8Array, options: KuraConvertOptions) {
            const { level, engine: requestedEngine, ...kuraOptions } = options;
            const engine = KURA_ENGINE_RESOLVER[requestedEngine ?? 'auto']();
            const result = yield* Boolean.match(engine === 'kura-pdf', {
                onTrue: () =>
                    Effect.tryPromise({
                        try: () => convert(bytes, level, kuraOptions),
                        catch: mapKuraConvertError('kura-pdf', level),
                    }),
                onFalse: () =>
                    loadWasm.pipe(
                        Effect.flatMap((wasm) =>
                            Effect.tryPromise({
                                try: () => wasm.convert(bytes, level, toWasmOptions(kuraOptions)),
                                catch: mapKuraConvertError('kura-pdf-wasm', level),
                            }),
                        ),
                    ),
            });
            return { pdf: new Uint8Array(result.pdf), level: result.level, engine: result.engine, resolvedEngine: engine, issues: result.issues.map(({ code, detail, fixed }) => ({ code, detail, fixed })) };
        });

        return { check: runCheck, convert: runConvert } as const;
    }),
} as const;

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

const mapKuraError =
    (tag: 'Preflight', engine: KuraResolvedEngine, fallback: string, operation: string) =>
    (error: unknown): PdfError =>
        PdfError.of({ _tag: tag, engine, detail: formatKuraDetail(fallback, error) }, operation)(error);

const mapKuraConvertError =
    (engine: KuraResolvedEngine, level: Level) =>
    (error: unknown): PdfError =>
        PdfError.of({ _tag: 'Conversion', engine, level, detail: formatKuraDetail(`conversion to ${level} failed`, error) }, 'PdfSeparation.convert')(error);

const toWasmOptions = (options: Omit<KuraOptions, 'analyze'>) => ({
    ...Struct.omit(options, ['attachXml', 'embedSource', 'imageMaxPpi', 'sign', 'ocr', 'ocrEngine', 'fontFolder', 'timeoutMs']),
    ...(options.attachXml === undefined ? {} : { attachXml: Predicate.isString(options.attachXml) ? new TextEncoder().encode(options.attachXml) : options.attachXml }),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { Kura };
