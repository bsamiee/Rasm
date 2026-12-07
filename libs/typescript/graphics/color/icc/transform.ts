import { Formatter, Match, Option, Result } from 'effect';
import jsColorEngine from 'jscolorengine';
import { ColorError } from '#/errors';
import type { IccProfile } from '#/icc/profile';

// --- [TYPES] ---------------------------------------------------------------------------

interface Pipeline extends jsColorEngine.TransformOptions {
    readonly intent?: keyof typeof jsColorEngine.eIntent;
    readonly proofingIntent?: Pipeline['intent'];
}

type Plan =
    | { readonly _tag: 'Pair'; readonly input: IccProfile; readonly output: IccProfile }
    | { readonly _tag: 'DeviceLink'; readonly profile: IccProfile }
    | { readonly _tag: 'Proof'; readonly source: IccProfile; readonly target: IccProfile; readonly display: IccProfile }
    | { readonly _tag: 'PortableLut'; readonly json: string; readonly verify?: boolean };

// --- [SERVICES] ------------------------------------------------------------------------

class IccTransform {
    // --- [STATE]

    readonly #plan: Plan;
    readonly #options: Pipeline;
    readonly #device: jsColorEngine.Transform;
    readonly #luts: Map<'int8' | 'int16', jsColorEngine.Transform>;
    readonly inputChannels: number;
    readonly outputChannels: number;
    readonly usesBpc: boolean;

    private constructor(plan: Plan, options: Pipeline, device: jsColorEngine.Transform, luts: ReadonlyMap<'int8' | 'int16', jsColorEngine.Transform>) {
        this.#plan = plan;
        this.#options = options;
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

    static readonly #of = (plan: Plan, options: Pipeline) =>
        Result.gen(function* () {
            const device = yield* engine(plan, options, 'device');
            return new IccTransform(plan, options, device, new Map(options.buildLut === true ? [['int8', yield* engine(plan, options, 'int8')] as const] : []));
        });

    static readonly create = (input: IccProfile, output: IccProfile, options?: Pipeline) => IccTransform.#of({ _tag: 'Pair', input, output }, { BPC: true, ...options });

    static readonly deviceLink = (profile: IccProfile, options?: Pipeline) => IccTransform.#of({ _tag: 'DeviceLink', profile }, { BPC: false, ...options });

    static readonly proof = (source: IccProfile, target: IccProfile, display: IccProfile, options?: Pipeline) => IccTransform.#of({ _tag: 'Proof', source, target, display }, { BPC: true, ...options });

    static readonly fromPortableLut = (json: string, options?: { readonly verify?: boolean }) => IccTransform.#of({ _tag: 'PortableLut', json, ...options }, { BPC: false });

    // --- [OPERATIONS]

    #lut(format: 'int8' | 'int16', either: boolean) {
        return Option.match(Option.fromUndefinedOr(this.#luts.get(format) ?? (either ? this.#luts.get(format === 'int16' ? 'int8' : 'int16') : undefined)), {
            onSome: Result.succeed,
            onNone: () =>
                Result.map(engine(this.#plan, this.#options, format), (built) => {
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

// --- [OPERATIONS] ----------------------------------------------------------------------

const engine = (plan: Plan, { intent = 'relative', proofingIntent = 'relative', ...options }: Pipeline, dataFormat: 'device' | 'int8' | 'int16') => {
    const built = (create: (transform: jsColorEngine.Transform) => void) =>
        Result.try({
            try: () => {
                const transform = new jsColorEngine.Transform({ ...options, dataFormat, buildLut: dataFormat !== 'device', roundOutput: dataFormat !== 'device' });
                create(transform);
                return transform;
            },
            catch: ColorError.of({ _tag: 'Transform' }, plan._tag),
        });
    return Match.value(plan).pipe(
        Match.tagsExhaustive({
            PortableLut: ({ json, verify }) => Result.try({ try: () => jsColorEngine.Transform.fromJSON(json, { dataFormat, ...(verify === undefined ? {} : { verify }) }), catch: ColorError.of({ _tag: 'Transform' }, plan._tag) }),
            DeviceLink: ({ profile }) => Result.flatMap(profile.engine(), (resolved) => built((transform) => transform.create(resolved))),
            Pair: ({ input, output }) => Result.flatMap(Result.all([input.engine(), output.engine()]), ([source, target]) => built((transform) => transform.create(source, target, jsColorEngine.eIntent[intent]))),
            Proof: ({ source, target, display }) => Result.flatMap(Result.all([source.engine(), target.engine(), display.engine()]), ([first, second, third]) => built((transform) => transform.createMultiStage([first, jsColorEngine.eIntent[intent], second, jsColorEngine.eIntent[proofingIntent], third]))),
        }),
    );
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { IccTransform };
