import 'virtual:@rasm/web-ui/theme.css';
import '@rasm/web-ui/styles/ui.css';
import { expect, it } from '@effect/vitest';
import { openCase } from '@rasm/testing/web/open-case';
import { scanAccessibility } from '@rasm/testing/web/scan-accessibility';
import { Effect } from 'effect';
import { type Locator, page } from 'vitest/browser';
import { SliderCases } from '#/input/slider.cases';

// --- [FIXTURES] ------------------------------------------------------------------------

const body = () => page.elementLocator(document.querySelector<HTMLElement>('[part~="InputSlider-control"]') ?? document.body);

const along = (share: number) => {
    const { width, height } = body().element().getBoundingClientRect();
    return [width * share, height / 2] as const;
};

const openReady = (state: Parameters<typeof openCase>[0]) =>
    openCase(state, { style: 'inline-size: 320px; margin: 40px' }).pipe(
        Effect.tap(() =>
            Effect.promise(() =>
                expect
                    .poll(() => {
                        const element = document.querySelector('[part~="InputSlider-control"]');
                        return element instanceof HTMLElement ? element.style.touchAction : '';
                    })
                    .not.toBe(''),
            ),
        ),
    );

const focus = (locator: Locator) =>
    Effect.sync(() => {
        HTMLElement.prototype.focus.call(locator.element());
    });

// --- [TESTS] ---------------------------------------------------------------------------

it.live.each([
    { state: 'track', steps: [0.4, 0.7, 0.8], shown: ['70', '80'], saved: '80' },
    { state: 'persian', steps: [0.6, 0.3, 0.2], shown: ['70', '80'], saved: '80' },
    { state: 'savesAlone', steps: [0.4, 0.7, 0.8], shown: ['40', '40'], saved: '80' },
    { state: 'track', steps: [0.4, 0.9, 1.4], shown: ['90', '100'], saved: '100' },
] as const)(
    'shows each step of a drag on $state and saves it once at the end',
    Effect.fnUntraced(function* ({ state, steps: [press, first, second], shown, saved }) {
        const { point, reads, within } = yield* openReady(SliderCases[state]);
        const at = within(body());
        yield* point({ ...at(...along(press)), keys: '[MouseLeft>]' }, at(...along(first)));
        yield* reads('Value', shown[0]);
        yield* point(at(...along(second)));
        yield* reads('Value', shown[1]);
        yield* reads('Saves', '');
        yield* point({ keys: '[/MouseLeft]' });
        yield* reads('Saves', saved);
        yield* reads('Value', saved);
    }),
);

it.live(
    'moves the thumb under a hand whose owner saves at the end alone',
    Effect.fnUntraced(function* () {
        const { point, within } = yield* openReady(SliderCases.savesAlone);
        const at = within(body());
        yield* point({ ...at(...along(0.4)), keys: '[MouseLeft>]' }, at(...along(0.8)));
        yield* Effect.promise(() => expect.element(page.getByRole('slider', { name: 'Volume' })).toHaveValue('80'));
        yield* point({ keys: '[/MouseLeft]' });
    }),
);

it.live(
    'gives back the value a drag began from on Escape, and saves nothing',
    Effect.fnUntraced(function* () {
        const { keys, point, reads, within } = yield* openReady(SliderCases.track);
        const at = within(body());
        yield* point({ ...at(...along(0.4)), keys: '[MouseLeft>]' }, at(...along(0.8)));
        yield* reads('Value', '80');
        yield* keys('{Escape}');
        yield* reads('Value', '40');
        yield* point({ keys: '[/MouseLeft]' });
        yield* reads('Saves', '');
    }),
);

it.live(
    'keeps the value when the thumb is only pressed, off its middle',
    Effect.fnUntraced(function* () {
        const { focused, point, reads, within } = yield* openReady(SliderCases.track);
        const [x, y] = along(0.4);
        yield* point({ ...within(body())(x + 5, y), keys: '[MouseLeft]' });
        yield* focused(page.getByRole('slider', { name: 'Volume' }));
        yield* reads('Value', '40');
        yield* reads('Saves', '');
    }),
);

it.live.each([
    { state: 'track', key: 'ArrowRight', value: '45' },
    { state: 'persian', key: 'ArrowRight', value: '35' },
    { state: 'persian', key: 'ArrowUp', value: '45' },
    { state: 'track', key: 'PageUp', value: '90' },
    { state: 'track', key: 'End', value: '100' },
    { state: 'upright', key: 'ArrowUp', value: '45' },
    { state: 'ruler', key: 'ArrowRight', value: '1' },
    { state: 'stars', key: 'ArrowRight', value: '2.5' },
] as const)(
    'steps $state to $value by $key and saves when the key is let go',
    Effect.fnUntraced(function* ({ state, key, value }) {
        const { keys, reads } = yield* openReady(SliderCases[state]);
        yield* focus(page.getByRole('slider', { name: 'Volume' }));
        yield* keys(`{${key}>}`);
        yield* reads('Value', value);
        yield* reads('Saves', '');
        yield* keys(`{/${key}}`);
        yield* reads('Saves', value);
    }),
);

it.live(
    'holds two thumbs apart by the steps asked for, whichever is pulled through the other',
    Effect.fnUntraced(function* () {
        const { point, reads, within } = yield* openReady(SliderCases.spread);
        const at = within(body());
        yield* point({ ...at(...along(0.2)), keys: '[MouseLeft>]' }, at(...along(0.5)), at(...along(0.9)));
        yield* reads('Value', '50 to 60');
        yield* point({ keys: '[/MouseLeft]' }, { ...at(...along(0.6)), keys: '[MouseLeft>]' }, at(...along(0.1)));
        yield* reads('Value', '50 to 60');
        yield* point(at(...along(1)), { keys: '[/MouseLeft]' });
        yield* reads('Saves', '50 to 60, 50 to 100');
    }),
);

it.live(
    'fills the star under the pointer from its first half on',
    Effect.fnUntraced(function* () {
        const { point, reads, within } = yield* openReady(SliderCases.stars);
        const at = within(body());
        yield* point({ ...at(...along(0.62)), keys: '[MouseLeft]' });
        yield* reads('Saves', '3.5');
        yield* point({ ...at(...along(0.78)), keys: '[MouseLeft]' });
        yield* reads('Saves', '3.5, 4');
    }),
);

it.live(
    'turns the ruler with the hand',
    Effect.fnUntraced(function* () {
        const { point, reads, within } = yield* openReady(SliderCases.ruler);
        const at = within(body());
        const [x, y] = along(0.5);
        yield* point({ ...at(x, y), keys: '[MouseLeft>]' }, at(x - 60, y), { keys: '[/MouseLeft]' });
        yield* reads('Saves', /^[56]$/v);
    }),
);

it.live(
    'takes no press and no key while it is off',
    Effect.fnUntraced(function* () {
        const { point, reads, within } = yield* openCase(SliderCases.disabled, { style: 'inline-size: 320px; margin: 40px' });
        yield* point({ ...within(body())(...along(0.8)), keys: '[MouseLeft]' });
        yield* Effect.promise(() => expect.element(page.getByRole('slider', { name: 'Volume' })).toBeDisabled());
        yield* reads('Value', '40');
    }),
);

it.live.each(['track', 'persian', 'upright', 'spread', 'empty', 'ruler', 'stars'] as const)(
    'names %s and its value for a screen reader',
    Effect.fnUntraced(function* (state) {
        const { container } = yield* openReady(SliderCases[state]);

        expect(yield* Effect.promise(() => scanAccessibility(container))).toStrictEqual([]);
    }),
);
