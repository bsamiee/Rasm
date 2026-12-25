import 'virtual:@rasm/web-ui/theme.css';
import '@rasm/web-ui/styles/ui.css';
import { expect, it } from '@effect/vitest';
import { openCase } from '@rasm/testing/web/open-case';
import { scanAccessibility } from '@rasm/testing/web/scan-accessibility';
import { Effect } from 'effect';
import { type Locator, page } from 'vitest/browser';
import { ColorCases } from '#/input/color.cases';

// --- [FIXTURES] ------------------------------------------------------------------------

const part = (name: string) => page.elementLocator(document.querySelector<HTMLElement>(`[part~="${name}"]`) ?? document.body);

const hue = () => page.elementLocator(document.querySelector<HTMLElement>('[part~="InputColor-hue"] [part~="InputSlider-control"]') ?? document.body);

const code = page.getByRole('textbox', { name: 'Color code' });

const at = (locator: ReturnType<typeof part>, x: number, y: number) => {
    const { width, height } = locator.element().getBoundingClientRect();
    return [width * x, height * y] as const;
};

const openReady = (state: Parameters<typeof openCase>[0]) =>
    openCase(state, { style: 'inline-size: 320px; margin: 40px' }).pipe(
        Effect.tap(() =>
            Effect.promise(() =>
                expect
                    .poll(() => {
                        const element = document.querySelector('[part~="InputXyPad-control"]');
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

it.live(
    'gives back the very color when the hue returns to where its drag began, though hues on the way hold less chroma',
    Effect.fnUntraced(function* () {
        const { pointer, expectStatus, coordsIn } = yield* openReady(ColorCases.brick);
        const on = coordsIn(hue());
        const [y] = at(hue(), 0, 0.5).slice(1);
        const { width } = hue().element().getBoundingClientRect();
        const start = Number(new Map([...document.querySelectorAll('input')].map((input) => [input.getAttribute('aria-label') ?? input.labels?.[0]?.textContent ?? '', input.value])).get('Hue') ?? 0) / 360;
        yield* pointer({ ...on(width * start, y ?? 0), keys: '[MouseLeft>]' }, on(width * 0.6, y ?? 0));
        yield* Effect.promise(() => expect.poll(() => page.getByRole('status', { name: 'Value' }).element().textContent).not.toBe('#aa3b2f'));
        yield* expectStatus('Saves', '0');
        yield* pointer(on(width * start, y ?? 0), { keys: '[/MouseLeft]' });
        yield* expectStatus('Value', '#aa3b2f');
    }),
);

it.live(
    'shades along the plane from gray at the left to black at the bottom',
    Effect.fnUntraced(function* () {
        const { pointer, expectStatus, coordsIn } = yield* openReady(ColorCases.brick);
        const plane = part('InputXyPad-control');
        const on = coordsIn(plane);
        yield* pointer({ ...on(...at(plane, 0.5, 0.5)), keys: '[MouseLeft>]' }, on(...at(plane, -0.02, 1.1)));
        yield* expectStatus('Value', '#000000');
        yield* pointer(on(...at(plane, -0.02, -0.1)));
        yield* expectStatus('Value', '#ffffff');
        yield* expectStatus('Saves', '0');
        yield* pointer({ keys: '[/MouseLeft]' });
        yield* expectStatus('Saves', '1');
    }),
);

it.live.each([
    { typed: '2060c0{Enter}', value: '#2060c0', saves: '1' },
    { typed: 'tomato{Enter}', value: '#ff6347', saves: '1' },
    { typed: 'nonsense{Enter}', value: '#aa3b2f', saves: '0' },
    { typed: '2060c0{Escape}', value: '#aa3b2f', saves: '0' },
])(
    'reads "$typed" as $value',
    Effect.fnUntraced(function* ({ typed, value, saves }) {
        const { keyboard, expectStatus } = yield* openReady(ColorCases.brick);
        yield* Effect.promise(() => code.tripleClick());
        yield* keyboard(typed);
        yield* expectStatus('Value', value);
        yield* expectStatus('Saves', saves);
        yield* Effect.promise(() => expect.element(page.getByRole('alert')).toHaveLength(typed.startsWith('nonsense') ? 1 : 0));
    }),
);

it.live(
    'keeps a color wider than sRGB when its field is only passed through',
    Effect.fnUntraced(function* () {
        const { keyboard, expectStatus } = yield* openReady(ColorCases.wide);
        yield* focus(code);
        yield* keyboard('{Tab}');
        yield* expectStatus('Saves', '0');
        yield* Effect.promise(() => expect.element(code).toHaveValue('color(display-p3 1 0 0)'));
    }),
);

it.live(
    'paints the plane it is read from',
    Effect.fnUntraced(function* () {
        yield* openReady(ColorCases.brick);
        const redAt = (row: 'top' | 'bottom') => {
            const canvas = part('InputColor-paint').element();
            return canvas instanceof HTMLCanvasElement ? canvas.getContext('2d', { colorSpace: 'display-p3' })?.getImageData(0, row === 'top' ? 0 : canvas.height - 1, 1, 1).data[0] : undefined;
        };
        yield* Effect.promise(() => expect.poll(() => redAt('top')).toBeGreaterThan(250));
        yield* Effect.promise(() => expect.poll(() => redAt('bottom')).toBeLessThan(5));
    }),
);

it.live.each(['brick', 'gray', 'wide'] as const)(
    'names every control of a %s color for a screen reader',
    Effect.fnUntraced(function* (state) {
        const { container } = yield* openReady(ColorCases[state]);

        expect(yield* Effect.promise(() => scanAccessibility(container))).toStrictEqual([]);
    }),
);
