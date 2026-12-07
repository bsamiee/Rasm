import { Match, Option, Predicate, Result, Schema, Struct } from 'effect';
import jsColorEngine from 'jscolorengine';
import { ColorError } from '#/error';
import { IccEngine } from '#/icc/engine';
import type { IccProfile } from '#/icc/profile';

// --- [TYPES] ---------------------------------------------------------------------------

type Intent = 'perceptual' | 'relative' | 'saturation' | 'absolute';
type LutFormat = 'int8' | 'int16';

interface PipelineOptions {
    readonly bpc?: boolean | readonly boolean[];
    readonly buildLut?: boolean;
    readonly lutGridPoints3D?: number;
    readonly lutGridPoints4D?: number;
    readonly lutGamutMode?: jsColorEngine.GamutMode;
    readonly lutGamutLimit?: number;
    readonly lutGamutColor?: readonly [number, number, number];
}

type PlanKind =
    | { readonly _tag: 'Pair'; readonly input: IccProfile; readonly output: IccProfile; readonly intent: Intent }
    | { readonly _tag: 'DeviceLink'; readonly profile: IccProfile }
    | { readonly _tag: 'Proof'; readonly source: IccProfile; readonly target: IccProfile; readonly display: IccProfile; readonly renderingIntent: Intent; readonly proofingIntent: Intent }
    | { readonly _tag: 'PortableLut'; readonly json: string; readonly verify?: boolean };

interface TransformPlan extends Omit<PipelineOptions, 'buildLut'> {
    readonly kind: PlanKind;
    readonly bpc: boolean | readonly boolean[];
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const ENGINE_CACHE = new WeakMap<IccProfile, jsColorEngine.Profile>();

// --- [MODELS] --------------------------------------------------------------------------

const Intent = Schema.Literals<readonly Intent[]>(['perceptual', 'relative', 'saturation', 'absolute']);
const JsonString = Schema.fromJsonString(Schema.Unknown);

// --- [SERVICES] ------------------------------------------------------------------------

class IccTransform {
    // --- [SCHEMAS]

    static readonly Intent = Intent;

    // --- [STATE]

    readonly #plan: TransformPlan;
    readonly #deviceTransform: jsColorEngine.Transform;
    readonly #luts: Map<LutFormat, jsColorEngine.Transform>;
    readonly inputChannels: number;
    readonly outputChannels: number;
    readonly usesBpc: boolean;

    private constructor(plan: TransformPlan, deviceTransform: jsColorEngine.Transform, luts: ReadonlyMap<LutFormat, jsColorEngine.Transform>) {
        this.#plan = plan;
        this.#deviceTransform = deviceTransform;
        this.#luts = new Map(luts);
        this.inputChannels = deviceTransform.inputChannels;
        this.outputChannels = deviceTransform.outputChannels;
        this.usesBpc = deviceTransform.usesBPC;
    }

    get hasLut(): boolean {
        return [...this.#luts.values()].some((lut) => lut.hasLut()) || this.#deviceTransform.hasLut();
    }

    // --- [CONSTRUCTORS]

    static readonly #fromPlan = (kind: PlanKind, options: PipelineOptions & { readonly bpc: boolean | readonly boolean[] }, subject: string): Result.Result<IccTransform, ColorError> =>
        Result.gen(function* () {
            const plan: TransformPlan = { kind, ...Struct.omit(options, ['buildLut']) };
            const device = yield* buildEngineTransform(plan, 'device', false, subject);
            const luts = new Map<LutFormat, jsColorEngine.Transform>(options.buildLut === true ? [['int8', yield* buildEngineTransform(plan, 'int8', true, subject)]] : []);
            return new IccTransform(plan, device, luts);
        });

    static readonly create = (input: IccProfile, output: IccProfile, options?: PipelineOptions & { readonly intent?: Intent }): Result.Result<IccTransform, ColorError> =>
        IccTransform.#fromPlan({ _tag: 'Pair', input, output, intent: options?.intent ?? 'relative' }, { bpc: true, ...options }, `${input.name || 'input'}->${output.name || 'output'}`);

    static readonly deviceLink = (profile: IccProfile, options?: PipelineOptions): Result.Result<IccTransform, ColorError> => IccTransform.#fromPlan({ _tag: 'DeviceLink', profile }, { bpc: false, ...options }, profile.name || 'device-link');

    static readonly proof = (source: IccProfile, target: IccProfile, display: IccProfile, options?: PipelineOptions & { readonly renderingIntent?: Intent; readonly proofingIntent?: Intent }): Result.Result<IccTransform, ColorError> =>
        IccTransform.#fromPlan({ _tag: 'Proof', source, target, display, renderingIntent: options?.renderingIntent ?? 'relative', proofingIntent: options?.proofingIntent ?? 'relative' }, { bpc: true, ...options }, `${source.name || 'source'}->${target.name || 'target'}->${display.name || 'display'}`);

    static readonly fromPortableLut = (json: string, options?: { readonly verify?: boolean }): Result.Result<IccTransform, ColorError> => IccTransform.#fromPlan({ _tag: 'PortableLut', json, ...(options?.verify === undefined ? {} : { verify: options.verify }) }, { bpc: false }, 'portable-lut');

    // --- [OPERATIONS]

    #ensureLut(format: LutFormat, allowFallback: boolean, subject: string): Result.Result<jsColorEngine.Transform, ColorError> {
        const fallbackFormat: LutFormat = format === 'int16' ? 'int8' : 'int16';
        return Option.match(Option.fromUndefinedOr(this.#luts.get(format) ?? (allowFallback ? this.#luts.get(fallbackFormat) : undefined)), {
            onSome: Result.succeed,
            onNone: () =>
                Result.map(buildEngineTransform(this.#plan, format, true, subject), (built) => {
                    this.#luts.set(format, built);
                    return built;
                }),
        });
    }

    convertColor(channels: readonly number[]): Result.Result<readonly number[], ColorError> {
        return channels.length === this.inputChannels
            ? Result.try({
                  try: () => this.#deviceTransform.transform<number[]>([...channels]),
                  catch: ColorError.of({ _tag: 'Transform', detail: 'color conversion failed' }, 'convertColor'),
              })
            : Result.fail(ColorError.of({ _tag: 'Range', detail: `expected ${this.inputChannels} channels, received ${channels.length}` }, 'convertColor')());
    }

    convertBuffer(pixels: Uint8Array | Uint8ClampedArray | Uint16Array, options?: { readonly inputHasAlpha?: boolean; readonly outputHasAlpha?: boolean; readonly preserveAlpha?: boolean }): Result.Result<Uint8ClampedArray | Uint16Array, ColorError> {
        const is16 = pixels instanceof Uint16Array;
        const inputHasAlpha = options?.inputHasAlpha ?? false;
        const outputHasAlpha = options?.outputHasAlpha ?? inputHasAlpha;
        const preserveAlpha = options?.preserveAlpha ?? (inputHasAlpha && outputHasAlpha);
        return Result.flatMap(this.#ensureLut(is16 ? 'int16' : 'int8', false, 'convertBuffer'), (lut) =>
            Result.try({
                try: () => {
                    const out = lut.array<Uint8ClampedArray | Uint16Array>(pixels, inputHasAlpha, outputHasAlpha, preserveAlpha);
                    const wrap = () => (is16 ? new Uint16Array(out) : new Uint8ClampedArray(out));
                    return out instanceof Uint8ClampedArray || out instanceof Uint16Array ? out : wrap();
                },
                catch: ColorError.of({ _tag: 'Transform', detail: 'buffer conversion failed' }, 'convertBuffer'),
            }),
        );
    }

    toPortableLut(options?: { readonly dataType?: 'u8' | 'u16' }): Result.Result<string, ColorError> {
        const dataType = options?.dataType ?? 'u16';
        return Result.flatMap(this.#ensureLut(dataType === 'u16' ? 'int16' : 'int8', true, 'toPortableLut'), (lut) =>
            Result.try({
                try: () => lut.toJSON({ dataType }),
                catch: ColorError.of({ _tag: 'Transform', detail: 'failed to serialize portable LUT' }, 'toPortableLut'),
            }).pipe(Result.flatMap((jsonObject) => Schema.encodeResult(JsonString)(jsonObject).pipe(Result.mapError(ColorError.of({ _tag: 'Transform', detail: 'failed to encode portable LUT JSON' }, 'toPortableLut'))))),
        );
    }

    [Symbol.dispose](): void {
        this.#deviceTransform.releaseWasmMemory();
        this.#luts.forEach((lut) => {
            lut.releaseWasmMemory();
        });
        this.#luts.clear();
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const loadFromProfile = (profile: IccProfile): Result.Result<jsColorEngine.Profile, ColorError> =>
    Option.match(profile.bytes, {
        onSome: (bytes) => IccEngine.loadBinary(bytes, profile.name),
        onNone: () =>
            Option.match(profile.virtualName, {
                onSome: (virtualName) => IccEngine.loadVirtual(virtualName, profile.name),
                onNone: () => Result.fail(ColorError.of({ _tag: 'Profile', detail: 'profile has neither bytes nor virtual name' }, profile.name)()),
            }),
    });

const resolveEngineProfile = (profile: IccProfile): Result.Result<jsColorEngine.Profile, ColorError> =>
    Option.match(Option.fromUndefinedOr(ENGINE_CACHE.get(profile)), {
        onSome: Result.succeed,
        onNone: () =>
            Result.map(loadFromProfile(profile), (raw) => {
                ENGINE_CACHE.set(profile, raw);
                return raw;
            }),
    });

const createEngineTransform = (options: jsColorEngine.TransformOptions, wire: (transform: jsColorEngine.Transform) => void, subject: string): Result.Result<jsColorEngine.Transform, ColorError> =>
    Result.try({
        try: () => {
            const transform = new jsColorEngine.Transform(options);
            wire(transform);
            return transform;
        },
        catch: ColorError.of({ _tag: 'Transform', detail: 'failed to build ICC transform pipeline' }, subject),
    });

const buildEngineTransform = (plan: TransformPlan, dataFormat: 'device' | LutFormat, buildLut: boolean, subject: string): Result.Result<jsColorEngine.Transform, ColorError> => {
    const gamutColor = plan.lutGamutColor === undefined ? undefined : jsColorEngine.color.Lab(plan.lutGamutColor[0], plan.lutGamutColor[1], plan.lutGamutColor[2]);
    const options: jsColorEngine.TransformOptions = {
        dataFormat,
        BPC: Predicate.isBoolean(plan.bpc) ? plan.bpc : [...plan.bpc],
        buildLut,
        roundOutput: dataFormat !== 'device',
        ...(plan.kind._tag !== 'DeviceLink' && plan.lutGridPoints3D !== undefined ? { lutGridPoints3D: plan.lutGridPoints3D } : {}),
        ...(plan.kind._tag !== 'DeviceLink' && plan.lutGridPoints4D !== undefined ? { lutGridPoints4D: plan.lutGridPoints4D } : {}),
        ...(plan.lutGamutMode === undefined ? {} : { lutGamutMode: plan.lutGamutMode }),
        ...(plan.lutGamutLimit === undefined ? {} : { lutGamutLimit: plan.lutGamutLimit }),
        ...(gamutColor === undefined ? {} : { lutGamutColor: gamutColor }),
    };
    return Match.value(plan.kind).pipe(
        Match.tagsExhaustive({
            PortableLut: ({ json, verify }) =>
                Result.try({
                    try: () => jsColorEngine.Transform.fromJSON(json, { dataFormat, ...(verify === undefined ? {} : { verify }) }),
                    catch: ColorError.of({ _tag: 'Transform', detail: 'failed to restore portable LUT transform' }, subject),
                }),
            DeviceLink: ({ profile }) => Result.flatMap(resolveEngineProfile(profile), (resolved) => createEngineTransform(options, (transform) => transform.create(resolved), subject)),
            Pair: ({ input, output, intent }) => Result.flatMap(Result.all([resolveEngineProfile(input), resolveEngineProfile(output)]), ([inProfile, outProfile]) => createEngineTransform(options, (transform) => transform.create(inProfile, outProfile, jsColorEngine.eIntent[intent]), subject)),
            Proof: ({ source, target, display, renderingIntent, proofingIntent }) =>
                Result.flatMap(Result.all([resolveEngineProfile(source), resolveEngineProfile(target), resolveEngineProfile(display)]), ([srcProfile, dstProfile, dispProfile]) =>
                    createEngineTransform(options, (transform) => transform.createMultiStage([srcProfile, jsColorEngine.eIntent[renderingIntent], dstProfile, jsColorEngine.eIntent[proofingIntent], dispProfile]), subject),
                ),
        }),
    );
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { IccTransform };
