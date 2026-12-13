import { type ColorSpace, spaces } from 'colorjs.io/fn';
import { Array, Data, Formatter, Match, Option, Result, Schema, UndefinedOr } from 'effect';
import jsColorEngine from 'jscolorengine';
import { Color } from '#/color';
import { ColorError } from '#/errors';
import type { IccProfile } from '#/icc/profile';
import { Raster } from '#/image/raster';

// --- [TYPES] ---------------------------------------------------------------------------

type Build = (dataFormat: keyof typeof PATHS) => Result.Result<jsColorEngine.Transform, ColorError>;
type Spaces = { readonly input: Option.Option<ColorSpace>; readonly output: Option.Option<ColorSpace> };
type Marks = Pick<jsColorEngine.TransformOptions, 'lutGamutMode' | 'lutGamutLimit' | 'lutGamutMapScale' | 'lutGamutColor' | 'bakeLutGamut'>;

type Alpha = Data.TaggedEnum<{
    Added: object;
    Flattened: { readonly background: Color };
}>;

// --- [CONSTANTS] -----------------------------------------------------------------------

const PATHS = { device: { buildLut: false, roundOutput: false }, int8: { buildLut: true }, int16: { buildLut: true } } as const satisfies Partial<Record<jsColorEngine.DataFormat, jsColorEngine.TransformOptions>>;

const DEPTHS = { Uint8Array: 'int8', Uint8ClampedArray: 'int8', Uint16Array: 'int16' } as const satisfies Record<jsColorEngine.AlphaArray[typeof Symbol.toStringTag], keyof typeof PATHS>;

const LAYOUT = {
    Opaque: Raster.Channels.cases.Opaque.make({ order: ['r', 'g', 'b'] }),
    Straight: Raster.Channels.cases.Straight.make({ order: ['r', 'g', 'b', 'a'] }),
    Premultiplied: Raster.Channels.cases.Premultiplied.make({ order: ['r', 'g', 'b', 'a'] }),
} as const satisfies { readonly [K in Raster['channels']['_tag']]: Extract<Raster['channels'], { readonly _tag: K }> };

// --- [MODELS] --------------------------------------------------------------------------

const Integer = Schema.Union([Schema.Uint8Array, Schema.instanceOf<abstract new () => Uint8ClampedArray>(Uint8ClampedArray), Schema.instanceOf<abstract new () => Uint16Array>(Uint16Array)]);

class Device extends Schema.Opaque<Device>()(Schema.TaggedStruct('Device', { channels: Schema.Int.check(Schema.isGreaterThan(0)), data: Integer })) {}

const Positive = Schema.Finite.check(Schema.isGreaterThan(0));

const GamutCheck = Schema.TaggedUnion({
    None: {},
    Replace: { limit: Positive, color: Color },
    Measure: { scale: Positive },
    Overlay: { scale: Positive, color: Color },
});

// --- [SERVICES] ------------------------------------------------------------------------

class IccTransform implements Disposable {
    // --- [STATE]

    readonly #build: Build;
    readonly #device: jsColorEngine.Transform;
    readonly #spaces: Spaces;
    readonly #luts = new Map<keyof typeof PATHS, Result.Result<jsColorEngine.Transform, ColorError>>();

    private constructor(build: Build, device: jsColorEngine.Transform, ends: Spaces) {
        this.#build = build;
        this.#device = device;
        this.#spaces = ends;
    }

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

    // --- [CONSTRUCTORS]

    static readonly Alpha = Data.taggedEnum<Alpha>();

    static readonly Device = Device;

    static readonly GamutCheck = GamutCheck;

    static readonly #make = (build: Build, ends: Spaces, buildLut?: boolean) =>
        Result.flatMap(build('device'), (device) => {
            const transform = new IccTransform(build, device, ends);
            return buildLut === true ? Result.map(transform.#luts.getOrInsertComputed('int8', build), () => transform) : Result.succeed(transform);
        });

    static readonly of = (
        profiles: Array.NonEmptyReadonlyArray<IccProfile>,
        { intent = 'relative', proofingIntent = 'relative', buildLut, gamut, ...options }: jsColorEngine.TransformOptions & { readonly [K in keyof Marks]?: never } & Partial<Record<'intent' | 'proofingIntent', keyof typeof jsColorEngine.eIntent>> & { readonly gamut?: typeof GamutCheck.Type | undefined } = {},
    ) =>
        Result.gen(function* () {
            const [first, ...rest] = yield* Result.all(Array.map(profiles, (profile) => profile.engine()));
            const chain = [first, ...rest.flatMap((profile, stage) => [jsColorEngine.eIntent[stage === 0 ? intent : proofingIntent], profile])];
            const marks = UndefinedOr.match(gamut, { onUndefined: (): Marks => ({}), onDefined: marksOf });
            return yield* IccTransform.#make(
                (dataFormat) =>
                    Result.try({
                        try: () => {
                            const transform = new jsColorEngine.Transform({ ...options, ...marks, dataFormat, ...PATHS[dataFormat] });
                            transform.createMultiStage(chain);
                            return transform;
                        },
                        catch: ColorError.from({ _tag: 'Transform' }, 'ICC transform'),
                    }),
                { input: Array.headNonEmpty(profiles).space, output: Array.lastNonEmpty(profiles).space },
                buildLut,
            );
        });

    static readonly fromPortableLut = (json: string, options?: { readonly verify?: boolean }) =>
        IccTransform.#make((dataFormat) => Result.try({ try: () => jsColorEngine.Transform.fromJSON(json, { ...options, dataFormat }), catch: ColorError.from({ _tag: 'Transform' }, 'portable LUT') }), { input: Option.none(), output: Option.none() });

    // --- [OPERATIONS]

    convert(color: Color): Result.Result<Color, ColorError> {
        return Option.match(Option.all(this.#spaces), {
            onNone: () => Result.fail(ColorError.of({ _tag: 'Transform' }, color.space.id)),
            onSome: ({ input, output }) =>
                this.convertChannels(color.to(input).coords.map((coord) => coord ?? 0)).pipe(
                    Result.flatMap((channels) => Result.mapError(decodeCoordinates(channels), ColorError.from({ _tag: 'Transform' }, color.space.id))),
                    Result.map((coords) => Color.of(output, coords, color.alpha)),
                ),
        });
    }

    convertChannels(channels: readonly number[]): Result.Result<readonly number[], ColorError> {
        return Result.flatMap(
            Result.liftPredicate(
                channels,
                ({ length }) => length === this.inputChannels,
                ({ length }) => ColorError.of({ _tag: 'Range', expected: this.inputChannels, received: length }, 'channels'),
            ),
            (valid) => Result.try({ try: () => this.#device.transform<number[]>(valid), catch: ColorError.from({ _tag: 'Transform' }, 'channels') }),
        );
    }

    convertBuffer(input: Raster | Device, output?: Alpha): Result.Result<Raster | Device, ColorError> {
        return Result.gen(this, function* () {
            const preserved = Raster.Channels.match({
                Opaque: (channels) => Result.succeed({ channels, run: (lut: jsColorEngine.Transform, data: typeof Integer.Type) => lut.array<Uint8ClampedArray | Uint16Array>(data, false, false) }),
                Straight: (channels) => Result.succeed({ channels, run: (lut: jsColorEngine.Transform, data: typeof Integer.Type) => lut.array<Uint8ClampedArray | Uint16Array>(data, true, true) }),
                Premultiplied: (channels) =>
                    Result.map(requireRgb(this.outputChannels), () => ({ channels, run: (lut: jsColorEngine.Transform, data: typeof Integer.Type, pixels: number) => jsColorEngine.alpha.premultiply(lut.array<Uint8ClampedArray | Uint16Array>(jsColorEngine.alpha.unpremultiply(data, pixels), true, true), pixels) })),
            });
            const layout = yield* Match.value(input).pipe(
                Match.when(isRaster, (raster) =>
                    Result.gen(this, function* () {
                        yield* requireRgb(this.inputChannels);
                        yield* Result.liftPredicate(
                            raster.space,
                            (space) => Option.match(this.#spaces.input, { onNone: () => true, onSome: (bound) => bound === space }),
                            (space) => ColorError.of({ _tag: 'Profile' }, space.id),
                        );
                        const channels = LAYOUT[raster.channels._tag];
                        const data = yield* Result.liftPredicate(raster.reorder(channels.order).data, isIntegerArray, (held: Raster['data']) => ColorError.of({ _tag: 'Transform' }, held[Symbol.toStringTag]));
                        return { channels, data, pixels: raster.width * raster.height, space: Option.some(raster.space), raster: Option.some(raster) };
                    }),
                ),
                Match.orElse(({ channels, data }) =>
                    Array.get([LAYOUT.Opaque, LAYOUT.Straight], channels - this.inputChannels).pipe(
                        Result.fromOption(ColorError.from({ _tag: 'Range', expected: this.inputChannels, received: channels }, 'channels')),
                        Result.map((held) => ({ channels: held, data, pixels: data.length / channels, space: this.#spaces.input, raster: Option.none<Raster>() })),
                    ),
                ),
            );
            const plan = yield* UndefinedOr.match(output, {
                onUndefined: () => preserved(layout.channels),
                onDefined: IccTransform.Alpha.$match({
                    Added: () => Raster.Channels.matchOrElse(layout.channels, { Opaque: () => Result.succeed({ channels: LAYOUT.Straight, run: (lut: jsColorEngine.Transform, data: typeof Integer.Type) => lut.array<Uint8ClampedArray | Uint16Array>(data, false, true) }) }, preserved),
                    Flattened: ({ background }) =>
                        Raster.Channels.matchOrElse(layout.channels, { Opaque: preserved }, (channels) =>
                            Result.gen(this, function* () {
                                yield* requireRgb(this.inputChannels);
                                const space = yield* Result.fromOption(layout.space, ColorError.from({ _tag: 'Profile' }, 'buffer'));
                                const scale = Raster.scale(layout.data);
                                const fill = background.toGamut({ space }).coords.map((coord) => (coord ?? 0) * scale);
                                return {
                                    channels: LAYOUT.Opaque,
                                    run: (lut: jsColorEngine.Transform, data: typeof Integer.Type, pixels: number) => lut.array<Uint8ClampedArray | Uint16Array>(jsColorEngine.alpha.flatten(data, pixels, { background: fill, premultiplied: Raster.Channels.guards.Premultiplied(channels) }), false, false),
                                };
                            }),
                        ),
                }),
            });
            const lut = yield* this.#luts.getOrInsertComputed(DEPTHS[layout.data[Symbol.toStringTag]], this.#build);
            const data = yield* Result.try({ try: () => plan.run(lut, layout.data, layout.pixels), catch: ColorError.from({ _tag: 'Transform' }, 'buffer') });
            return Option.match(Option.all({ raster: layout.raster, space: this.#spaces.output }), {
                onNone: (): Raster | Device => Device.make({ channels: this.outputChannels + plan.channels.order.length - LAYOUT.Opaque.order.length, data }),
                onSome: ({ raster: { width, height }, space }) => Raster.make({ width, height, space, channels: plan.channels, data }),
            });
        });
    }

    toPortableLut(options?: { readonly dataType?: 'u8' | 'u16' }) {
        return Result.flatMap(this.#luts.getOrInsertComputed('int16', this.#build), (lut) => Result.try({ try: () => Formatter.formatJson(lut.toJSON(options)), catch: ColorError.from({ _tag: 'Transform' }, 'portable LUT') }));
    }

    [Symbol.dispose](): void {
        this.#device.releaseWasmMemory();
        this.#luts
            .values()
            .filter(Result.isSuccess)
            .forEach(({ success }) => {
                success.releaseWasmMemory();
            });
        this.#luts.clear();
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const marksOf = GamutCheck.match({
    None: (): Marks => ({ lutGamutMode: 'none' }),
    Replace: ({ limit, color }): Marks => ({ lutGamutMode: 'color', lutGamutLimit: limit, lutGamutColor: labOf(color) }),
    Measure: ({ scale }): Marks => ({ lutGamutMode: 'map', lutGamutMapScale: scale }),
    Overlay: ({ scale, color }): Marks => ({ lutGamutMode: 'colorMap', lutGamutMapScale: scale, lutGamutColor: labOf(color) }),
});

const labOf = (color: Color) => {
    const [L = 0, a = 0, b = 0] = color.to(spaces.Lab).coords.map((coord) => coord ?? 0);
    return jsColorEngine.color.Lab(L, a, b);
};

const requireRgb = (channels: number) =>
    Result.liftPredicate(
        channels,
        (count) => count === LAYOUT.Opaque.order.length,
        (received) => ColorError.of({ _tag: 'Range', expected: LAYOUT.Opaque.order.length, received }, 'channels'),
    );

const decodeCoordinates = Schema.decodeUnknownResult(Color.fields.coords);
const isRaster = Schema.is(Raster);
const isIntegerArray = Schema.is(Integer);

// --- [EXPORTS] -------------------------------------------------------------------------

export { IccTransform };
