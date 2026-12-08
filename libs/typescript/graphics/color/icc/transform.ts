import type { ColorSpace } from 'colorjs.io/fn';
import { Array, Data, Formatter, Match, Option, Result, Schema } from 'effect';
import jsColorEngine from 'jscolorengine';
import { Color } from '#/color';
import { ColorError } from '#/errors';
import type { IccProfile } from '#/icc/profile';

// --- [TYPES] ---------------------------------------------------------------------------

type Build = (dataFormat: keyof typeof PATHS) => Result.Result<jsColorEngine.Transform, ColorError>;
type Spaces = { readonly input: Option.Option<ColorSpace>; readonly output: Option.Option<ColorSpace> };

type Alpha = Data.TaggedEnum<{
    None: object;
    Added: object;
    Straight: object;
    Premultiplied: object;
    Flattened: Pick<jsColorEngine.FlattenOptions, 'background' | 'premultiplied'>;
}>;

// --- [CONSTANTS] -----------------------------------------------------------------------

const PATHS = { device: { buildLut: false, roundOutput: false }, int8: { buildLut: true }, int16: { buildLut: true } } as const satisfies Partial<Record<jsColorEngine.DataFormat, jsColorEngine.TransformOptions>>;

// --- [SERVICES] ------------------------------------------------------------------------

class IccTransform implements Disposable {
    // --- [STATE]

    readonly #build: Build;
    readonly #device: jsColorEngine.Transform;
    readonly #spaces: Spaces;
    readonly #luts = new Map<keyof typeof PATHS, Result.Result<jsColorEngine.Transform, ColorError>>();

    private constructor(build: Build, device: jsColorEngine.Transform, spaces: Spaces) {
        this.#build = build;
        this.#device = device;
        this.#spaces = spaces;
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

    static readonly #of = (build: Build, spaces: Spaces, buildLut?: boolean) =>
        Result.flatMap(build('device'), (device) => {
            const transform = new IccTransform(build, device, spaces);
            return buildLut === true ? Result.map(transform.#luts.getOrInsertComputed('int8', build), () => transform) : Result.succeed(transform);
        });

    static readonly create = (profiles: Array.NonEmptyReadonlyArray<IccProfile>, { intent = 'relative', proofingIntent = 'relative', buildLut, ...options }: jsColorEngine.TransformOptions & Partial<Record<'intent' | 'proofingIntent', keyof typeof jsColorEngine.eIntent>> = {}) =>
        Result.gen(function* () {
            const [first, ...rest] = yield* Result.all(Array.map(profiles, (profile) => profile.engine()));
            const chain = [first, ...rest.flatMap((profile, stage) => [jsColorEngine.eIntent[stage === 0 ? intent : proofingIntent], profile])];
            return yield* IccTransform.#of(
                (dataFormat) =>
                    Result.try({
                        try: () => {
                            const transform = new jsColorEngine.Transform({ ...options, dataFormat, ...PATHS[dataFormat] });
                            transform.createMultiStage(chain);
                            return transform;
                        },
                        catch: ColorError.of({ _tag: 'Transform' }, 'create'),
                    }),
                { input: Array.headNonEmpty(profiles).space, output: Array.lastNonEmpty(profiles).space },
                buildLut,
            );
        });

    static readonly fromPortableLut = (json: string, options?: { readonly verify?: boolean }) =>
        IccTransform.#of((dataFormat) => Result.try({ try: () => jsColorEngine.Transform.fromJSON(json, { ...options, dataFormat }), catch: ColorError.of({ _tag: 'Transform' }, 'fromPortableLut') }), { input: Option.none(), output: Option.none() });

    // --- [OPERATIONS]

    convert(color: Color): Result.Result<Color, ColorError> {
        return Option.match(Option.all(this.#spaces), {
            onNone: () => Result.fail(ColorError.of({ _tag: 'Transform' }, 'convert')()),
            onSome: ({ input, output }) =>
                this.convertColor(color.to(input).coords.map((coord) => coord ?? 0)).pipe(
                    Result.flatMap((channels) => Result.mapError(Schema.decodeUnknownResult(Color.fields.coords)(channels), ColorError.of({ _tag: 'Transform' }, 'convert'))),
                    Result.map((coords) => Color.of(output, coords, color.alpha)),
                ),
        });
    }

    convertColor(channels: readonly number[]): Result.Result<readonly number[], ColorError> {
        return Result.flatMap(
            Result.liftPredicate(
                channels,
                ({ length }) => length === this.inputChannels,
                ({ length }) => ColorError.of({ _tag: 'Range', expected: this.inputChannels, received: length }, 'convertColor')(),
            ),
            (valid) => Result.try({ try: () => this.#device.transform<number[]>(valid), catch: ColorError.of({ _tag: 'Transform' }, 'convertColor') }),
        );
    }

    convertBuffer(pixels: Uint8Array | Uint8ClampedArray | Uint16Array, alpha: Alpha = IccTransform.Alpha.None()) {
        const count = pixels.length / 4;
        return Result.liftPredicate(
            alpha,
            (mode) =>
                Match.value(mode).pipe(
                    Match.tag('Premultiplied', () => this.inputChannels === 3 && this.outputChannels === 3),
                    Match.tag('Flattened', () => this.inputChannels === 3),
                    Match.orElse(() => true),
                ),
            () => ColorError.of({ _tag: 'Range', expected: 3, received: this.inputChannels === 3 ? this.outputChannels : this.inputChannels }, 'convertBuffer')(),
        ).pipe(
            Result.flatMap(() => this.#luts.getOrInsertComputed(pixels instanceof Uint16Array ? 'int16' : 'int8', this.#build)),
            Result.flatMap((lut) =>
                Result.try({
                    try: () =>
                        IccTransform.Alpha.$match(alpha, {
                            None: () => lut.array<Uint8ClampedArray | Uint16Array>(pixels),
                            Added: () => lut.array<Uint8ClampedArray | Uint16Array>(pixels, undefined, true),
                            Straight: () => lut.array<Uint8ClampedArray | Uint16Array>(pixels, true, true),
                            Premultiplied: () => jsColorEngine.alpha.premultiply(lut.array<Uint8ClampedArray | Uint16Array>(jsColorEngine.alpha.unpremultiply(pixels, count), true, true), count),
                            Flattened: (flattening) => lut.array<Uint8ClampedArray | Uint16Array>(jsColorEngine.alpha.flatten(pixels, count, flattening)),
                        }),
                    catch: ColorError.of({ _tag: 'Transform' }, 'convertBuffer'),
                }),
            ),
        );
    }

    toPortableLut(options?: { readonly dataType?: 'u8' | 'u16' }) {
        return Result.flatMap(this.#luts.getOrInsertComputed('int16', this.#build), (lut) => Result.try({ try: () => Formatter.formatJson(lut.toJSON(options)), catch: ColorError.of({ _tag: 'Transform' }, 'toPortableLut') }));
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

// --- [EXPORTS] -------------------------------------------------------------------------

export { IccTransform };
