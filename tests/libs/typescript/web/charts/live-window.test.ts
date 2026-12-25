import { assert, it, vi } from '@effect/vitest';
import { Format } from '@rasm/intl/format';
import { chart } from '@rasm/web-charts/chart';
import { ChartProvider } from '@rasm/web-charts/provider';
import { ChartTheme } from '@rasm/web-charts/theme';
import { Transition } from '@rasm/web-motion/transition';
import { lineY } from '@tanstack/charts/line';
import { scaleLinear } from '@tanstack/charts/scales/linear';
import { scaleUtc } from '@tanstack/charts/scales/time';
import { defineChart } from '@tanstack/charts/scene';
import { Array, DateTime, Effect, Number, Random, Schema } from 'effect';
import { Story } from 'effect/ui/testing';

// --- [FIXTURES] ------------------------------------------------------------------------

const Readings = chart({
    name: 'Readings',
    data: Schema.Struct({ rows: Schema.Array(Schema.Struct({ at: Schema.Date, value: Schema.Finite })) }),
    feed: ({ rows }) => ({ rows, x: 'at', y: 'value', window: '60 seconds', trend: {} }),
    definition: (_data, _environment, { x, y, rows }) => defineChart({ marks: [lineY(rows, { x: 'at', y: 'value', key: ({ at }) => at.getTime() })], scales: { x: { scale: scaleUtc().domain(x), axis: false }, y: { scale: scaleLinear().domain(y), axis: false } }, focus: 'nearest-x' }),
});

const locale = new Intl.Locale('en-GB');

const environment = { locale, format: Format.of(locale), theme: ChartTheme.make({}), markBudget: 1000, transition: Transition.spring('500 millis'), hasMotion: true, direction: 'ltr' as const };

const past = Array.range(-90, 0);

const watch = (valueAt: (second: number) => number = Math.sin) => {
    const rowsAt = (seconds: readonly number[]) => ({ rows: seconds.map((second) => ({ at: DateTime.toDateUtc(DateTime.makeUnsafe(second * 1000)), value: valueAt(second) })) });
    return Effect.sync(() => {
        vi.stubGlobal('devicePixelRatio', 1);
        const story = Story.start(Readings, { data: rowsAt(past), label: 'Readings' });
        story.shared(ChartProvider, environment);
        const parts = () => Story.parts(Readings, story.current);
        return {
            parts,
            present: () => globalThis.Number(parts().scene.scales['x']?.domain[1]) / 1000,
            supply: (seconds: readonly number[]) => {
                story.props((props) => ({ ...props, data: rowsAt(seconds) }));
                story.pending.slice(-1).forEach(({ command }) => {
                    story.keepPending(command);
                });
            },
            pause: (paused: boolean) => story.props((props) => ({ ...props, paused })),
            tick: (second: number) =>
                story.subscriptions.slice(0, 1).forEach(() => {
                    story.send({ _tag: 'Ticked', time: second * 1000 });
                }),
        };
    });
};

// --- [TESTS] ---------------------------------------------------------------------------

it.effect.prop(
    'moves forward alone and stays with a feed, however late its rows come and however slowly it runs',
    { pace: Schema.Finite.check(Schema.isBetween({ minimum: 0.5, maximum: 1 })), lateness: Schema.Array(Schema.Finite.check(Schema.isBetween({ minimum: 0, maximum: 4 }))).check(Schema.isMinLength(4), Schema.isMaxLength(12)) },
    Effect.fnUntraced(function* ({ pace, lateness }) {
        const { present, supply, tick } = yield* watch();
        const arrivals = Array.makeBy(20, (index) => ({ second: (index + 1) * pace, at: index + 1 + (lateness[index % lateness.length] ?? 0) }));
        tick(0);
        const seen = Array.makeBy(160, (frame) => {
            const now = (frame + 1) / 8;
            const come = arrivals.filter(({ at }) => at <= now);
            come.filter(({ at }) => at > now - 1 / 8)
                .slice(0, 1)
                .forEach(() => supply([...past, ...come.map(({ second }) => second)]));
            tick(now);
            return { at: present(), newest: come.at(-1)?.second ?? 0 };
        });
        const strides = Array.zipWith(seen, seen.slice(1), (before, after) => after.at - before.at);
        const last = Array.lastNonEmpty(seen);

        assert.isAtLeast(Number.ReducerMin.combineAll(strides), 0);
        assert.isBelow(Math.abs(last.at - last.newest), 6);
    }),
    { arbitrary: { runs: 20 } },
);

it.effect(
    'holds a paused picture while its feed runs on and drops old rows, and returns to the present in one glide',
    Effect.fnUntraced(function* () {
        const { parts, pause, present, supply, tick } = yield* watch();
        const feed = (from: number, until: number) => Array.range(Math.round(from * 10), Math.round(until * 10)).map((tenth) => tenth / 10);
        const run = (from: number, until: number) =>
            feed(from, until).map((now) => {
                supply(Array.range(Math.floor(now) - 70, Math.floor(now)));
                tick(now);
                return present();
            });
        const picture = () => ({ present: present(), points: parts().scene.points.map(({ x, y }) => [x, y]) });
        run(0, 10);
        pause(true);
        const held = picture();
        run(10.1, 40);
        assert.deepStrictEqual(picture(), held);
        pause(false);
        const back = run(40.1, 43);
        const [first = 0] = back;

        assert.isBelow(first - held.present, 5);
        assert.isAtLeast(Number.ReducerMin.combineAll(Array.zipWith(back, back.slice(1), (before, after) => after - before)), 0);
        assert.approximately(back.at(-1) ?? 0, 43, 0.5);
    }),
);

it.effect.each([
    { feed: 'noise', slope: 0, trend: 0 },
    { feed: 'a noisy climb', slope: 0.5, trend: 1 },
    { feed: 'a noisy fall', slope: -0.5, trend: -1 },
])(
    'says $trend for the direction of $feed, and changes its mind in few of 200 readings',
    Effect.fnUntraced(function* ({ slope, trend }) {
        const noise = yield* Random.withSeed(Effect.replicateEffect(Random.next, 300), 'direction');
        const { parts, supply, tick } = yield* watch((second) => slope * second + 4 * (noise[second + 90] ?? 0));
        const seen = Array.range(0, 200).map((second) => {
            supply(Array.range(second - 90, second));
            tick(second);
            return Math.sign(parts().latest[0]?.trend ?? 0);
        });

        assert.isAtMost(Array.dedupeAdjacent(seen).length, 10);
        assert.isAtLeast(seen.filter((shown) => shown === trend).length, 180);
    }),
);
