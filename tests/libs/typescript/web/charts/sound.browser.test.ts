import 'virtual:@rasm/web-ui/theme.css';
import { assert, it, vi } from '@effect/vitest';
import { Array, Effect, MutableRef, Number } from 'effect';
import { userEvent } from 'vitest/browser';
import { drawChart } from '#/fixtures/draw-chart.browser';
import { LineCases } from '#/line.cases';

// --- [VALUES] --------------------------------------------------------------------------

const RATE = 44_100;

// --- [FIXTURES] ------------------------------------------------------------------------

const contexts = MutableRef.make<readonly OfflineAudioContext[]>([]);

const Recorder = new Proxy(OfflineAudioContext, {
    construct: () => {
        const context = Object.assign(new OfflineAudioContext({ numberOfChannels: 2, length: RATE * 3, sampleRate: RATE }), { close: () => Promise.resolve() });
        MutableRef.update(contexts, Array.append<OfflineAudioContext>(context));
        return context;
    },
});

// --- [TESTS] ---------------------------------------------------------------------------

it.live(
    'plays a line at the press of a button as it is drawn: height as pitch, place as time and side, a day without a reading as silence',
    Effect.fnUntraced(function* () {
        vi.stubGlobal('AudioContext', Recorder);
        const { act, container } = yield* drawChart(LineCases.gap);
        const listen = yield* Effect.fromNullishOr([...container.querySelectorAll('button')].find(({ textContent }) => textContent === 'Listen'));
        yield* act(() => userEvent.click(listen));
        const buffer = yield* Effect.fromNullishOr(MutableRef.get(contexts).at(-1)).pipe(Effect.flatMap((context) => Effect.promise(() => context.startRendering())));
        const heard = (at: number) => {
            const [left = [], right = []] = [0, 1].map((channel) => [...buffer.getChannelData(channel).subarray((at - 0.02) * RATE, (at + 0.02) * RATE)]);
            const loudness = (samples: readonly number[]) => Math.sqrt(Number.sumAll(samples.map((sample) => sample ** 2)) / samples.length);
            const both = Array.zipWith(left, right, (one, other) => one + other);
            const turns = Array.zipWith(both, both.slice(1), (before, after) => before < 0 && after >= 0).flatMap((turned, index) => (turned ? [index] : []));
            return { pitch: ((turns.length - 1) * RATE) / ((turns.at(-1) ?? 0) - (turns[0] ?? 0)), left: loudness(left), right: loudness(right) };
        };
        const played = Array.map(Array.make({ at: 0.05, level: 1.2 }, { at: 0.5, level: 3 }, { at: 1.5, level: 2 }, { at: 2.5, level: 4 }, { at: 2.95, level: 4.9 }), ({ at, level }) => ({ ...heard(at), expected: 220 * 4 ** ((level - 1) / 4) }));
        const silent = [1, 2].map(heard);
        const first = Array.headNonEmpty(played);
        const last = Array.lastNonEmpty(played);

        played.forEach(({ pitch, expected }) => {
            assert.approximately(pitch / expected, 1, 0.03);
        });
        silent.forEach(({ left, right }) => {
            assert.isBelow(left + right, 0.001);
        });
        assert.isAbove(first.left, 5 * first.right);
        assert.isAbove(last.right, 5 * last.left);
        yield* act(() => vi.waitFor(() => assert.strictEqual(listen.getAttribute('aria-pressed'), 'false')));
    }),
);
