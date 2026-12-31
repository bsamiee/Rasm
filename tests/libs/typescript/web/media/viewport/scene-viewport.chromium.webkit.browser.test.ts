import '@rasm/web-media/viewport/scene-viewport.css';
import '@rasm/web-ui/styles/ui.css';
import { assert, it } from '@effect/vitest';
import { emulateMedia } from '@rasm/testing/web/emulate-media';
import { nextFrame } from '@rasm/testing/web/next-frame';
import { openCase } from '@rasm/testing/web/open-case';
import { pixelsOf } from '@rasm/testing/web/pixels-of';
import { scanAccessibility } from '@rasm/testing/web/scan-accessibility';
import { Pacing } from '@rasm/web-effects/pacing';
import { Array, Effect, Equal, Order, Record } from 'effect';
import { expect, vi } from 'vitest';
import { page, userEvent } from 'vitest/browser';
import { SceneViewportCases } from '#/viewport/scene-viewport.cases';

// --- [VALUES] --------------------------------------------------------------------------

const FACES = { front: [0, 0, 255], left: [255, 0, 0], top: [255, 255, 255] } as const;
const SIDE = 400;

// --- [FIXTURES] ------------------------------------------------------------------------

const cornerAt = (azimuth: number) => {
    const distance = Math.sqrt(3) / 2 / Math.sin(Math.PI / 12);
    const across = -(Math.cos(azimuth) + Math.sin(azimuth)) / 2;
    const toward = (Math.cos(azimuth) - Math.sin(azimuth)) / 2;
    return SIDE / 2 + ((across / (distance - toward)) * SIDE) / 2 / Math.tan(Math.PI / 12);
};

const drawings = () => {
    const calls = [vi.spyOn(WebGL2RenderingContext.prototype, 'drawArrays'), vi.spyOn(WebGL2RenderingContext.prototype, 'drawElements')];
    const count = () => calls.reduce((total, { mock }) => total + mock.calls.length, 0);
    const isPaused = Effect.suspend(() => {
        const before = count();
        return Effect.map(Effect.repeat(nextFrame, { times: 20 }), () => count() === before);
    });
    return { count, rests: Effect.repeat(isPaused, { until: Boolean, times: 5 }) };
};

const edges = (canvas: Element) =>
    Effect.map(pixelsOf(canvas), ({ at }) => {
        const blue = Array.makeBy(SIDE, (x) => x).filter((x) => at(x, SIDE / 2)[2] > 200 && at(x, SIDE / 2)[0] < 50);
        return { from: blue[0] ?? SIDE, to: (blue.at(-1) ?? 0) + 1 };
    });

const heldClock = Effect.gen(function* () {
    const signal = yield* Effect.abortSignal;
    const clock = yield* Effect.acquireRelease(
        Effect.sync(() => vi.spyOn(performance, 'now').mockReturnValue(performance.now())),
        (spy) => Effect.sync(() => spy.mockRestore()),
    );
    ['pointerdown', 'pointermove', 'pointerup'].forEach((type) => {
        globalThis.addEventListener(
            type,
            (event) => {
                Object.defineProperty(event, 'timeStamp', { value: performance.now() });
            },
            { capture: true, signal },
        );
    });
    const handled = Effect.repeat(nextFrame, { times: 3 });
    return (millis: number) => Effect.all([handled, Effect.sync(() => clock.mockReturnValue(performance.now() + millis)), handled], { discard: true });
});

const open = Effect.fnUntraced(function* (state: Exclude<keyof typeof SceneViewportCases, 'failing'>, style = '') {
    const tiers = yield* Pacing.Tiers;
    const sharpAtAnyPressure = Record.map(tiers, () => tiers.nominal);
    const driver = yield* openCase(SceneViewportCases[state], { width: SIDE, height: SIDE, style: `display: grid; block-size: ${SIDE}px; ${style}` }).pipe(Effect.provideService(Pacing.Tiers, sharpAtAnyPressure));
    const canvas = () => page.getByRole('img').element();
    const loaded = Effect.promise(() => vi.waitUntil(() => driver.container.querySelector("[data-status='loaded']"), { timeout: 20_000 }));
    const center = Effect.suspend(() => pixelsOf(canvas())).pipe(Effect.map(({ at }) => at(SIDE / 2, SIDE / 3)));
    const shows = Effect.fnUntraced(function* (face: keyof typeof FACES) {
        const seen = yield* Effect.repeat(Effect.andThen(nextFrame, center), { until: (color) => Equal.equals(color, FACES[face]), times: 60 });
        assert.deepStrictEqual(seen, FACES[face]);
    });
    yield* loaded;
    return { ...driver, canvas, loaded, shows };
});

// --- [TESTS] ---------------------------------------------------------------------------

it.effect.each([
    { by: 'the mouse', act: (driver: Effect.Success<ReturnType<typeof open>>) => driver.pointer({ coords: { x: 250, y: 200 } }, { keys: '[MouseLeft>]' }, { coords: { x: 200, y: 200 } }, { coords: { x: 150, y: 200 } }, { keys: '[/MouseLeft]' }) },
    {
        by: 'a held arrow key',
        act: ({ canvas, keyboard }: Effect.Success<ReturnType<typeof open>>) =>
            Effect.andThen(
                Effect.sync(() => canvas().focus()),
                keyboard('{Shift>}{ArrowLeft>2/}{/Shift}'),
            ),
    },
    {
        by: 'its leftmost button',
        act: ({ container }: Effect.Success<ReturnType<typeof open>>) => {
            const [leftmost] = Array.sortWith(container.querySelectorAll('button'), (button) => button.getBoundingClientRect().left, Order.Number);
            return Effect.forEach([1, 2, 3, 4, 5, 6], () => Effect.promise(() => userEvent.click(page.elementLocator(leftmost ?? container))));
        },
    },
] as const)(
    'turns a model a quarter to the left by $by, in both reading directions',
    Effect.fnUntraced(function* ({ act }) {
        yield* emulateMedia({ reducedMotion: 'reduce' });
        const driver = yield* open('turning', 'direction: rtl;');
        yield* driver.shows('front');
        yield* act(driver);

        yield* driver.shows('left');
    }),
);

it.effect(
    'tilts by a mouse pulled straight down, stops at the pole, and says the side a key reached',
    Effect.fnUntraced(function* () {
        yield* emulateMedia({ reducedMotion: 'reduce' });
        const { canvas, keyboard, pointer, expectStatus, shows } = yield* open('turning');
        yield* pointer({ coords: { x: 200, y: 100 } }, { keys: '[MouseLeft>]' }, { coords: { x: 200, y: 250 } }, { coords: { x: 200, y: 390 } }, { keys: '[/MouseLeft]' });
        yield* shows('top');
        canvas().focus();
        yield* keyboard('{Home}');

        yield* shows('front');
        yield* expectStatus('', 'front, 100%');
    }),
);

it.effect(
    'puts the model back when Escape is pressed during a drag',
    Effect.fnUntraced(function* () {
        yield* emulateMedia({ reducedMotion: 'reduce' });
        const { keyboard, pointer, shows } = yield* open('turning');
        yield* pointer({ coords: { x: 250, y: 200 } }, { keys: '[MouseLeft>]' }, { coords: { x: 200, y: 200 } }, { coords: { x: 150, y: 200 } });
        yield* shows('left');
        yield* keyboard('{Escape}');
        yield* pointer({ coords: { x: 140, y: 200 } }, { keys: '[/MouseLeft]' });

        yield* shows('front');
    }),
);

it.effect(
    'glides on after a throw until a press takes the model where it is, and stops at a limit without drawing on',
    Effect.fnUntraced(function* () {
        const pass = yield* heldClock;
        const { canvas, pointer, shows } = yield* open('limited', '--motion-travel: 1;');
        yield* Effect.andThen(pass(500), shows('front'));
        const shown = Effect.suspend(() => edges(canvas()));
        const at = (x: number) => ({ coords: { x, y: 200 } });
        const thrown = Effect.all([pointer(at(180), { keys: '[MouseLeft>]' }), pass(20), pointer(at(190)), pass(20), pointer(at(210), { keys: '[/MouseLeft]' }), pass(16)], { discard: true });
        yield* Effect.all([thrown, pointer({ keys: '[MouseLeft>]' }), pass(16)], { discard: true });
        const taken = yield* shown;
        assert.isAbove(taken.from, cornerAt((-30 * 2 * Math.PI) / SIDE) + 5);
        assert.isBelow(taken.from, cornerAt(-1) - 5);
        yield* pass(500);
        assert.approximately((yield* shown).from, taken.from, 2);
        yield* Effect.andThen(pointer({ keys: '[/MouseLeft]' }), pass(500));
        assert.approximately((yield* shown).from, taken.from, 2);
        yield* Effect.andThen(thrown, pass(5000));

        assert.isTrue(yield* drawings().rests);
        assert.approximately((yield* shown).from, cornerAt(-1), 2);
    }),
);

it.effect(
    'zooms by a wheel under Control and leaves a plain wheel to the page',
    Effect.fnUntraced(function* () {
        const { canvas, shows } = yield* open('turning');
        const turn = (init: WheelEventInit) => {
            const event = new WheelEvent('wheel', { deltaY: -40, clientX: 200, clientY: 200, bubbles: true, cancelable: true, ...init });
            canvas().dispatchEvent(event);
            return event.defaultPrevented;
        };
        yield* shows('front');
        assert.isTrue(yield* drawings().rests);
        const before = yield* edges(canvas());
        assert.isFalse(turn({}));
        yield* Effect.repeat(nextFrame, { times: 5 });
        assert.deepStrictEqual(yield* edges(canvas()), before);
        assert.isTrue(turn({ ctrlKey: true }));

        const nearer = yield* Effect.repeat(Effect.andThen(nextFrame, edges(canvas())), { until: ({ from }) => from < before.from, times: 60 });
        assert.isBelow(nearer.from, before.from);
        assert.isAbove(nearer.to, before.to);
    }),
);

it.effect(
    'shows a model from a file over its poster, lit without lights of its own',
    Effect.fnUntraced(function* () {
        const { canvas } = yield* open('loading');
        const center = Effect.suspend(() => pixelsOf(canvas())).pipe(Effect.map(({ at }) => at(SIDE / 2, SIDE / 2)));
        const [red, green, blue] = yield* Effect.repeat(Effect.andThen(nextFrame, center), { until: ([shade]) => shade > 0, times: 60 });

        assert.isAbove(Math.min(red, green, blue), 100);
        assert.isBelow(Math.max(red, green, blue) - Math.min(red, green, blue), 20);
    }),
);

it.effect(
    'draws only while something changes, and again in the new color when the theme changes',
    Effect.fnUntraced(function* () {
        const { container, canvas } = yield* open('contours', '--color-ink: rgb(255 0 0);');
        const row = Math.round(SIDE / 2);
        const ink = Effect.map(pixelsOf(canvas()), ({ at }) => at(SIDE / 2, row));
        assert.deepStrictEqual(yield* ink, [255, 0, 0]);
        const { count, rests } = drawings();
        assert.isTrue(yield* rests);
        const drawn = count();
        container.style.setProperty('--color-ink', 'rgb(0 0 255)');

        const seen = yield* Effect.repeat(Effect.andThen(nextFrame, ink), { until: (color) => color[2] === 255 && color[0] === 0, times: 60 });
        assert.deepStrictEqual(seen, [0, 0, 255]);
        assert.isAbove(count(), drawn);
    }),
);

it.effect(
    'keeps its buttons above the picture while it fades in, and hands a print a finished frame',
    Effect.fnUntraced(function* () {
        const { canvas, shows } = yield* open('turning', '--motion-effects-slow: 20s linear;');
        const { left, top, width, height } = page.getByRole('button', { name: 'Turn left' }).element().getBoundingClientRect();
        assert.isBelow(globalThis.Number(getComputedStyle(canvas()).opacity), 1);
        assert.strictEqual(
            document
                .elementFromPoint(left + width / 2, top + height / 2)
                ?.closest('button')
                ?.getAttribute('aria-label'),
            'Turn left',
        );
        canvas()
            .getAnimations()
            .forEach((fade) => fade.finish());
        yield* shows('front');
        yield* Effect.repeat(nextFrame, { times: 3 });
        const painter = yield* Effect.fromNullishOr(new OffscreenCanvas(SIDE, SIDE).getContext('2d'));
        const drawing = canvas();
        assert(drawing instanceof HTMLCanvasElement);
        globalThis.dispatchEvent(new Event('beforeprint'));
        painter.drawImage(drawing, 0, 0, SIDE, SIDE);

        assert.deepStrictEqual([...painter.getImageData(SIDE / 2, SIDE / 3, 1, 1).data], [...FACES.front, 255]);
    }),
);

it.effect(
    'draws again on a new canvas after the graphics device is lost',
    Effect.fnUntraced(function* () {
        const { canvas, loaded, shows } = yield* open('turning');
        const lost = canvas();
        assert(lost instanceof HTMLCanvasElement);
        lost.getContext('webgl2')?.getExtension('WEBGL_lose_context')?.loseContext();
        yield* Effect.promise(() => expect.poll(() => canvas() === lost).toBe(false));
        yield* loaded;

        yield* shows('front');
    }),
);

it.effect(
    'is reachable and named for assistive technology',
    Effect.fnUntraced(function* () {
        const { container } = yield* open('turning');

        expect(yield* Effect.promise(() => scanAccessibility(container))).toStrictEqual([]);
    }),
);
