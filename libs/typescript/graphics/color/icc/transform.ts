import { Boolean, Function, Match, Option, Result, Schema } from 'effect';
import jsColorEngine from 'jscolorengine';
import { ColorError } from '#/error';
import type { IccProfile } from '#/icc/profile';

// --- [TYPES] ---------------------------------------------------------------------------

interface PipelineOptions {
    readonly bpc?: boolean;
    readonly buildLut?: boolean;
    readonly lutGridPoints3D?: number;
}

type PlanKind =
    | {
          readonly _tag: 'Pair';
          readonly input: IccProfile;
          readonly output: IccProfile;
          readonly intent: (typeof Intent)['Type'];
      }
    | {
          readonly _tag: 'DeviceLink';
          readonly profile: IccProfile;
      }
    | {
          readonly _tag: 'Proof';
          readonly source: IccProfile;
          readonly target: IccProfile;
          readonly display: IccProfile;
          readonly renderingIntent: (typeof Intent)['Type'];
          readonly proofingIntent: (typeof Intent)['Type'];
      };

interface TransformPlan {
    readonly kind: PlanKind;
    readonly bpc: boolean;
    readonly lutGridPoints3D?: number;
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const ENGINE_CACHE = new WeakMap<IccProfile, jsColorEngine.Profile>();

// --- [MODELS] --------------------------------------------------------------------------

const Intent = Schema.Literals(['perceptual', 'relative', 'saturation', 'absolute']);
const JsonString = Schema.fromJsonString(Schema.Unknown);

// --- [SERVICES] ------------------------------------------------------------------------

class IccTransform {
    // --- [SCHEMAS]

    static readonly Intent = Intent;

    // --- [STATE]

    readonly #plan: TransformPlan | undefined;
    readonly #deviceTransform: jsColorEngine.Transform | undefined;
    #int8Transform: jsColorEngine.Transform | undefined;
    #int16Transform: jsColorEngine.Transform | undefined;

    readonly inputChannels: number;
    readonly outputChannels: number;
    readonly usesBpc: boolean;
    readonly hasLut: boolean;

    private constructor(plan: TransformPlan | undefined, deviceTransform: jsColorEngine.Transform | undefined, int8Transform: jsColorEngine.Transform | undefined, int16Transform: jsColorEngine.Transform | undefined) {
        const primary = deviceTransform ?? int8Transform ?? int16Transform;
        this.#plan = plan;
        this.#deviceTransform = deviceTransform;
        this.#int8Transform = int8Transform;
        this.#int16Transform = int16Transform;
        this.inputChannels = primary?.inputChannels ?? 0;
        this.outputChannels = primary?.outputChannels ?? 0;
        this.usesBpc = primary?.usesBPC ?? false;
        this.hasLut = int8Transform?.hasLut() === true || int16Transform?.hasLut() === true || deviceTransform?.hasLut() === true;
    }

    // --- [CONSTRUCTORS]

    static readonly #fromPlan = (kind: PlanKind, options: PipelineOptions & { readonly bpc: boolean }, subject: string): Result.Result<IccTransform, ColorError> =>
        Result.gen(function* () {
            const plan: TransformPlan = {
                kind,
                bpc: options.bpc,
                ...(options.lutGridPoints3D === undefined ? {} : { lutGridPoints3D: options.lutGridPoints3D }),
            };
            const device = yield* buildEngineTransform(plan, 'device', false, subject);
            const int8 = options.buildLut === true ? yield* buildEngineTransform(plan, 'int8', true, subject) : undefined;
            return new IccTransform(plan, device, int8, undefined);
        });

    static readonly create = (input: IccProfile, output: IccProfile, options?: PipelineOptions & { readonly intent?: (typeof Intent)['Type'] }): Result.Result<IccTransform, ColorError> =>
        IccTransform.#fromPlan({ _tag: 'Pair', input, output, intent: options?.intent ?? 'relative' }, { bpc: true, ...options }, `${input.name || 'input'}->${output.name || 'output'}`);

    static readonly deviceLink = (profile: IccProfile, options?: Pick<PipelineOptions, 'bpc' | 'buildLut'>): Result.Result<IccTransform, ColorError> => IccTransform.#fromPlan({ _tag: 'DeviceLink', profile }, { bpc: false, ...options }, profile.name || 'device-link');

    static readonly proof = (
        source: IccProfile,
        target: IccProfile,
        display: IccProfile,
        options?: PipelineOptions & {
            readonly renderingIntent?: (typeof Intent)['Type'];
            readonly proofingIntent?: (typeof Intent)['Type'];
        },
    ): Result.Result<IccTransform, ColorError> =>
        IccTransform.#fromPlan({ _tag: 'Proof', source, target, display, renderingIntent: options?.renderingIntent ?? 'relative', proofingIntent: options?.proofingIntent ?? 'relative' }, { bpc: true, ...options }, `${source.name || 'source'}->${target.name || 'target'}->${display.name || 'display'}`);

    static readonly fromPortableLut = (json: string, options?: { readonly verify?: boolean }): Result.Result<IccTransform, ColorError> =>
        Result.try({
            try: () => jsColorEngine.Transform.fromJSON(json, options?.verify === undefined ? undefined : { verify: options.verify }),
            catch: ColorError.of({ _tag: 'Transform', detail: 'failed to restore portable LUT transform' }, 'portable-lut'),
        }).pipe(Result.map((restored) => new IccTransform(undefined, undefined, restored.dataFormat === 'int16' ? undefined : restored, restored.dataFormat === 'int16' ? restored : undefined)));

    // --- [OPERATIONS]

    #ensureLut(is16: boolean, allowFallback: boolean, subject: string): Result.Result<jsColorEngine.Transform, ColorError> {
        const primary = is16 ? this.#int16Transform : this.#int8Transform;
        const fallback = is16 ? this.#int8Transform : this.#int16Transform;
        return Option.match(Option.fromUndefinedOr(primary ?? (allowFallback ? fallback : undefined)), {
            onSome: Result.succeed,
            onNone: () =>
                Option.match(Option.fromUndefinedOr(this.#plan), {
                    onNone: () => Result.fail(ColorError.of({ _tag: 'Transform', detail: `no ${is16 ? '16-bit' : '8-bit'} LUT kernel available` }, subject)()),
                    onSome: (plan) =>
                        Result.map(buildEngineTransform(plan, is16 ? 'int16' : 'int8', true, subject), (built) => {
                            Boolean.match(is16, {
                                onTrue: () => {
                                    this.#int16Transform = built;
                                },
                                onFalse: () => {
                                    this.#int8Transform = built;
                                },
                            });
                            return built;
                        }),
                }),
        });
    }

    convertColor(channels: readonly number[]): Result.Result<readonly number[], ColorError> {
        return Option.match(Option.fromUndefinedOr(this.#deviceTransform), {
            onNone: () => Result.fail(ColorError.of({ _tag: 'Transform', detail: 'device f64 pipeline unavailable on portable LUT transform' }, 'convertColor')()),
            onSome: (transform) =>
                Boolean.match(channels.length === this.inputChannels, {
                    onFalse: () => Result.fail(ColorError.of({ _tag: 'Range', detail: `expected ${this.inputChannels} channels, received ${channels.length}` }, 'convertColor')()),
                    onTrue: () =>
                        Result.try({
                            try: () => transform.transform<number[]>([...channels]),
                            catch: ColorError.of({ _tag: 'Transform', detail: 'color conversion failed' }, 'convertColor'),
                        }),
                }),
        });
    }

    convertBuffer(
        pixels: Uint8Array | Uint8ClampedArray | Uint16Array,
        options?: {
            readonly inputHasAlpha?: boolean;
            readonly outputHasAlpha?: boolean;
            readonly preserveAlpha?: boolean;
        },
    ): Result.Result<Uint8ClampedArray | Uint16Array, ColorError> {
        const is16 = pixels instanceof Uint16Array;
        const inputHasAlpha = options?.inputHasAlpha ?? false;
        const outputHasAlpha = options?.outputHasAlpha ?? inputHasAlpha;
        const preserveAlpha = options?.preserveAlpha ?? (inputHasAlpha && outputHasAlpha);
        return Result.flatMap(this.#ensureLut(is16, false, 'convertBuffer'), (lut) =>
            Result.try({
                try: () => {
                    const out = lut.array<Uint8ClampedArray | Uint16Array>(pixels, inputHasAlpha, outputHasAlpha, preserveAlpha);
                    return Boolean.match(out instanceof Uint8ClampedArray || out instanceof Uint16Array, {
                        onTrue: () => out,
                        onFalse: () => (is16 ? new Uint16Array(out) : new Uint8ClampedArray(out)),
                    });
                },
                catch: ColorError.of({ _tag: 'Transform', detail: 'buffer conversion failed' }, 'convertBuffer'),
            }),
        );
    }

    toPortableLut(options?: { readonly dataType?: 'u8' | 'u16' }): Result.Result<string, ColorError> {
        const dataType = options?.dataType ?? 'u16';
        return Result.flatMap(this.#ensureLut(dataType === 'u16', true, 'toPortableLut'), (lut) =>
            Result.try({
                try: () => lut.toJSON({ dataType }),
                catch: ColorError.of({ _tag: 'Transform', detail: 'failed to serialize portable LUT' }, 'toPortableLut'),
            }).pipe(Result.flatMap((jsonObject) => Schema.encodeResult(JsonString)(jsonObject).pipe(Result.mapError(ColorError.of({ _tag: 'Transform', detail: 'failed to encode portable LUT JSON' }, 'toPortableLut'))))),
        );
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const resolveEngineProfile = (profile: IccProfile): Result.Result<jsColorEngine.Profile, ColorError> =>
    Option.match(Option.fromUndefinedOr(ENGINE_CACHE.get(profile)), {
        onSome: Result.succeed,
        onNone: () =>
            Result.try({
                try: () => {
                    const raw = new jsColorEngine.Profile();
                    Option.match(profile.bytes, {
                        onSome: (bytes) => {
                            raw.loadBinary(bytes, null, true);
                        },
                        onNone: () =>
                            Option.match(profile.virtualName, {
                                onSome: (virtualName) => {
                                    raw.loadVirtualProfile(virtualName);
                                },
                                onNone: Function.constVoid,
                            }),
                    });
                    return raw;
                },
                catch: ColorError.of({ _tag: 'Profile', detail: 'failed to load ICC profile handle' }, profile.name),
            }).pipe(
                Result.filterOrFail(
                    (raw) => raw.loaded && !raw.loadError && raw.lastError.err === 0,
                    (raw) => ColorError.of({ _tag: 'Profile', detail: raw.lastError.err !== 0 && raw.lastError.text.trim().length > 0 ? raw.lastError.text.trim() : 'profile is not loaded' }, profile.name)(),
                ),
                Result.map((raw) => {
                    ENGINE_CACHE.set(profile, raw);
                    return raw;
                }),
            ),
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

const buildEngineTransform = (plan: TransformPlan, dataFormat: 'device' | 'int8' | 'int16', buildLut: boolean, subject: string): Result.Result<jsColorEngine.Transform, ColorError> => {
    const options: jsColorEngine.TransformOptions = {
        dataFormat,
        BPC: plan.bpc,
        buildLut,
        roundOutput: dataFormat !== 'device',
        ...(plan.kind._tag !== 'DeviceLink' && plan.lutGridPoints3D !== undefined ? { lutGridPoints3D: plan.lutGridPoints3D } : {}),
    };
    return Match.value(plan.kind).pipe(
        Match.tagsExhaustive({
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
