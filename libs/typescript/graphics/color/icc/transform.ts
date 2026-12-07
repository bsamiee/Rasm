import { Array, Formatter, Option, Result } from 'effect';
import jsColorEngine from 'jscolorengine';
import { ColorError } from '#/errors';
import type { IccProfile } from '#/icc/profile';

// --- [SERVICES] ------------------------------------------------------------------------

class IccTransform {
    // --- [STATE]

    private readonly build: (dataFormat: 'device' | 'int8' | 'int16') => Result.Result<jsColorEngine.Transform, ColorError>;
    readonly #device: jsColorEngine.Transform;
    readonly #luts: Map<'int8' | 'int16', jsColorEngine.Transform>;
    readonly inputChannels: number;
    readonly outputChannels: number;
    readonly usesBpc: boolean;

    private constructor(build: IccTransform['build'], device: jsColorEngine.Transform, luts: ReadonlyMap<'int8' | 'int16', jsColorEngine.Transform>) {
        this.build = build;
        this.#device = device;
        this.#luts = new Map(luts);
        this.inputChannels = device.inputChannels;
        this.outputChannels = device.outputChannels;
        this.usesBpc = device.usesBPC;
    }

    get hasLut(): boolean {
        return [...this.#luts.values()].some((lut) => lut.hasLut()) || this.#device.hasLut();
    }

    // --- [CONSTRUCTORS]

    static readonly #of = (build: IccTransform['build'], buildLut: boolean | undefined) =>
        Result.gen(function* () {
            const device = yield* build('device');
            return new IccTransform(build, device, new Map(buildLut === true ? [['int8', yield* build('int8')] as const] : []));
        });

    static readonly create = (profiles: Array.NonEmptyReadonlyArray<IccProfile>, { intent = 'relative', proofingIntent = 'relative', ...options }: jsColorEngine.TransformOptions & Partial<Record<'intent' | 'proofingIntent', keyof typeof jsColorEngine.eIntent>> = {}) =>
        Result.flatMap(Result.all(Array.map(profiles, (profile) => profile.engine())), ([first, ...rest]) =>
            IccTransform.#of(
                (dataFormat) =>
                    Result.try({
                        try: () => {
                            const transform = new jsColorEngine.Transform({ BPC: rest.length > 0, ...options, dataFormat, buildLut: dataFormat !== 'device', roundOutput: dataFormat !== 'device' });
                            transform.createMultiStage([first, ...rest.flatMap((profile, stage) => [jsColorEngine.eIntent[stage === 0 ? intent : proofingIntent], profile])]);
                            return transform;
                        },
                        catch: ColorError.of({ _tag: 'Transform' }, 'create'),
                    }),
                options.buildLut,
            ),
        );

    static readonly fromPortableLut = (json: string, options?: { readonly verify?: boolean }) => IccTransform.#of((dataFormat) => Result.try({ try: () => jsColorEngine.Transform.fromJSON(json, { dataFormat, ...options }), catch: ColorError.of({ _tag: 'Transform' }, 'fromPortableLut') }), false);

    // --- [OPERATIONS]

    #lut(format: 'int8' | 'int16', either: boolean) {
        return Option.match(Option.fromUndefinedOr(this.#luts.get(format) ?? (either ? this.#luts.get(format === 'int16' ? 'int8' : 'int16') : undefined)), {
            onSome: Result.succeed,
            onNone: () =>
                Result.map(this.build(format), (built) => {
                    this.#luts.set(format, built);
                    return built;
                }),
        });
    }

    convertColor(channels: readonly number[]) {
        return Result.flatMap(
            Result.liftPredicate(
                channels,
                ({ length }) => length === this.inputChannels,
                ({ length }) => ColorError.of({ _tag: 'Range', expected: this.inputChannels, received: length }, 'convertColor')(),
            ),
            (valid) => Result.try({ try: () => this.#device.transform<number[]>([...valid]), catch: ColorError.of({ _tag: 'Transform' }, 'convertColor') }),
        );
    }

    convertBuffer(pixels: Uint8Array | Uint8ClampedArray | Uint16Array, { inputHasAlpha = false, outputHasAlpha = inputHasAlpha, preserveAlpha = inputHasAlpha && outputHasAlpha }: { readonly inputHasAlpha?: boolean; readonly outputHasAlpha?: boolean; readonly preserveAlpha?: boolean } = {}) {
        return Result.flatMap(this.#lut(pixels instanceof Uint16Array ? 'int16' : 'int8', false), (lut) => Result.try({ try: () => lut.array<Uint8ClampedArray | Uint16Array>(pixels, inputHasAlpha, outputHasAlpha, preserveAlpha), catch: ColorError.of({ _tag: 'Transform' }, 'convertBuffer') }));
    }

    toPortableLut({ dataType = 'u16' }: { readonly dataType?: 'u8' | 'u16' } = {}) {
        return Result.flatMap(this.#lut(dataType === 'u16' ? 'int16' : 'int8', true), (lut) => Result.try({ try: () => Formatter.formatJson(lut.toJSON({ dataType })), catch: ColorError.of({ _tag: 'Transform' }, 'toPortableLut') }));
    }

    [Symbol.dispose](): void {
        this.#device.releaseWasmMemory();
        this.#luts.forEach((lut) => {
            lut.releaseWasmMemory();
        });
        this.#luts.clear();
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { IccTransform };
