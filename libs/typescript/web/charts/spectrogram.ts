import { translate } from '@rasm/intl/translate';
import { Pacing } from '@rasm/web-effects/pacing';
import { Move } from '@rasm/web-interaction/pointer/move';
import { Array, Clock, Duration, Effect, Equal, Function, Number, Predicate, Queue, Ref, Schema, Stream, Struct, UndefinedOr } from 'effect';
import { Mount, UiSchema } from 'effect/ui';
import { Html, HtmlKeyboard } from 'effect/ui/html';
import { ChartProvider } from '#/provider';

// --- [VALUES] --------------------------------------------------------------------------

const SHADES = 256;

const SEMITONE = 2 ** (1 / 12);

const STRIDE = 0.1;

const texts = translate(
    'en',
    { missing: 'No data', pause: 'Pause updates', resume: 'Resume updates', heard: ({ ago, frequency, level }: { readonly ago: string; readonly frequency: string; readonly level: string }) => `${ago}, ${frequency} Hz, ${level}` },
    {
        ar: { missing: 'لا توجد بيانات', pause: 'إيقاف التحديث', resume: 'متابعة التحديث', heard: ({ ago, frequency, level }) => `${ago}، ${frequency} هرتز، ${level}` },
        fa: { missing: 'بدون داده', pause: 'توقف به‌روزرسانی', resume: 'ادامه به‌روزرسانی', heard: ({ ago, frequency, level }) => `${ago}، ${frequency} هرتز، ${level}` },
    },
);

// --- [TYPES] ---------------------------------------------------------------------------

const Band = Schema.Struct({ low: Schema.Finite, high: Schema.Finite });

const Place = Schema.Struct({ across: Schema.Finite, up: Schema.Finite });

const Look = Schema.Struct({
    source: Schema.declare((input): input is Pick<AnalyserNode, 'context' | 'frequencyBinCount' | 'getFloatFrequencyData' | 'maxDecibels' | 'minDecibels'> => Predicate.hasProperty(input, 'getFloatFrequencyData')),
    duration: Schema.Duration,
    frequencies: Band,
    decibels: Band,
    scale: Schema.Literals(['linear', 'logarithmic']),
});

const Props = Schema.Struct({ ...Look.mapFields(Struct.map(Schema.optionalKey)).fields, source: Look.fields.source, label: Schema.String, paused: Schema.optionalKey(Schema.Boolean) });

interface History {
    readonly levels: Float32Array;
    readonly columns: number;
    readonly bins: number;
    readonly step: number;
    readonly until: number;
}

const Message = UiSchema.TaggedEnum({ Heard: { level: Schema.NullOr(Schema.Finite) }, Pointed: { at: Schema.NullOr(Place) }, Stepped: { strides: Schema.Finite, semitones: Schema.Finite }, Toggled: {} });

// --- [OPERATIONS] ----------------------------------------------------------------------

const shortcuts = HtmlKeyboard.shortcuts([
    { key: 'ArrowLeft', repeat: true, message: Message.Stepped({ strides: -1, semitones: 0 }) },
    { key: 'ArrowRight', repeat: true, message: Message.Stepped({ strides: 1, semitones: 0 }) },
    { key: 'ArrowUp', repeat: true, message: Message.Stepped({ strides: 0, semitones: 1 }) },
    { key: 'ArrowDown', repeat: true, message: Message.Stepped({ strides: 0, semitones: -1 }) },
    { key: 'Escape', message: Message.Pointed({ at: null }) },
]);

const lookOf = ({ source, duration = Duration.seconds(10), scale = 'logarithmic', frequencies = { low: scale === 'linear' ? 0 : 20, high: source.context.sampleRate / 2 }, decibels = { low: source.minDecibels, high: source.maxDecibels } }: typeof Props.Type): typeof Look.Type => ({
    source: Equal.byReferenceUnsafe(source),
    duration,
    frequencies,
    decibels,
    scale,
});

const pitchOf = ({ scale, frequencies: { low, high } }: typeof Look.Type) =>
    ({ linear: { at: (up: number) => low + (high - low) * up, up: (frequency: number) => (frequency - low) / (high - low) }, logarithmic: { at: (up: number) => low * (high / low) ** up, up: (frequency: number) => Math.log(frequency / low) / Math.log(high / low) } })[scale];

const loudest = (levels: Float32Array, from: number, to: number): number => {
    const middle = (from + to) / 2;
    const first = Math.floor(middle);
    const [below = Number.Number.NaN, above = below] = [levels[first], levels[Math.ceil(middle)]];
    return to - from < 1 ? below + (above - below || 0) * (middle - first) : levels.subarray(Math.floor(from), Math.ceil(to)).reduce((high, level) => Math.max(high, level), Number.Number.NEGATIVE_INFINITY);
};

const resampled = (held: History, { columns, bins, step }: Pick<History, 'columns' | 'bins' | 'step'>): History => {
    const levels = held.bins === bins ? held.levels : [];
    return { ...held, columns, bins, step, levels: Float32Array.from({ length: columns * bins }, (_, index) => levels[(held.columns - 1 - Math.floor(((columns - 1 - Math.floor(index / bins)) * step) / held.step)) * bins + (index % bins)] ?? Number.Number.NaN) };
};

const Draw = Mount.makeStream('Spectrogram', { args: { look: Look, at: Schema.NullOr(Place), paused: Schema.Boolean, hasMotion: Schema.Boolean } }, (canvas: HTMLCanvasElement, first, changes) =>
    Effect.gen(function* () {
        const painter = yield* Effect.fromNullishOr(canvas.getContext('2d'));
        const palette = yield* Effect.fromNullishOr(new OffscreenCanvas(SHADES, 1).getContext('2d', { willReadFrequently: true }));
        const pointed = yield* Ref.make(first.at);
        const history = yield* Ref.make<History>({ levels: new Float32Array(0), columns: 0, bins: 0, step: 1, until: yield* Clock.currentTimeMillis });

        const heard = Effect.fnUntraced(function* (look: typeof Look.Type) {
            const at = yield* Ref.get(pointed);
            const { levels, columns, bins } = yield* Ref.get(history);
            const reach = (frequency: number) => Number.clamp((frequency * 2 * bins) / look.source.context.sampleRate, { minimum: 0, maximum: bins - 1 });
            const start = at === null ? Number.Number.NaN : Math.min(columns - 1, Math.floor(at.across * columns)) * bins;
            const frequency = pitchOf(look).at(at?.up ?? 0);
            const level = loudest(levels, start + reach(frequency / SEMITONE), start + reach(frequency * SEMITONE));
            return Message.Heard({ level: Number.Number.isFinite(level) ? level : null });
        });

        const play = ({ look, paused, hasMotion }: Pick<typeof first, 'look' | 'paused' | 'hasMotion'>, box: { readonly width: number; readonly height: number; readonly ratio: number }, tier: { readonly rate: number; readonly scale: number; readonly slow: Effect.Effect<void> }) => {
            const { source, duration, decibels } = look;
            const bins = source.frequencyBinCount;
            const nyquist = source.context.sampleRate / 2;
            const pixelsOf = (extent: number) => Math.max(1, Math.round(extent * box.ratio * tier.scale));
            const columns = pixelsOf(box.width);
            const rows = pixelsOf(box.height);
            const step = Duration.toMillis(duration) / columns;
            const pitch = pitchOf(look);
            const reach = (up: number) => Number.clamp((pitch.at(up) / nyquist) * bins, { minimum: 0, maximum: bins - 1 });
            const lines = Array.makeBy(rows, (row) => [reach(1 - (row + 1) / rows), reach(1 - row / rows)] as const);
            const style = getComputedStyle(canvas);

            const shadesOf = (ramp: string) => {
                const colors = ramp.match(/[\w#\-]+(?:\([^\)]*\))?/gv) ?? [];
                const gradient = palette.createLinearGradient(0, 0, SHADES, 0);
                colors.forEach((color, index) => gradient.addColorStop(index / Math.max(1, colors.length - 1), color));
                Object.assign(palette, { fillStyle: gradient }).fillRect(0, 0, SHADES, 1);
                return new Uint32Array(palette.getImageData(0, 0, SHADES, 1).data.buffer);
            };

            const paint = (levels: Float32Array, ramp: string, width: number) => {
                const shades = shadesOf(ramp);
                const pixels = Uint32Array.from({ length: width * rows }, (_, index) => {
                    const start = (columns - width + (index % width)) * bins;
                    const [from, to] = lines[Math.floor(index / width)] ?? [0, 0];
                    const share = (loudest(levels, start + from, start + to) - decibels.low) / (decibels.high - decibels.low);
                    return shades[Math.round(Number.clamp(share, { minimum: 0, maximum: 1 }) * (SHADES - 1))] ?? 0;
                });
                painter.globalCompositeOperation = 'copy';
                painter.drawImage(canvas, -width, 0);
                painter.putImageData(new ImageData(new Uint8ClampedArray(pixels.buffer), width, rows), columns - width, 0);
            };

            return Stream.callback<typeof Message.Type>(
                Effect.fnUntraced(function* (messages) {
                    const painted = yield* Ref.make('');
                    yield* Ref.update(history, (held) => (held.columns === columns && held.bins === bins && held.step === step ? held : resampled(held, { columns, bins, step })));
                    Object.assign(canvas, { width: columns, height: rows });

                    const draw = Effect.gen(function* () {
                        const now = yield* Clock.currentTimeMillis;
                        const { levels, until } = yield* Ref.get(history);
                        const steps = paused ? 0 : Math.floor((now - until) / step);
                        const passed = Math.min(columns, steps);
                        const sounding = new Float32Array(bins);
                        source.getFloatFrequencyData(sounding);
                        levels.copyWithin(0, passed * bins).fill(Number.Number.NaN, (columns - passed) * bins);
                        Array.makeBy(columns, Function.identity)
                            .slice(columns - Math.min(passed, Math.ceil((1000 * bins) / nyquist / step)))
                            .forEach((column) => levels.set(sounding, column * bins));
                        const nextUntil = until + steps * step;
                        yield* Ref.update(history, (held) => ({ ...held, until: nextUntil }));
                        const ramp = style.getPropertyValue('--chart-ramp');
                        const restyled = ramp !== (yield* Ref.getAndSet(painted, ramp));
                        const turned = !hasMotion && Math.floor(nextUntil / 1000) > Math.floor(until / 1000);
                        const width = restyled || turned ? columns : Number.multiply(passed, globalThis.Number(hasMotion));
                        yield* Effect.when(
                            Effect.sync(() => paint(levels, ramp, width)),
                            Effect.succeed(width > 0),
                        );
                        yield* Queue.offer(messages, yield* heard(look));
                        return { works: !paused, behind: false };
                    });
                    return yield* Pacing.frames(tier, Pacing.styleChanges(canvas), () => draw);
                }),
            ).pipe(Stream.changes);
        };

        const drawn = changes.pipe(
            Stream.map(({ look, paused, hasMotion }) => ({ look, paused, hasMotion, margin: '0px' })),
            Stream.changes,
        );
        const moved = Move.stream(canvas, { hover: true }).pipe(
            Stream.map((event) => {
                const { clientWidth, clientHeight } = canvas;
                return Message.Pointed({ at: 'local' in event ? { across: event.local.x / clientWidth, up: 1 - event.local.y / clientHeight } : null });
            }),
        );
        const reread = changes.pipe(
            Stream.changesWith((one, other) => Equal.equals(one.at, other.at)),
            Stream.mapEffect(({ at, look }) => Effect.andThen(Ref.set(pointed, at), heard(look))),
        );
        return Stream.mergeAll<typeof Message.Type, never, never>([Pacing.playWhileVisible(canvas, drawn, play), moved, reread], { concurrency: 'unbounded' });
    }).pipe(Effect.orDie, Stream.unwrap),
);

const Spectrogram = Html.component({
    name: 'Spectrogram',
    props: Props,
    model: Schema.Struct({ at: Schema.NullOr(Place), level: Schema.NullOr(Schema.Finite), paused: Schema.Boolean }),
    message: Message,
    events: UiSchema.TaggedEnum({ Paused: { paused: Schema.Boolean } }),
    reads: { environment: { provider: ChartProvider } },
}).make({
    init: () => ({ at: null, level: null, paused: false }),
    update: ($, message) =>
        Message.match(message, {
            Heard: ({ level }) => $.evolve({ level }),
            Pointed: ({ at }) => $.evolve({ at }),
            Stepped: ({ strides, semitones }) => {
                const { across, up } = $.model.at ?? { across: 1, up: 0.5 };
                const pitch = pitchOf(lookOf($.props));
                const within = Number.clamp({ minimum: 0, maximum: 1 });
                return $.evolve({ at: { across: within(across + strides * STRIDE), up: within(pitch.up(pitch.at(up) * SEMITONE ** semitones)) } });
            },
            Toggled: () => {
                const paused = !($.props.paused ?? $.model.paused);
                return $.evolve({ paused }).emit({ _tag: 'Paused', paused });
            },
        }),
    parts: (p, { at, level, paused: held }) => {
        const { format, locale, hasMotion, theme } = p.reads.environment;
        const { label, paused = held } = p.props;
        const look = lookOf(p.props);
        const words = texts(locale);
        const reading = UndefinedOr.map(at ?? undefined, ({ across, up }) => words.heard({ ago: format.relativeTime(Duration.times(look.duration, across - 1)), frequency: format.number(Math.round(pitchOf(look).at(up))), level: level === null ? words.missing : `${format.number(Math.round(level))} dB` }));
        const canvas = p.part('canvas', (b) =>
            b
                .attrs({
                    role: 'slider',
                    tabindex: '0',
                    'aria-label': label,
                    'aria-valuemin': '0',
                    'aria-valuemax': '100',
                    'aria-valuenow': `${Math.round(100 * (at?.across ?? 1))}`,
                    'aria-valuetext': reading ?? words.missing,
                    part: 'canvas Spectrogram-canvas',
                    style: `--chart-ramp:${[theme.background, ...theme.sequential].join(' ')}`,
                })
                .onMount(Draw({ look, at, paused, hasMotion }))
                .on('keydown', shortcuts, { preventDefault: true }),
        );
        const pause = p.part('button', (b) => b.attrs({ type: 'button', part: 'pause Chart-pause' }).on('click', Message.Toggled()));
        return {
            reading,
            canvas,
            pause,
            figure: <M>(h: Html.H<M>) => h.figure.attrs({ part: 'root Chart-root Spectrogram-root', lang: locale.toString() }).children(h.figcaption(label), canvas(h.canvas), h.p.attr('aria-hidden', 'true').children(reading ?? ''), pause(h.button).children(paused ? words.resume : words.pause)),
        };
    },
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { Spectrogram };
