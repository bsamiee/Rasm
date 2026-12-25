import 'virtual:@rasm/web-ui/theme.css';
import '@rasm/web-charts/charts.css';
import { assert, it } from '@effect/vitest';
import { emulateMedia } from '@rasm/testing/web/emulate-media';
import { nextFrame } from '@rasm/testing/web/next-frame';
import { openCase } from '@rasm/testing/web/open-case';
import { ChartProvider } from '@rasm/web-charts/provider';
import { Spectrogram } from '@rasm/web-charts/spectrogram';
import { Array, Duration, Effect, Number, Schema } from 'effect';
import { TestClock } from 'effect/testing';
import { Html } from 'effect/ui/html';
import { Case } from 'effect/ui/testing';
import { vi } from 'vitest';
import { page, userEvent } from 'vitest/browser';

// --- [FIXTURES] ------------------------------------------------------------------------

const RATE = 44_100;

const listening = (hertz: number) =>
    Effect.promise(async () => {
        const context = new OfflineAudioContext({ length: RATE / 2, sampleRate: RATE });
        const analyser = new AnalyserNode(context);
        const tone = new OscillatorNode(context, { frequency: hertz });
        tone.connect(analyser).connect(context.destination);
        tone.start();
        await context.startRendering();
        return analyser;
    });

const Page = Html.component({ name: 'SpectrogramPage', props: Schema.Struct({ source: Schema.instanceOf(AnalyserNode) }), model: Schema.Null, message: Schema.Never }).make({
    init: () => null,
    update: ($) => $.model,
    view: (h) => h.div(ChartProvider(h, { props: { locale: new Intl.Locale('en-GB') }, view: () => Spectrogram(h, { props: { source: h.props.source, label: 'Tone', duration: Duration.seconds(1) }, view: (parts) => parts.figure(h) }) })),
});

const drawTone = Effect.fnUntraced(function* (hertz: number) {
    const source = yield* listening(hertz);
    const { container } = yield* openCase(Case.make(Page, { tone: { props: { source } } }).tone);
    const canvas = yield* Effect.fromNullishOr(container.querySelector('canvas'));
    const painter = yield* Effect.fromNullishOr(canvas.getContext('2d'));
    const column = () => Array.chunksOf([...painter.getImageData(canvas.width - 2, 0, 1, canvas.height).data], 4);
    const distinct = () => Array.dedupeWith(column(), (one, other) => one.join(' ') === other.join(' ')).length;
    const passUntil = (until: () => boolean, times = 120) => Effect.repeat(Effect.andThen(TestClock.adjust('20 millis'), nextFrame), { until, times });
    yield* passUntil(() => distinct() > 2);
    assert.isAbove(distinct(), 2);
    return { canvas, painter, column, passUntil, shades: (x: number, width: number) => new Set(new Uint32Array(painter.getImageData(x, 0, width, canvas.height).data.buffer)), pause: Effect.promise(() => userEvent.click(page.elementLocator(container).getByRole('button'))) };
});

// --- [TESTS] ---------------------------------------------------------------------------

it.effect.each([{ hertz: 300 }, { hertz: 1000 }, { hertz: 6000 }])(
    'draws a tone of $hertz Hz at its height and reads it aloud there',
    Effect.fnUntraced(function* ({ hertz }) {
        const { canvas, column, passUntil } = yield* drawTone(hertz);
        const quiet = column()[0] ?? [];
        const strengths = column().map((pixel) => Number.sumAll(Array.zipWith(pixel, quiet, (one, other) => Math.abs(one - other))));
        const rows = strengths.flatMap((strength, row) => (strength === Number.ReducerMax.combineAll(strengths) ? [row] : []));
        const drawn = 1 - (Number.sumAll(rows) / rows.length + 0.5) / canvas.height;
        const up = Math.log(hertz / 20) / Math.log(RATE / 2 / 20);
        assert.approximately(drawn, up, 0.03);
        yield* Effect.forEach([canvas.clientWidth / 2, canvas.clientWidth - 3], (x) => Effect.promise(() => userEvent.hover(canvas, { position: { x, y: (1 - up) * canvas.clientHeight } })), { discard: true });

        const reading = () => /, (?<frequency>[\d,]+) Hz, (?<level>[\d\-]+) dB/v.exec(canvas.ariaValueText ?? '') ?? [];
        yield* passUntil(() => reading().length > 0);
        const [, frequency = '', level = ''] = reading();
        assert.approximately(globalThis.Number(frequency.replace(',', '')) / hertz, 1, 0.06);
        assert.isAbove(globalThis.Number(level), -45);
    }),
);

it.effect(
    'paints what it heard before in the colors of a new theme',
    Effect.fnUntraced(function* () {
        yield* emulateMedia({ colorScheme: 'light' });
        const { canvas, passUntil, shades } = yield* drawTone(1000);
        const light = shades(canvas.width - 2, 1);
        yield* emulateMedia({ colorScheme: 'dark' });

        const kept = () => light.intersection(shades(0, canvas.width)).size;
        yield* passUntil(() => kept() === 0, 25);
        assert.strictEqual(kept(), 0);
    }),
);

it.effect(
    'stands still while it is paused, and moves on after it',
    Effect.fnUntraced(function* () {
        const { painter, passUntil, pause } = yield* drawTone(1000);
        const readPixels = () => painter.getImageData(0, 0, painter.canvas.width, painter.canvas.height).data.join(' ');
        const pass = (frames: number) => Effect.repeat(Effect.andThen(TestClock.adjust('20 millis'), nextFrame), { times: frames });
        yield* pause;
        yield* pass(3);
        const paused = readPixels();
        yield* pass(10);
        assert.isTrue(readPixels() === paused);

        yield* pause;
        yield* passUntil(() => readPixels() !== paused);
        assert.isFalse(readPixels() === paused);
    }),
);

it.effect(
    'draws once a second for a reader who asked for less motion',
    Effect.fnUntraced(function* () {
        yield* Effect.acquireRelease(
            Effect.sync(() => vi.stubGlobal('PressureObserver', undefined)),
            () => Effect.sync(() => vi.unstubAllGlobals()),
        );
        yield* emulateMedia({ reducedMotion: 'reduce' });
        const { painter } = yield* drawTone(1000);
        const paint = vi.spyOn(painter, 'putImageData');
        yield* Effect.repeat(Effect.andThen(TestClock.adjust('20 millis'), nextFrame), { times: 125 });
        assert.isAtLeast(paint.mock.calls.length, 2);
        assert.isAtMost(paint.mock.calls.length, 3);
    }),
);
