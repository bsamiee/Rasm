import 'virtual:@rasm/web-ui/theme.css';
import '@rasm/web-ui/styles/ui.css';
import { expect, it } from '@effect/vitest';
import { scanAccessibility } from '@rasm/testing/web/scan-accessibility';
import { Effect } from 'effect';
import { page } from 'vitest/browser';
import { ColorCases } from '#/input/color.cases';
import { openControl } from '#/input/open-control.browser';

// --- [FIXTURES] ------------------------------------------------------------------------

const open = openControl('.part-InputXyPad-control');

const code = page.getByRole('textbox', { name: 'Color code' });

// --- [TESTS] ---------------------------------------------------------------------------

it.live(
    'gives back the very color when the hue returns to where its drag began, though hues on the way hold less chroma',
    Effect.fnUntraced(function* () {
        const { container, pointer, expectStatus, coordsIn } = yield* open(ColorCases.brick);
        const track = yield* Effect.fromNullishOr(container.querySelector<HTMLElement>('.part-InputColor-hue .part-InputSlider-control'));
        const hue = yield* Effect.fromNullishOr(track.querySelector('input'));
        const { width, height } = track.getBoundingClientRect();
        const on = coordsIn(page.elementLocator(track));
        const start = on(width * (hue.valueAsNumber / Number(hue.max)), height / 2);
        yield* pointer({ ...start, keys: '[MouseLeft>]' }, on(width * 0.6, height / 2));
        yield* Effect.promise(() => expect.poll(() => page.getByRole('status', { name: 'Value' }).element().textContent).not.toBe('#aa3b2f'));
        yield* expectStatus('Saves', '0');
        yield* pointer(start, { keys: '[/MouseLeft]' });
        yield* expectStatus('Value', '#aa3b2f');
    }),
);

it.live(
    'shades along the plane from gray at the left to black at the bottom',
    Effect.fnUntraced(function* () {
        const { pointer, expectStatus, at } = yield* open(ColorCases.brick);
        yield* pointer({ ...at(0.5, 0.5), keys: '[MouseLeft>]' }, at(-0.02, 1.1));
        yield* expectStatus('Value', '#000000');
        yield* pointer(at(-0.02, -0.1));
        yield* expectStatus('Value', '#ffffff');
        yield* expectStatus('Saves', '0');
        yield* pointer({ keys: '[/MouseLeft]' });
        yield* expectStatus('Saves', '1');
    }),
);

it.live.each([
    { typed: '2060c0{Enter}', value: '#2060c0', saves: '1', alerts: 0 },
    { typed: 'tomato{Enter}', value: '#ff6347', saves: '1', alerts: 0 },
    { typed: 'nonsense{Enter}', value: '#aa3b2f', saves: '0', alerts: 1 },
    { typed: '2060c0{Escape}', value: '#aa3b2f', saves: '0', alerts: 0 },
])(
    'reads "$typed" as $value',
    Effect.fnUntraced(function* ({ typed, value, saves, alerts }) {
        const { keyboard, expectStatus } = yield* open(ColorCases.brick);
        yield* Effect.promise(() => code.tripleClick());
        yield* keyboard(typed);
        yield* expectStatus('Value', value);
        yield* expectStatus('Saves', saves);
        yield* Effect.promise(() => expect.element(page.getByRole('alert')).toHaveLength(alerts));
    }),
);

it.live(
    'keeps a color wider than sRGB when its field is only passed through',
    Effect.fnUntraced(function* () {
        const { keyboard, expectStatus } = yield* open(ColorCases.wide);
        code.element().focus();
        yield* keyboard('{Tab}');
        yield* expectStatus('Saves', '0');
        yield* Effect.promise(() => expect.element(code).toHaveValue('color(display-p3 1 0 0)'));
    }),
);

it.live(
    'paints the plane it is read from',
    Effect.fnUntraced(function* () {
        const { container } = yield* open(ColorCases.brick);
        const canvas = yield* Effect.fromNullishOr(container.querySelector<HTMLCanvasElement>('.part-InputColor-paint'));
        const redAt = (y: number) => canvas.getContext('2d', { colorSpace: 'display-p3' })?.getImageData(0, y, 1, 1).data[0];
        yield* Effect.promise(() => expect.poll(() => redAt(0)).toBeGreaterThan(250));
        yield* Effect.promise(() => expect.poll(() => redAt(canvas.height - 1)).toBeLessThan(5));
    }),
);

it.live.each(['brick', 'gray', 'wide'] as const)(
    'names every control of a %s color for a screen reader',
    Effect.fnUntraced(function* (state) {
        const { container } = yield* open(ColorCases[state]);

        expect(yield* Effect.promise(() => scanAccessibility(container))).toStrictEqual([]);
    }),
);
