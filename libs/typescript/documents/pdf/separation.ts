import { readFile } from 'node:fs/promises';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';
import { runInNewContext } from 'node:vm';
import { Array, Boolean, Context, Effect, Layer, Match, Option, Predicate, Result, Schema } from 'effect';
import { binaryPath, convert, type Level } from 'kura-pdf';
import { buildSyntheticCmykProfile, buildSyntheticGrayProfile } from 'pdfnative/tools';
import { PdfDocument } from '#/document';
import { PdfError } from '#/error';

// --- [TYPES] ---------------------------------------------------------------------------

type KuraEngineChoice = 'auto' | 'native' | 'wasm';
type ColorStrategy = 'LeaveColorUnchanged' | 'CMYK' | 'RGB' | 'Gray';
type GhostscriptStandard = 'none' | 'pdfx' | 'pdfa-2b';
type SyntheticProfileKind = 'cmyk' | 'gray';
type RenderingIntent = 'perceptual' | 'relative' | 'saturation' | 'absolute';

interface GhostscriptFs {
    readonly mkdirTree: (path: string) => void;
    readonly writeFile: (path: string, data: Uint8Array) => void;
    readonly readFile: (path: string) => Uint8Array;
    readonly readdir: (path: string) => readonly string[];
    readonly stat: (path: string) => { readonly mode: number };
    readonly isFile: (mode: number) => boolean;
    readonly unlink: (path: string) => void;
}

interface GhostscriptCore {
    readonly FS: GhostscriptFs;
    readonly callMain: (args: readonly string[]) => unknown;
}

type GhostscriptFactory = (options: { readonly wasmBinary: Uint8Array; readonly print: (line: string) => void; readonly printErr: (line: string) => void }) => Promise<GhostscriptCore>;

interface GhostscriptAssets {
    readonly scriptPath: string;
    readonly scriptSource: string;
    readonly wasmBytes: Uint8Array;
}

interface GhostscriptRunResult {
    readonly exitCode: number;
    readonly stdout: readonly string[];
    readonly stderr: readonly string[];
    readonly outputs: readonly { readonly name: string; readonly bytes: Uint8Array }[];
}

interface TacOptions {
    readonly dpi?: number;
    readonly limitPercent?: number;
    readonly pages?: readonly number[];
    readonly password?: string;
}

interface SeparatePlatesOptions {
    readonly dpi?: number;
    readonly firstPage?: number;
    readonly lastPage?: number;
}

interface ConvertOptions {
    readonly level: Level;
    readonly engine?: KuraEngineChoice;
    readonly password?: string;
    readonly convertColors?: 'cmyk' | 'gray' | 'rgb' | Uint8Array;
    readonly intent?: RenderingIntent;
    readonly destProfile?: Uint8Array;
    readonly defaultRgb?: Uint8Array;
    readonly defaultCmyk?: Uint8Array;
    readonly defaultGray?: Uint8Array;
    readonly keepSpots?: boolean;
    readonly grayToK?: boolean;
    readonly rgbGrayToK?: number;
    readonly inkLimit?: number;
    readonly outlineFonts?: boolean;
    readonly imageMaxPpi?: number;
    readonly outputCondition?: string;
    readonly outputConditionInfo?: string;
    readonly registry?: string;
    readonly allowVisualRisk?: boolean;
}

interface GhostscriptConvertOptions {
    readonly colorStrategy?: ColorStrategy;
    readonly compatibilityLevel?: '1.4' | '1.5' | '1.6' | '1.7';
    readonly standard?: GhostscriptStandard;
    readonly outputProfile?: Uint8Array;
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const DEFAULT_TAC_DPI = 150;
const DEFAULT_TAC_LIMIT_PERCENT = 300;
const DEFAULT_SEPARATION_DPI = 150;
const PROCESS_PLATE_NAMES = new Set(['Cyan', 'Magenta', 'Yellow', 'Black']);
const INKCOV_LINE_PATTERN = /^\s*(?<cyan>[0-9]+(?:\.[0-9]+)?)\s+(?<magenta>[0-9]+(?:\.[0-9]+)?)\s+(?<yellow>[0-9]+(?:\.[0-9]+)?)\s+(?<black>[0-9]+(?:\.[0-9]+)?)\s+CMYK\s+OK/u;
const TIFFSEP_FILE_PATTERN = /^page-(?<page>\d+)(?:\((?<plate>.+)\))?\.tif$/u;
const IS_LITTLE_ENDIAN = (new Uint8Array(new Uint32Array([1]).buffer)[0] ?? 1) === 1;

// --- [MODELS] --------------------------------------------------------------------------

const NonNegativeInt = Schema.Int.check(Schema.isGreaterThanOrEqualTo(0));
const NonNegativeFinite = Schema.Finite.check(Schema.isGreaterThanOrEqualTo(0));

const ColorStrategySchema = Schema.Literals(['LeaveColorUnchanged', 'CMYK', 'RGB', 'Gray']);
const RenderingIntentSchema = Schema.Literals(['perceptual', 'relative', 'saturation', 'absolute']);
const SyntheticProfileSchema = Schema.Literals(['cmyk', 'gray']);

class ChannelValues extends Schema.Opaque<ChannelValues>()(
    Schema.Struct({
        cyan: NonNegativeFinite,
        magenta: NonNegativeFinite,
        yellow: NonNegativeFinite,
        black: NonNegativeFinite,
    }),
) {}

class InkCoveragePage extends Schema.Opaque<InkCoveragePage>()(
    Schema.Struct({
        pageIndex: NonNegativeInt,
        areaFraction: ChannelValues,
        densityPercent: ChannelValues,
    }),
) {}

class TacMeasurement extends Schema.Opaque<TacMeasurement>()(
    Schema.Struct({
        pageIndex: NonNegativeInt,
        dpi: NonNegativeFinite,
        limitPercent: NonNegativeFinite,
        maxTacPercent: NonNegativeFinite,
        meanTacPercent: NonNegativeFinite,
        overLimitPixelCount: NonNegativeInt,
        totalPixels: NonNegativeInt,
        overLimitRatio: NonNegativeFinite,
        exceedsLimit: Schema.Boolean,
        channelMeanPercent: ChannelValues,
        channelMaxPercent: ChannelValues,
    }),
) {}

class PlateSeparation extends Schema.Opaque<PlateSeparation>()(
    Schema.Struct({
        pageIndex: NonNegativeInt,
        plateName: Schema.String,
        isComposite: Schema.Boolean,
        isSpot: Schema.Boolean,
        tiffBytes: Schema.Uint8Array,
    }),
) {}

class ConversionIssue extends Schema.Opaque<ConversionIssue>()(
    Schema.Struct({
        code: Schema.String,
        detail: Schema.String,
        fixed: Schema.Boolean,
    }),
) {}

class ConversionResult extends Schema.Opaque<ConversionResult>()(
    Schema.Struct({
        pdf: Schema.Uint8Array,
        level: Schema.String,
        engine: Schema.String,
        issues: Schema.Array(ConversionIssue),
    }),
) {}

// --- [SERVICES] ------------------------------------------------------------------------

class PdfSeparation extends Context.Service<PdfSeparation>()('@rasm/pdf/separation/PdfSeparation', {
    make: Effect.gen(function* () {
        const documents = yield* PdfDocument;
        const loadGhostscriptAssets = yield* Effect.cached(readGhostscriptAssets);

        const inkCoverage = Effect.fn('PdfSeparation.inkCoverage')(function* (pdfBytes: Uint8Array) {
            const assets = yield* loadGhostscriptAssets;
            const areaRun = yield* executeGhostscript(assets, ['-q', '-o', '-', '-sDEVICE=inkcov', '/work/input.pdf'], [{ name: '/work/input.pdf', bytes: pdfBytes }]);
            const densityRun = yield* executeGhostscript(assets, ['-q', '-o', '-', '-sDEVICE=ink_cov', '/work/input.pdf'], [{ name: '/work/input.pdf', bytes: pdfBytes }]);
            const areaPages = parseInkCoverageLines(areaRun.stdout);
            const densityPages = parseInkCoverageLines(densityRun.stdout);
            const count = Math.max(areaPages.length, densityPages.length);
            return Array.makeBy(count, (pageIndex) =>
                InkCoveragePage.make({
                    pageIndex,
                    areaFraction: areaPages[pageIndex] ?? ChannelValues.make({ cyan: 0, magenta: 0, yellow: 0, black: 0 }),
                    densityPercent: densityPages[pageIndex] ?? ChannelValues.make({ cyan: 0, magenta: 0, yellow: 0, black: 0 }),
                }),
            );
        });

        const measureTac = Effect.fn('PdfSeparation.measureTac')(function* (pdfBytes: Uint8Array, options?: TacOptions) {
            const dpi = options?.dpi ?? DEFAULT_TAC_DPI;
            const limitPercent = options?.limitPercent ?? DEFAULT_TAC_LIMIT_PERCENT;
            const handle = yield* documents.open(pdfBytes, options?.password === undefined ? undefined : { password: options.password });
            const pageIndices = options?.pages ?? Array.makeBy(handle.pageCount, (idx) => idx);
            return yield* Effect.forEach(pageIndices, (pageIndex) => measurePageTac(handle, pageIndex, dpi, limitPercent));
        }, Effect.scoped);

        const separatePlates = Effect.fn('PdfSeparation.separatePlates')(function* (pdfBytes: Uint8Array, options?: SeparatePlatesOptions) {
            const dpi = options?.dpi ?? DEFAULT_SEPARATION_DPI;
            yield* Effect.filterOrFail(
                Effect.succeed(dpi),
                (value) => Number.isFinite(value) && value > 0 && value <= 2400,
                () => PdfError.of({ _tag: 'Geometry', detail: `separation dpi ${dpi} must be in (0, 2400]` }, 'PdfSeparation.separatePlates')(),
            );
            const assets = yield* loadGhostscriptAssets;
            const pageArgs = [...Option.match(Option.fromUndefinedOr(options?.firstPage), { onNone: () => [], onSome: (first) => [`-dFirstPage=${first}`] }), ...Option.match(Option.fromUndefinedOr(options?.lastPage), { onNone: () => [], onSome: (last) => [`-dLastPage=${last}`] })];
            const args = ['-q', '-dNOPAUSE', '-dBATCH', `-r${dpi}`, ...pageArgs, '-sDEVICE=tiffsep', '-sOutputFile=/out/page-%03d.tif', '/work/input.pdf'];
            const run = yield* executeGhostscript(assets, args, [{ name: '/work/input.pdf', bytes: pdfBytes }]);
            return Array.getSomes(run.outputs.map(parsePlateOutput));
        });

        const convertConformance = Effect.fn('PdfSeparation.convert')(function* (pdfBytes: Uint8Array, options: ConvertOptions) {
            return yield* convertWithKura(pdfBytes, options);
        });

        const convertGhostscript = Effect.fn('PdfSeparation.convertGhostscript')(function* (pdfBytes: Uint8Array, options?: GhostscriptConvertOptions) {
            const assets = yield* loadGhostscriptAssets;
            const strategy: ColorStrategy = options?.colorStrategy ?? 'CMYK';
            const compatibility = options?.compatibilityLevel ?? '1.6';
            const standard: GhostscriptStandard = options?.standard ?? 'none';
            const profileFiles = Option.match(Option.fromUndefinedOr(options?.outputProfile), {
                onNone: () => [],
                onSome: (bytes) => [{ name: '/work/output.icc', bytes }],
            });
            const standardArgs = Match.value(standard).pipe(
                Match.when('none', () => []),
                Match.when('pdfx', () => ['-dPDFX']),
                Match.when('pdfa-2b', () => ['-dPDFA=2', '-dPDFACompatibilityPolicy=1']),
                Match.exhaustive,
            );
            const profileArgs = Option.match(Option.fromUndefinedOr(options?.outputProfile), {
                onNone: () => [],
                onSome: () => ['-sOutputICCProfile=/work/output.icc'],
            });
            const args = ['-q', '-dNOPAUSE', '-dBATCH', '-sDEVICE=pdfwrite', `-dCompatibilityLevel=${compatibility}`, `-sColorConversionStrategy=${strategy}`, '-dProcessColorModel=/DeviceCMYK', ...standardArgs, ...profileArgs, '-sOutputFile=/out/converted.pdf', '/work/input.pdf'];
            const run = yield* executeGhostscript(assets, args, [{ name: '/work/input.pdf', bytes: pdfBytes }, ...profileFiles]);
            const output = yield* Array.findFirst(run.outputs, (file) => file.name === 'converted.pdf').pipe(Effect.fromOption(() => PdfError.of({ _tag: 'Conversion', engine: 'ghostscript', level: standard, detail: 'ghostscript pdfwrite produced no output file' }, 'PdfSeparation.convertGhostscript')()));
            return output.bytes;
        });

        return {
            inkCoverage,
            measureTac,
            separatePlates,
            convert: convertConformance,
            convertGhostscript,
            syntheticProfile: buildSyntheticProfile,
        } as const;
    }),
}) {
    // --- [SCHEMAS]

    static readonly ColorStrategy = ColorStrategySchema;
    static readonly RenderingIntent = RenderingIntentSchema;
    static readonly SyntheticProfile = SyntheticProfileSchema;
    static readonly ChannelValues = ChannelValues;
    static readonly InkCoveragePage = InkCoveragePage;
    static readonly TacMeasurement = TacMeasurement;
    static readonly PlateSeparation = PlateSeparation;
    static readonly ConversionIssue = ConversionIssue;
    static readonly ConversionResult = ConversionResult;

    // --- [LAYERS]

    static readonly layer = Layer.effect(PdfSeparation, PdfSeparation.make);
    static readonly live = PdfSeparation.layer.pipe(Layer.provide(PdfDocument.layer));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const byteToPercent = (byteValue: number): number => (byteValue / 255) * 100;

const buildSyntheticProfile = (kind: SyntheticProfileKind): Uint8Array =>
    Match.value(kind).pipe(
        Match.when('cmyk', () => buildSyntheticCmykProfile()),
        Match.when('gray', () => buildSyntheticGrayProfile()),
        Match.exhaustive,
    );

const measurePageTac = (handle: Effect.Success<ReturnType<PdfDocument['Service']['open']>>, pageIndex: number, dpi: number, limitPercent: number): Effect.Effect<TacMeasurement, PdfError> =>
    handle.render(pageIndex, { dpi, colorspace: 'cmyk', format: 'raw', alpha: false }).pipe(Effect.map((rendered) => computeTacFromCmykPixels(pageIndex, dpi, limitPercent, rendered.data)));

const isGhostscriptFs = (value: unknown): value is GhostscriptFs =>
    Predicate.isObject(value) &&
    Predicate.hasProperty(value, 'mkdirTree') &&
    Predicate.isFunction(value.mkdirTree) &&
    Predicate.hasProperty(value, 'writeFile') &&
    Predicate.isFunction(value.writeFile) &&
    Predicate.hasProperty(value, 'readFile') &&
    Predicate.isFunction(value.readFile) &&
    Predicate.hasProperty(value, 'readdir') &&
    Predicate.isFunction(value.readdir) &&
    Predicate.hasProperty(value, 'stat') &&
    Predicate.isFunction(value.stat) &&
    Predicate.hasProperty(value, 'isFile') &&
    Predicate.isFunction(value.isFile) &&
    Predicate.hasProperty(value, 'unlink') &&
    Predicate.isFunction(value.unlink);

const isGhostscriptCore = (value: unknown): value is GhostscriptCore => Predicate.isObject(value) && Predicate.hasProperty(value, 'FS') && isGhostscriptFs(value.FS) && Predicate.hasProperty(value, 'callMain') && Predicate.isFunction(value.callMain);

const isGhostscriptFactory = (value: unknown): value is GhostscriptFactory => Predicate.isFunction(value);

const readGhostscriptAssets: Effect.Effect<GhostscriptAssets, PdfError> = Effect.gen(function* () {
    const wasmPath = yield* Effect.try({
        try: () => fileURLToPath(import.meta.resolve('@wasm-zoo/ghostscript/gs-core.wasm')),
        catch: PdfError.of({ _tag: 'Engine', engine: 'ghostscript', detail: 'failed to resolve @wasm-zoo/ghostscript WASM path' }, 'PdfSeparation.loadGhostscript'),
    });
    const scriptPath = join(dirname(wasmPath), 'gs-core.js');
    const [scriptSource, wasmBuffer] = yield* Effect.all(
        [
            Effect.tryPromise({
                try: () => readFile(scriptPath, 'utf-8'),
                catch: PdfError.of({ _tag: 'Engine', engine: 'ghostscript', detail: 'failed to read gs-core.js' }, 'PdfSeparation.loadGhostscript'),
            }),
            Effect.tryPromise({
                try: () => readFile(wasmPath),
                catch: PdfError.of({ _tag: 'Engine', engine: 'ghostscript', detail: 'failed to read gs-core.wasm' }, 'PdfSeparation.loadGhostscript'),
            }),
        ],
        { concurrency: 2 },
    );
    return {
        scriptPath,
        scriptSource,
        wasmBytes: new Uint8Array(wasmBuffer),
    };
});

const instantiateGhostscriptCore = (assets: GhostscriptAssets, stdout: string[], stderr: string[]): Effect.Effect<GhostscriptCore, PdfError> =>
    Effect.try({
        try: () => {
            const moduleHolder: { exports: unknown } = { exports: {} };
            const sandbox: Record<string, unknown> = {
                module: moduleHolder,
                exports: moduleHolder.exports,
                WebAssembly: Reflect.get(globalThis, 'WebAssembly'),
                URL,
                TextDecoder,
                TextEncoder,
                console,
                process,
                performance,
                Uint8Array,
                Int8Array,
                Uint16Array,
                Int16Array,
                Uint32Array,
                Int32Array,
                Float32Array,
                Float64Array,
                BigInt64Array,
                BigUint64Array,
                ArrayBuffer,
                DataView,
            };
            runInNewContext(assets.scriptSource, sandbox, { filename: assets.scriptPath });
            return moduleHolder.exports;
        },
        catch: PdfError.of({ _tag: 'Engine', engine: 'ghostscript', detail: 'failed to evaluate gs-core.js module' }, 'PdfSeparation.executeGhostscript'),
    }).pipe(
        Effect.filterOrFail(isGhostscriptFactory, () => PdfError.of({ _tag: 'Engine', engine: 'ghostscript', detail: 'gs-core.js did not export createGhostscriptCore factory' }, 'PdfSeparation.executeGhostscript')()),
        Effect.flatMap((factory) =>
            Effect.tryPromise({
                try: () =>
                    factory({
                        wasmBinary: new Uint8Array(assets.wasmBytes),
                        print: (line) => {
                            stdout.push(line);
                        },
                        printErr: (line) => {
                            stderr.push(line);
                        },
                    }),
                catch: PdfError.of({ _tag: 'Engine', engine: 'ghostscript', detail: 'failed to instantiate Ghostscript WASM core' }, 'PdfSeparation.executeGhostscript'),
            }),
        ),
        Effect.filterOrFail(isGhostscriptCore, () => PdfError.of({ _tag: 'Engine', engine: 'ghostscript', detail: 'Ghostscript WASM core missing FS or callMain' }, 'PdfSeparation.executeGhostscript')()),
    );

const seedVirtualWorkspace = (fsApi: GhostscriptFs, inputs: readonly { readonly name: string; readonly bytes: Uint8Array }[]): void => {
    fsApi.mkdirTree('/work');
    fsApi.mkdirTree('/out');
    inputs.forEach((file) => {
        fsApi.writeFile(file.name, file.bytes);
    });
};

const cleanVirtualDir = (fsApi: GhostscriptFs, dir: string): void => {
    Option.liftThrowable(() => fsApi.readdir(dir))().pipe(
        Option.match({
            onNone: () => undefined,
            onSome: (entries) => {
                entries
                    .filter((entry) => entry !== '.' && entry !== '..')
                    .forEach((entry) => {
                        Option.liftThrowable(() => fsApi.unlink(`${dir}/${entry}`))();
                    });
            },
        }),
    );
};

const readVirtualFile = (fsApi: GhostscriptFs, dir: string, name: string): Option.Option<{ readonly name: string; readonly bytes: Uint8Array }> =>
    Boolean.match(name === '.' || name === '..', {
        onTrue: () => Option.none(),
        onFalse: () =>
            Option.liftThrowable(() => {
                const fullPath = `${dir}/${name}`;
                const stat = fsApi.stat(fullPath);
                return Boolean.match(fsApi.isFile(stat.mode), {
                    onFalse: () => Option.none<{ readonly name: string; readonly bytes: Uint8Array }>(),
                    onTrue: () => Option.some({ name, bytes: new Uint8Array(fsApi.readFile(fullPath)) }),
                });
            })().pipe(Option.flatten),
    });

const readVirtualDirFiles = (fsApi: GhostscriptFs, dir: string): readonly { readonly name: string; readonly bytes: Uint8Array }[] =>
    Option.liftThrowable(() => fsApi.readdir(dir))().pipe(
        Option.map((entries) => Array.getSomes(entries.map((name) => readVirtualFile(fsApi, dir, name)))),
        Option.getOrElse(() => []),
    );

const invokeGhostscriptMain = (core: GhostscriptCore, args: readonly string[], stderr: readonly string[]): Result.Result<number, PdfError> => {
    try {
        const returned = core.callMain(args);
        return Result.succeed(Predicate.isNumber(returned) ? returned : 0);
    } catch (error) {
        return Predicate.isObject(error) && Predicate.hasProperty(error, 'status') && Predicate.isNumber(error.status)
            ? Result.succeed(error.status)
            : Result.fail(PdfError.of({ _tag: 'Separation', exitCode: -1, detail: stderr.join('\n') || 'Ghostscript invocation aborted' }, 'PdfSeparation.executeGhostscript')(error));
    }
};

const executeGhostscript = (assets: GhostscriptAssets, args: readonly string[], inputs: readonly { readonly name: string; readonly bytes: Uint8Array }[]): Effect.Effect<GhostscriptRunResult, PdfError> =>
    Effect.scoped(
        Effect.gen(function* () {
            const stdout: string[] = [];
            const stderr: string[] = [];
            const core = yield* Effect.acquireRelease(
                instantiateGhostscriptCore(assets, stdout, stderr).pipe(
                    Effect.tap((instance) =>
                        Effect.sync(() => {
                            seedVirtualWorkspace(instance.FS, inputs);
                        }),
                    ),
                ),
                (instance) =>
                    Effect.sync(() => {
                        cleanVirtualDir(instance.FS, '/work');
                        cleanVirtualDir(instance.FS, '/out');
                    }),
            );
            const exitCode = yield* Effect.fromResult(invokeGhostscriptMain(core, args, stderr));
            yield* Effect.filterOrFail(
                Effect.succeed(exitCode),
                (code) => code === 0,
                (code) => PdfError.of({ _tag: 'Separation', exitCode: code, detail: stderr.join('\n') || `Ghostscript exited with status ${code}` }, 'PdfSeparation.executeGhostscript')(),
            );
            return {
                exitCode,
                stdout,
                stderr,
                outputs: readVirtualDirFiles(core.FS, '/out'),
            };
        }),
    );

const parseInkCoverageLines = (lines: readonly string[]): readonly ChannelValues[] =>
    Array.getSomes(
        lines.map((line) =>
            Option.fromNullishOr(INKCOV_LINE_PATTERN.exec(line)?.groups).pipe(
                Option.map((groups) =>
                    ChannelValues.make({
                        cyan: Number.parseFloat(groups['cyan'] ?? '0'),
                        magenta: Number.parseFloat(groups['magenta'] ?? '0'),
                        yellow: Number.parseFloat(groups['yellow'] ?? '0'),
                        black: Number.parseFloat(groups['black'] ?? '0'),
                    }),
                ),
            ),
        ),
    );

const parsePlateOutput = (entry: { readonly name: string; readonly bytes: Uint8Array }): Option.Option<PlateSeparation> =>
    Option.fromNullishOr(TIFFSEP_FILE_PATTERN.exec(entry.name)?.groups).pipe(
        Option.map((groups) => {
            const { page, plate } = groups;
            const pageIndex = Math.max(0, Number.parseInt(page ?? '1', 10) - 1);
            const isComposite = plate === undefined;
            const plateName = plate ?? 'Composite';
            const isSpot = !isComposite && !PROCESS_PLATE_NAMES.has(plateName);
            return PlateSeparation.make({
                pageIndex,
                plateName,
                isComposite,
                isSpot,
                tiffBytes: entry.bytes,
            });
        }),
    );

const computeTacFromCmykPixels = (pageIndex: number, dpi: number, limitPercent: number, data: Uint8Array): TacMeasurement => {
    const pixelCount = Math.floor(data.byteLength / 4);
    const words = new Uint32Array(data.buffer, data.byteOffset, pixelCount);
    const limitByteSum = (limitPercent / 100) * 255;
    const stats = {
        sumTac: 0,
        maxTac: 0,
        overLimit: 0,
        sumC: 0,
        sumM: 0,
        sumY: 0,
        sumK: 0,
        maxC: 0,
        maxM: 0,
        maxY: 0,
        maxK: 0,
    };
    words.forEach((word) => {
        const b0 = word & 0xff;
        const b1 = (word >>> 8) & 0xff;
        const b2 = (word >>> 16) & 0xff;
        const b3 = (word >>> 24) & 0xff;
        const c = IS_LITTLE_ENDIAN ? b0 : b3;
        const m = IS_LITTLE_ENDIAN ? b1 : b2;
        const y = IS_LITTLE_ENDIAN ? b2 : b1;
        const k = IS_LITTLE_ENDIAN ? b3 : b0;
        const tac = c + m + y + k;
        stats.sumTac += tac;
        stats.maxTac = Math.max(stats.maxTac, tac);
        stats.overLimit += tac > limitByteSum ? 1 : 0;
        stats.sumC += c;
        stats.sumM += m;
        stats.sumY += y;
        stats.sumK += k;
        stats.maxC = Math.max(stats.maxC, c);
        stats.maxM = Math.max(stats.maxM, m);
        stats.maxY = Math.max(stats.maxY, y);
        stats.maxK = Math.max(stats.maxK, k);
    });
    const divisor = Math.max(1, pixelCount);
    const maxTacPercent = byteToPercent(stats.maxTac);
    return TacMeasurement.make({
        pageIndex,
        dpi,
        limitPercent,
        maxTacPercent,
        meanTacPercent: byteToPercent(stats.sumTac / divisor),
        overLimitPixelCount: stats.overLimit,
        totalPixels: pixelCount,
        overLimitRatio: stats.overLimit / divisor,
        exceedsLimit: maxTacPercent > limitPercent,
        channelMeanPercent: ChannelValues.make({
            cyan: byteToPercent(stats.sumC / divisor),
            magenta: byteToPercent(stats.sumM / divisor),
            yellow: byteToPercent(stats.sumY / divisor),
            black: byteToPercent(stats.sumK / divisor),
        }),
        channelMaxPercent: ChannelValues.make({
            cyan: byteToPercent(stats.maxC),
            magenta: byteToPercent(stats.maxM),
            yellow: byteToPercent(stats.maxY),
            black: byteToPercent(stats.maxK),
        }),
    });
};

const useNativeKura = (choice: KuraEngineChoice): boolean =>
    Match.value(choice).pipe(
        Match.when('native', () => true),
        Match.when('wasm', () => false),
        Match.when('auto', () => binaryPath() !== null),
        Match.exhaustive,
    );

const convertWithKura = (pdfBytes: Uint8Array, options: ConvertOptions): Effect.Effect<ConversionResult, PdfError> => {
    const sharedOptions = {
        ...(options.password === undefined ? {} : { password: options.password }),
        ...(options.convertColors === undefined ? {} : { convertColors: options.convertColors }),
        ...(options.intent === undefined ? {} : { intent: options.intent }),
        ...(options.destProfile === undefined ? {} : { destProfile: options.destProfile }),
        ...(options.defaultRgb === undefined ? {} : { defaultRgb: options.defaultRgb }),
        ...(options.defaultCmyk === undefined ? {} : { defaultCmyk: options.defaultCmyk }),
        ...(options.defaultGray === undefined ? {} : { defaultGray: options.defaultGray }),
        ...(options.keepSpots === undefined ? {} : { keepSpots: options.keepSpots }),
        ...(options.grayToK === undefined ? {} : { grayToK: options.grayToK }),
        ...(options.rgbGrayToK === undefined ? {} : { rgbGrayToK: options.rgbGrayToK }),
        ...(options.inkLimit === undefined ? {} : { inkLimit: options.inkLimit }),
        ...(options.outlineFonts === undefined ? {} : { outlineFonts: options.outlineFonts }),
        ...(options.imageMaxPpi === undefined ? {} : { imageMaxPpi: options.imageMaxPpi }),
        ...(options.outputCondition === undefined ? {} : { outputCondition: options.outputCondition }),
        ...(options.outputConditionInfo === undefined ? {} : { outputConditionInfo: options.outputConditionInfo }),
        ...(options.registry === undefined ? {} : { registry: options.registry }),
        ...(options.allowVisualRisk === undefined ? {} : { allowVisualRisk: options.allowVisualRisk }),
    };
    const invoke = Boolean.match(useNativeKura(options.engine ?? 'auto'), {
        onTrue: () =>
            Effect.tryPromise({
                try: () => convert(pdfBytes, options.level, sharedOptions),
                catch: PdfError.of({ _tag: 'Conversion', engine: 'kura-pdf', level: options.level, detail: `conversion to ${options.level} failed` }, 'PdfSeparation.convert'),
            }),
        onFalse: () =>
            Effect.tryPromise({
                try: () => import('kura-pdf-wasm').then((wasm) => wasm.convert(pdfBytes, options.level, sharedOptions)),
                catch: PdfError.of({ _tag: 'Conversion', engine: 'kura-pdf-wasm', level: options.level, detail: `conversion to ${options.level} failed` }, 'PdfSeparation.convert'),
            }),
    });
    return invoke.pipe(
        Effect.map((result) =>
            ConversionResult.make({
                pdf: new Uint8Array(result.pdf),
                level: result.level,
                engine: result.engine,
                issues: result.issues.map((issue) =>
                    ConversionIssue.make({
                        code: issue.code,
                        detail: issue.detail,
                        fixed: issue.fixed,
                    }),
                ),
            }),
        ),
    );
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { PdfSeparation };
