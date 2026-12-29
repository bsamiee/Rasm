import { type ColorSpace, spaces } from 'colorjs.io/fn';
import { Array, Data, Option, Record, Result, Schema, UndefinedOr } from 'effect';
import jsColorEngine from 'jscolorengine';
import { Color } from '#/color';
import { ColorError } from '#/errors';
import type { IccProfile } from '#/icc/profile';
import { Bitmap } from '#/image/bitmap';

// --- [VALUES] --------------------------------------------------------------------------

const CHANNELS = Record.map(Bitmap.Channels.cases, (schema) => schema.make({}));

// --- [TYPES] ---------------------------------------------------------------------------

type Build = (options: jsColorEngine.TransformOptions & { readonly dataFormat: jsColorEngine.DataFormat }) => Result.Result<jsColorEngine.Transform, ColorError>;

type Spaces = { readonly input: Option.Option<ColorSpace>; readonly output: Option.Option<ColorSpace> };

type LutGamut = Pick<jsColorEngine.TransformOptions, 'lutGamutMode' | 'lutGamutLimit' | 'lutGamutMapScale' | 'lutGamutColor' | 'bakeLutGamut'>;

type Alpha = Data.TaggedEnum<{ Added: object; Flattened: { readonly background: Color } }>;

const Integer = Schema.Union([Schema.Uint8Array, Schema.instanceOf<abstract new () => Uint8ClampedArray>(Uint8ClampedArray), Schema.instanceOf<abstract new () => Uint16Array>(Uint16Array)]);

const DeviceBuffer = Schema.TaggedStruct('DeviceBuffer', { channels: Schema.Int.check(Schema.isGreaterThan(0)), data: Integer });

const Positive = Schema.Finite.check(Schema.isGreaterThan(0));

const GamutCheck = Schema.TaggedUnion({ Replace: { limit: Positive, color: Color }, Measure: { scale: Positive }, Overlay: { scale: Positive, color: Color } });

class IccTransform implements Disposable {
    readonly #build: Build;
    readonly #device: jsColorEngine.Transform;
    readonly #spaces: Spaces;
    readonly #luts = new Map<'int8' | 'int16', ReturnType<Build>>();

    private constructor(build: Build, device: jsColorEngine.Transform, ends: Spaces) {
        this.#build = build;
        this.#device = device;
        this.#spaces = ends;
    }

    static readonly Alpha = Data.taggedEnum<Alpha>();

    static readonly DeviceBuffer = DeviceBuffer;

    static readonly GamutCheck = GamutCheck;

    static readonly #make = (subject: string, ends: Spaces, create: (options: Parameters<Build>[0]) => jsColorEngine.Transform, buildLut = false) => {
        const build: Build = (options) => Result.try({ try: () => create(options), catch: ColorError.from({ _tag: 'Transform' }, subject) });
        return Result.flatMap(build({ dataFormat: 'device', buildLut: false, roundOutput: false }), (device) => {
            const transform = new IccTransform(build, device, ends);
            const ready = buildLut ? transform.#lut('int8') : Result.succeed(device);
            return Result.mapBoth(ready, {
                onSuccess: () => transform,
                onFailure: (error) => {
                    transform[Symbol.dispose]();
                    return error;
                },
            });
        });
    };

    static readonly of = (
        profiles: Array.NonEmptyReadonlyArray<IccProfile>,
        { intent = 'relative', proofingIntent = 'relative', buildLut, gamut, ...options }: jsColorEngine.TransformOptions & { readonly [K in keyof LutGamut]?: never } & Partial<Record<'intent' | 'proofingIntent', keyof typeof jsColorEngine.eIntent>> & { readonly gamut?: typeof GamutCheck.Type | undefined } = {},
    ) =>
        Result.flatMap(Result.all(Array.map(profiles, (profile) => profile.load())), ([first, ...rest]) => {
            const chain = [first, ...rest.flatMap((profile, stage) => [jsColorEngine.eIntent[stage === 0 ? intent : proofingIntent], profile])];
            const gamutOptions = UndefinedOr.map(gamut, lutGamut);
            return IccTransform.#make(
                'ICC transform',
                { input: Array.headNonEmpty(profiles).space, output: Array.lastNonEmpty(profiles).space },
                (format) => {
                    const transform = new jsColorEngine.Transform({ ...options, ...gamutOptions, ...format });
                    transform.createMultiStage(chain);
                    return transform;
                },
                buildLut,
            );
        });

    static readonly fromPortableLut = (json: string, options?: { readonly verify?: boolean }) =>
        Result.flatMap(Result.mapError(decodePortable(json), ColorError.from({ _tag: 'Transform' }, 'portable LUT')), ({ spaces: ends, ...lut }) =>
            IccTransform.#make('portable LUT', { input: Option.fromUndefinedOr(ends?.input), output: Option.fromUndefinedOr(ends?.output) }, ({ dataFormat }) => jsColorEngine.Transform.fromJSON(lut, { ...options, dataFormat })),
        );

    get inputChannels(): number {
        return this.#device.inputChannels;
    }

    get outputChannels(): number {
        return this.#device.outputChannels;
    }

    get usesBpc(): boolean {
        return this.#device.usesBPC;
    }

    get hasLut(): boolean {
        return this.#device.hasLut() || this.#luts.values().some((lut) => Result.isSuccess(lut) && lut.success.hasLut());
    }

    // --- [CONVERSIONS]

    apply(input: Color): Result.Result<Color, ColorError>;
    apply(input: Bitmap, alpha?: Alpha): Result.Result<Bitmap, ColorError>;
    apply(input: Color | Bitmap, alpha?: Alpha): Result.Result<Color | Bitmap, ColorError> {
        return Result.gen(this, function* () {
            const missing = ColorError.from({ _tag: 'Profile' }, input.space.id);
            const space = yield* Result.fromOption(this.#spaces.output, missing);
            return Bitmap.is(input)
                ? yield* Result.map(this.toDevice(input, alpha), ({ channels: count, data }) => {
                      const { width, height, channels: own } = input;
                      const rgba = Bitmap.Channels.guards.Premultiplied(own) ? CHANNELS.Premultiplied : CHANNELS.Straight;
                      const channels = count === this.outputChannels ? CHANNELS.Opaque : rgba;
                      const samples = Bitmap.Channels.guards.Premultiplied(channels) ? jsColorEngine.alpha.premultiply(data, width * height) : data;
                      return Bitmap.make({ width, height, space, channels, data: samples }).arrange({ channels: channels._tag === own._tag ? own : channels });
                  })
                : Color.fromPlain({ space, coords: yield* this.applyChannels(input.components(yield* Result.fromOption(this.#spaces.input, missing))), alpha: input.alpha });
        });
    }

    applyChannels(channels: readonly number[]): Result.Result<readonly number[], ColorError> {
        return Result.flatMap(
            Result.liftPredicate(
                channels,
                ({ length }) => length === this.inputChannels,
                ({ length }) => ColorError.of({ _tag: 'Range', expected: this.inputChannels, received: length }, 'channels'),
            ),
            (valid) => Result.try({ try: () => this.#device.transform<number[]>(valid), catch: ColorError.from({ _tag: 'Transform' }, 'channels') }),
        );
    }

    toDevice(input: Bitmap | typeof DeviceBuffer.Type, alpha?: Alpha): Result.Result<typeof DeviceBuffer.Type, ColorError> {
        return Result.gen(this, function* () {
            const { channels, data } = Bitmap.is(input) ? yield* this.#samplesOf(input) : input;
            const extraChannels = yield* Result.liftPredicate(
                channels - this.inputChannels,
                (extra) => extra === 0 || extra === 1,
                () => ColorError.of({ _tag: 'Range', expected: this.inputChannels, received: channels }, 'channels'),
            );
            const flatten = alpha !== undefined && IccTransform.Alpha.$is('Flattened')(alpha);
            const inputHasAlpha = extraChannels === 1 && !flatten;
            const outputHasAlpha = inputHasAlpha || (alpha !== undefined && IccTransform.Alpha.$is('Added')(alpha));
            const samples = flatten && extraChannels === 1 ? yield* flattenAlpha(data, alpha.background, Bitmap.is(input) ? Option.some(input.space) : this.#spaces.input) : data;
            const lut = yield* this.#lut(data instanceof Uint16Array ? 'int16' : 'int8');
            return yield* Result.try({ try: () => DeviceBuffer.make({ channels: this.outputChannels + (outputHasAlpha ? 1 : 0), data: lut.array<Uint8ClampedArray | Uint16Array>(samples, inputHasAlpha, outputHasAlpha) }), catch: ColorError.from({ _tag: 'Transform' }, 'buffer') });
        });
    }

    toPortableLut(options?: { readonly dataType?: 'u8' | 'u16' }) {
        return Result.flatMap(this.#lut('int16'), (lut) => Result.try({ try: () => encodePortable({ ...lut.toJSON(options), spaces: Record.getSomes(this.#spaces) }), catch: ColorError.from({ _tag: 'Transform' }, 'portable LUT') }));
    }

    [Symbol.dispose](): void {
        [Result.succeed(this.#device), ...this.#luts.values()].filter(Result.isSuccess).forEach(({ success }) => {
            success.releaseWasmMemory();
        });
        this.#luts.clear();
    }

    #lut(dataFormat: 'int8' | 'int16') {
        return this.#luts.getOrInsertComputed(dataFormat, () => this.#build({ dataFormat, buildLut: true }));
    }

    #samplesOf(bitmap: Bitmap) {
        const channels = CHANNELS[bitmap.channels._tag];
        return Result.liftPredicate(
            bitmap,
            ({ space }) => Option.match(this.#spaces.input, { onNone: () => this.inputChannels === CHANNELS.Opaque.order.length, onSome: (bound) => bound === space }),
            ({ space }) => ColorError.of({ _tag: 'Profile' }, space.id),
        ).pipe(
            Result.flatMap((accepted) => Result.liftPredicate(accepted.arrange({ channels }).data, isIntegerArray, (samples: Bitmap['data']) => ColorError.of({ _tag: 'Transform' }, samples[Symbol.toStringTag]))),
            Result.map((data) => ({ channels: channels.order.length, data: Bitmap.Channels.guards.Premultiplied(channels) ? jsColorEngine.alpha.unpremultiply(data, bitmap.width * bitmap.height) : data })),
        );
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const lutGamut = GamutCheck.match({
    Replace: ({ limit, color }): LutGamut => ({ lutGamutMode: 'color', lutGamutLimit: limit, lutGamutColor: labOf(color) }),
    Measure: ({ scale }): LutGamut => ({ lutGamutMode: 'map', lutGamutMapScale: scale }),
    Overlay: ({ scale, color }): LutGamut => ({ lutGamutMode: 'colorMap', lutGamutMapScale: scale, lutGamutColor: labOf(color) }),
});

const labOf = (color: Color) => jsColorEngine.color.Lab(...color.components(spaces.Lab));

const flattenAlpha = (data: typeof Integer.Type, background: Color, source: Option.Option<ColorSpace>) =>
    Result.map(Result.fromOption(source, ColorError.from({ _tag: 'Profile' }, 'background')), (space) => {
        const fill = background.toGamut({ space }).components(space);
        return jsColorEngine.alpha.flatten(data, data.length / (fill.length + 1), { background: fill.map((component) => component * Bitmap.maxSample(data)), premultiplied: false });
    });

const Portable = Schema.fromJsonString(Schema.StructWithRest(Schema.Struct({ spaces: Schema.optionalKey(Schema.Struct({ input: Schema.optionalKey(Color.fields.space), output: Schema.optionalKey(Color.fields.space) })) }), [Schema.Record(Schema.String, Schema.Unknown)]));

const decodePortable = Schema.decodeResult(Portable);

const encodePortable = Schema.encodeSync(Portable);

const isIntegerArray = Schema.is(Integer);

// --- [EXPORTS] -------------------------------------------------------------------------

export { IccTransform };
