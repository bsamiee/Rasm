import 'virtual:@rasm/web-ui/theme.css';
import '@rasm/web-ui/styles/ui.css';
import { expect, it } from '@effect/vitest';
import { scanAccessibility } from '@rasm/testing/web/scan-accessibility';
import { Effect } from 'effect';
import { page } from 'vitest/browser';
import { openControl } from '#/input/open-control.browser';
import { SliderCases } from '#/input/slider.cases';

// --- [FIXTURES] ------------------------------------------------------------------------

const open = openControl('.part-InputSlider-control');

// --- [TESTS] ---------------------------------------------------------------------------

it.live.each([
    { state: 'track', steps: [0.4, 0.7, 0.8], shown: ['70', '80'], saved: '80' },
    { state: 'persian', steps: [0.6, 0.3, 0.2], shown: ['70', '80'], saved: '80' },
    { state: 'savesAlone', steps: [0.4, 0.7, 0.8], shown: ['40', '40'], saved: '80' },
    { state: 'track', steps: [0.4, 0.9, 1.4], shown: ['90', '100'], saved: '100' },
] as const)(
    'shows each step of a drag on $state and saves it once at the end',
    Effect.fnUntraced(function* ({ state, steps: [press, first, second], shown, saved }) {
        const { pointer, expectStatus, at } = yield* open(SliderCases[state]);
        yield* pointer({ ...at(press), keys: '[MouseLeft>]' }, at(first));
        yield* expectStatus('Value', shown[0]);
        yield* pointer(at(second));
        yield* expectStatus('Value', shown[1]);
        yield* expectStatus('Saves', '');
        yield* pointer({ keys: '[/MouseLeft]' });
        yield* expectStatus('Saves', saved);
        yield* expectStatus('Value', saved);
    }),
);

it.live(
    'moves the thumb under a hand whose owner saves at the end alone',
    Effect.fnUntraced(function* () {
        const { pointer, at } = yield* open(SliderCases.savesAlone);
        yield* pointer({ ...at(0.4), keys: '[MouseLeft>]' }, at(0.8));
        yield* Effect.promise(() => expect.element(page.getByRole('slider', { name: 'Volume' })).toHaveValue('80'));
        yield* pointer({ keys: '[/MouseLeft]' });
    }),
);

it.live(
    'gives back the value a drag began from on Escape, and saves nothing',
    Effect.fnUntraced(function* () {
        const { keyboard, pointer, expectStatus, at } = yield* open(SliderCases.track);
        yield* pointer({ ...at(0.4), keys: '[MouseLeft>]' }, at(0.8));
        yield* expectStatus('Value', '80');
        yield* keyboard('{Escape}');
        yield* expectStatus('Value', '40');
        yield* pointer({ keys: '[/MouseLeft]' });
        yield* expectStatus('Saves', '');
    }),
);

it.live(
    'keeps the value when the thumb is only pressed, off its middle',
    Effect.fnUntraced(function* () {
        const { expectFocus, pointer, expectStatus, at } = yield* open(SliderCases.track);
        yield* pointer({ ...at(0.4, 0.5, 5), keys: '[MouseLeft]' });
        yield* expectFocus(page.getByRole('slider', { name: 'Volume' }));
        yield* expectStatus('Value', '40');
        yield* expectStatus('Saves', '');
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
        const { keyboard, expectStatus } = yield* open(SliderCases[state]);
        page.getByRole('slider', { name: 'Volume' }).element().focus();
        yield* keyboard(`{${key}>}`);
        yield* expectStatus('Value', value);
        yield* expectStatus('Saves', '');
        yield* keyboard(`{/${key}}`);
        yield* expectStatus('Saves', value);
    }),
);

it.live(
    'holds two thumbs apart by the steps asked for, whichever is pulled through the other',
    Effect.fnUntraced(function* () {
        const { pointer, expectStatus, at } = yield* open(SliderCases.spread);
        yield* pointer({ ...at(0.2), keys: '[MouseLeft>]' }, at(0.5), at(0.9));
        yield* expectStatus('Value', '50 to 60');
        yield* pointer({ keys: '[/MouseLeft]' }, { ...at(0.6), keys: '[MouseLeft>]' }, at(0.1));
        yield* expectStatus('Value', '50 to 60');
        yield* pointer(at(1), { keys: '[/MouseLeft]' });
        yield* expectStatus('Saves', '50 to 60, 50 to 100');
    }),
);

it.live(
    'fills the star under the pointer from its first half on',
    Effect.fnUntraced(function* () {
        const { pointer, expectStatus, at } = yield* open(SliderCases.stars);
        yield* pointer({ ...at(0.62), keys: '[MouseLeft]' });
        yield* expectStatus('Saves', '3.5');
        yield* pointer({ ...at(0.78), keys: '[MouseLeft]' });
        yield* expectStatus('Saves', '3.5, 4');
    }),
);

it.live(
    'turns the ruler with the hand',
    Effect.fnUntraced(function* () {
        const { pointer, expectStatus, at } = yield* open(SliderCases.ruler);
        yield* pointer({ ...at(0.5), keys: '[MouseLeft>]' }, at(0.5, 0.5, -60), { keys: '[/MouseLeft]' });
        yield* expectStatus('Saves', /^[56]$/v);
    }),
);

it.live(
    'takes no press and no key while it is off',
    Effect.fnUntraced(function* () {
        const { pointer, expectStatus, at } = yield* open(SliderCases.disabled);
        yield* pointer({ ...at(0.8), keys: '[MouseLeft]' });
        yield* Effect.promise(() => expect.element(page.getByRole('slider', { name: 'Volume' })).toBeDisabled());
        yield* expectStatus('Value', '40');
    }),
);

it.live.each(['track', 'persian', 'upright', 'spread', 'empty', 'ruler', 'stars'] as const)(
    'names %s and its value for a screen reader',
    Effect.fnUntraced(function* (state) {
        const { container } = yield* open(SliderCases[state]);

        expect(yield* Effect.promise(() => scanAccessibility(container))).toStrictEqual([]);
    }),
);
