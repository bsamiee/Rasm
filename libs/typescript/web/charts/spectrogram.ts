import { translate } from '@rasm/intl/translate';
import { Pacing } from '@rasm/web-effects/pacing';
import { Paint } from '@rasm/web-effects/paint';
import { Move } from '@rasm/web-interaction/pointer/move';
import { SynchronousStream } from '@rasm/web-interaction/synchronous-stream';
import { Array, Clock, Duration, Effect, Equal, Number, Predicate, Queue, Ref, Schema, Stream, Struct, UndefinedOr } from 'effect';
import { Mount, UiSchema } from 'effect/ui';
import { Html, HtmlKeyboard } from 'effect/ui/html';
import { ChartProvider } from '#/provider';

// --- [VALUES] --------------------------------------------------------------------------

const SEMITONE = 2 ** (1 / 12);
const STRIDE = 0.1;

// --- [TYPES] ---------------------------------------------------------------------------

interface History {
    readonly levels: Float32Array;
    readonly columns: number;
    readonly bins: number;
    readonly step: number;
    readonly until: number;
}

const Band = Schema.Struct({ low: Schema.Finite, high: Schema.Finite });
const Cursor = Schema.Struct({ timeShare: Schema.Finite, pitchShare: Schema.Finite });

const Look = Schema.Struct({
    source: Schema.declare((input): input is Pick<AnalyserNode, 'context' | 'frequencyBinCount' | 'getFloatFrequencyData' | 'maxDecibels' | 'minDecibels'> => Predicate.hasProperty(input, 'getFloatFrequencyData')),
    duration: Schema.Duration,
    frequencies: Band,
    decibels: Band,
    scale: Schema.Literals(['linear', 'logarithmic']),
});

const Props = Schema.Struct({ ...Look.mapFields(Struct.map(Schema.optionalKey)).fields, source: Look.fields.source, label: Schema.String, paused: Schema.optionalKey(Schema.Boolean) });

const Message = UiSchema.TaggedEnum({ Heard: { level: Schema.NullOr(Schema.Finite) }, Pointed: { cursor: Schema.NullOr(Cursor) }, Stepped: { strides: Schema.Finite, semitones: Schema.Finite }, Toggled: {} });

// --- [OPERATIONS] ----------------------------------------------------------------------

const lookOf = ({ source, duration = Duration.seconds(10), scale = 'logarithmic', frequencies = { low: scale === 'linear' ? 0 : 20, high: source.context.sampleRate / 2 }, decibels = { low: source.minDecibels, high: source.maxDecibels } }: typeof Props.Type): typeof Look.Type => ({
    source: Equal.byReferenceUnsafe(source),
    duration,
    frequencies,
    decibels,
    scale,
});

const loudest = (levels: Float32Array, from: number, to: number): number => {
    const middle = (from + to) / 2;
    const first = Math.floor(middle);
    const [below = Number.Number.NaN, above = below] = [levels[first], levels[Math.ceil(middle)]];
    return to - from < 1 ? below + (above - below || 0) * (middle - first) : levels.subarray(Math.floor(from), Math.ceil(to)).reduce((high, level) => Math.max(high, level), Number.Number.NEGATIVE_INFINITY);
};

const pitchOf = ({ scale, frequencies: { low, high } }: typeof Look.Type) =>
    ({ linear: { frequencyAt: (share: number) => low + (high - low) * share, shareOf: (frequency: number) => (frequency - low) / (high - low) }, logarithmic: { frequencyAt: (share: number) => low * (high / low) ** share, shareOf: (frequency: number) => Math.log(frequency / low) / Math.log(high / low) } })[scale];

const resample = (previous: History, { columns, bins, step }: Pick<History, 'columns' | 'bins' | 'step'>): History => {
    const levels = previous.bins === bins ? previous.levels : [];
    return { ...previous, columns, bins, step, levels: Float32Array.from({ length: columns * bins }, (_, index) => levels[(previous.columns - 1 - Math.floor(((columns - 1 - Math.floor(index / bins)) * step) / previous.step)) * bins + (index % bins)] ?? Number.Number.NaN) };
};

const shortcuts = HtmlKeyboard.shortcuts([
    { key: 'ArrowLeft', repeat: true, message: Message.Stepped({ strides: -1, semitones: 0 }) },
    { key: 'ArrowRight', repeat: true, message: Message.Stepped({ strides: 1, semitones: 0 }) },
    { key: 'ArrowUp', repeat: true, message: Message.Stepped({ strides: 0, semitones: 1 }) },
    { key: 'ArrowDown', repeat: true, message: Message.Stepped({ strides: 0, semitones: -1 }) },
    { key: 'Escape', message: Message.Pointed({ cursor: null }) },
]);

const texts = translate(
    'en',
    { missing: 'No data', pause: 'Pause updates', resume: 'Resume updates', heard: ({ ago, frequency, level }: { readonly ago: string; readonly frequency: string; readonly level: string }) => `${ago}, ${frequency} Hz, ${level}` },
    {
        ar: { missing: 'لا توجد بيانات', pause: 'إيقاف التحديث', resume: 'متابعة التحديث', heard: ({ ago, frequency, level }) => `${ago}، ${frequency} هرتز، ${level}` },
        fa: { missing: 'بدون داده', pause: 'توقف به‌روزرسانی', resume: 'ادامه به‌روزرسانی', heard: ({ ago, frequency, level }) => `${ago}، ${frequency} هرتز، ${level}` },
    },
);

// --- [COMPOSITION] ---------------------------------------------------------------------

const Spectrogram = Html.component({
    name: 'Spectrogram',
    props: Props,
    model: Schema.Struct({ cursor: Schema.NullOr(Cursor), level: Schema.NullOr(Schema.Finite), paused: Schema.Boolean }),
    message: Message,
    events: UiSchema.TaggedEnum({ Paused: { paused: Schema.Boolean } }),
    reads: { environment: { provider: ChartProvider } },
}).make({
    init: () => ({ cursor: null, level: null, paused: false }),
    update: ($, message) =>
        Message.match(message, {
            Heard: ({ level }) => $.evolve({ level }),
            Pointed: ({ cursor }) => $.evolve({ cursor }),
            Stepped: ({ strides, semitones }) => {
                const { timeShare, pitchShare } = $.model.cursor ?? { timeShare: 1, pitchShare: 0.5 };
                const pitch = pitchOf(lookOf($.props));
                const clampShare = Number.clamp({ minimum: 0, maximum: 1 });
                return $.evolve({ cursor: { timeShare: clampShare(timeShare + strides * STRIDE), pitchShare: clampShare(pitch.shareOf(pitch.frequencyAt(pitchShare) * SEMITONE ** semitones)) } });
            },
            Toggled: () => {
                const paused = !($.props.paused ?? $.model.paused);
                return $.evolve({ paused }).emit({ _tag: 'Paused', paused });
            },
        }),
    parts: (p, { cursor, level, paused: modelPaused }) => {
        const { format, locale, hasMotion, theme } = p.reads.environment;
        const { label, paused = modelPaused } = p.props;
        const look = lookOf(p.props);
        const words = texts(locale);
        const reading = UndefinedOr.map(cursor ?? undefined, ({ timeShare, pitchShare }) =>
            words.heard({ ago: format.relativeTime(Duration.times(look.duration, timeShare - 1)), frequency: format.number(Math.round(pitchOf(look).frequencyAt(pitchShare))), level: level === null ? words.missing : `${format.number(Math.round(level))} dB` }),
        );
        const canvas = p.part('canvas', (b) =>
            b
                .attrs({
                    role: 'slider',
                    tabindex: '0',
                    'aria-label': label,
                    'aria-valuemin': '0',
                    'aria-valuemax': '100',
                    'aria-valuenow': `${Math.round(100 * (cursor?.timeShare ?? 1))}`,
                    'aria-valuetext': reading ?? words.missing,
                    class: 'part-canvas part-Spectrogram-canvas',
                    style: `--chart-ramp:${[theme.background, ...theme.sequential].join(' ')}`,
                })
                .onMount(Draw({ look, cursor, paused, hasMotion }))
                .on('keydown', shortcuts, { preventDefault: true }),
        );
        const pause = p.part('button', (b) => b.attrs({ type: 'button', class: 'part-pause part-Chart-pause' }).on('click', Message.Toggled()));
        return {
            reading,
            canvas,
            pause,
            figure: <M>(h: Html.H<M>) => h.figure.attrs({ class: 'part-root part-Chart-root part-Spectrogram-root', lang: locale.toString() }).children(h.figcaption(label), canvas(h.canvas), h.p.attr('aria-hidden', 'true').children(reading ?? ''), pause(h.button).children(paused ? words.resume : words.pause)),
        };
    },
});

const Draw = Mount.makeStream('Spectrogram', { args: { look: Look, cursor: Schema.NullOr(Cursor), paused: Schema.Boolean, hasMotion: Schema.Boolean } }, (canvas: HTMLCanvasElement, first, changes) =>
    Effect.gen(function* () {
        const painter = yield* Effect.fromNullishOr(canvas.getContext('2d'));
        const palette = yield* Effect.fromNullishOr(new OffscreenCanvas(Paint.levels + 1, 1).getContext('2d', { willReadFrequently: true }));
        const cursorRef = yield* Ref.make(first.cursor);
        const history = yield* Ref.make<History>({ levels: new Float32Array(0), columns: 0, bins: 0, step: 1, until: yield* Clock.currentTimeMillis });
        const readLevel = Effect.fnUntraced(function* (look: typeof Look.Type) {
            const cursor = yield* Ref.get(cursorRef);
            const { levels, columns, bins } = yield* Ref.get(history);
            const reach = (frequency: number) => Number.clamp((frequency * 2 * bins) / look.source.context.sampleRate, { minimum: 0, maximum: bins - 1 });
            const start = cursor === null ? Number.Number.NaN : Math.min(columns - 1, Math.floor(cursor.timeShare * columns)) * bins;
            const frequency = pitchOf(look).frequencyAt(cursor?.pitchShare ?? 0);
            const level = loudest(levels, start + reach(frequency / SEMITONE), start + reach(frequency * SEMITONE));
            return Message.Heard({ level: Number.Number.isFinite(level) ? level : null });
        });
        const scenes = changes.pipe(
            Stream.map(({ look, paused, hasMotion }) => ({ look, paused, hasMotion, margin: '0px' })),
            Stream.changes,
        );
        const playback = Pacing.playWhileVisible(canvas, scenes, ({ look, paused, hasMotion }, box, tier) => {
            const { source, duration, decibels } = look;
            const bins = source.frequencyBinCount;
            const nyquist = source.context.sampleRate / 2;
            const pixelsOf = (extent: number) => Math.max(1, Math.round(extent * box.ratio * tier.scale));
            const columns = pixelsOf(box.width);
            const rows = pixelsOf(box.height);
            const step = Duration.toMillis(duration) / columns;
            const sounding = new Float32Array(bins);
            const offsets = Array.makeBy(Math.min(columns, Math.ceil((1000 * bins) / nyquist / step)), (index) => (columns - 1 - index) * bins);
            const pitch = pitchOf(look);
            const reach = (pitchShare: number) => Number.clamp((pitch.frequencyAt(pitchShare) / nyquist) * bins, { minimum: 0, maximum: bins - 1 });
            const lines = Array.makeBy(rows, (row) => [reach(1 - (row + 1) / rows), reach(1 - row / rows)] as const);
            const style = getComputedStyle(canvas);
            const shadesOf = (ramp: string) => {
                const colors = Paint.rampColors(ramp);
                const { width, height } = palette.canvas;
                const gradient = palette.createLinearGradient(0, 0, width, 0);
                colors.forEach((color, index) => gradient.addColorStop(index / Math.max(1, colors.length - 1), color));
                Object.assign(palette, { fillStyle: gradient, globalCompositeOperation: 'copy' }).fillRect(0, 0, width, height);
                return new Uint32Array(palette.getImageData(0, 0, width, height).data.buffer);
            };
            const paint = (levels: Float32Array, shades: Uint32Array, width: number) => {
                const pixels = Uint32Array.from({ length: width * rows }, (_, index) => {
                    const start = (columns - width + (index % width)) * bins;
                    const [from, to] = lines[Math.floor(index / width)] ?? [0, 0];
                    const share = (loudest(levels, start + from, start + to) - decibels.low) / (decibels.high - decibels.low);
                    return shades[Math.round(Number.clamp(share, { minimum: 0, maximum: 1 }) * (shades.length - 1))] ?? 0;
                });
                painter.globalCompositeOperation = 'copy';
                painter.drawImage(canvas, -width, 0);
                painter.putImageData(new ImageData(new Uint8ClampedArray(pixels.buffer), width, rows), columns - width, 0);
            };
            return Stream.callback<typeof Message.Type>(
                Effect.fnUntraced(function* (messages) {
                    const painted = yield* Ref.make<{ readonly ramp: string; readonly shades: Uint32Array } | undefined>(undefined);
                    yield* Ref.update(history, (previous) => (previous.columns === columns && previous.bins === bins && previous.step === step ? previous : resample(previous, { columns, bins, step })));
                    Object.assign(canvas, { width: columns, height: rows });
                    const draw = Effect.gen(function* () {
                        const now = yield* Clock.currentTimeMillis;
                        const current = yield* Ref.get(history);
                        const { levels, until } = current;
                        const steps = paused ? 0 : Math.max(0, Math.floor((now - until) / step));
                        const passed = Math.min(columns, steps);
                        const nextUntil = until + steps * step;
                        yield* passed > 0
                            ? Effect.suspend(() => {
                                  source.getFloatFrequencyData(sounding);
                                  levels.copyWithin(0, passed * bins).fill(Number.Number.NaN, (columns - passed) * bins);
                                  offsets
                                      .values()
                                      .take(passed)
                                      .forEach((offset) => levels.set(sounding, offset));
                                  return Ref.set(history, { ...current, until: nextUntil });
                              })
                            : Effect.void;
                        const ramp = style.getPropertyValue('--chart-ramp');
                        const previous = yield* Ref.get(painted);
                        const restyled = previous?.ramp !== ramp;
                        const shades = restyled ? shadesOf(ramp) : previous.shades;
                        yield* restyled ? Ref.set(painted, { ramp, shades }) : Effect.void;
                        const turned = !hasMotion && Math.floor(nextUntil / 1000) > Math.floor(until / 1000);
                        const width = restyled || turned ? columns : Number.multiply(passed, globalThis.Number(hasMotion));
                        yield* width > 0 ? Effect.sync(() => paint(levels, shades, width)) : Effect.void;
                        yield* Queue.offer(messages, yield* readLevel(look));
                        return { works: !paused, behind: false };
                    });
                    return yield* Pacing.frames(tier, Pacing.styleChanges(canvas), () => draw);
                }),
            ).pipe(Stream.changes);
        });
        const moves = Move.stream(canvas, { hover: true }).pipe(
            Stream.map((event) => {
                const { clientWidth, clientHeight } = canvas;
                return Message.Pointed({ cursor: 'local' in event ? { timeShare: event.local.x / clientWidth, pitchShare: 1 - event.local.y / clientHeight } : null });
            }),
        );
        const readings = changes.pipe(
            Stream.changesWith((one, other) => Equal.equals(one.cursor, other.cursor)),
            Stream.mapEffect(({ cursor, look }) => Effect.andThen(Ref.set(cursorRef, cursor), readLevel(look))),
        );
        return SynchronousStream.merge<typeof Message.Type, never, never>([playback, moves, readings]);
    }).pipe(Effect.orDie, Stream.unwrap),
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { Spectrogram };
