import { assert, it, layer, vi } from '@effect/vitest';
import { attachElement } from '@rasm/testing/web/attach-element';
import { openCase } from '@rasm/testing/web/open-case';
import { Pacing } from '@rasm/web-effects/pacing';
import { Paint } from '@rasm/web-effects/paint';
import { Blobs } from '@rasm/web-effects/programs/blobs';
import { ColorPoints } from '@rasm/web-effects/programs/color-points';
import { Contours } from '@rasm/web-effects/programs/contours';
import { Dissolve } from '@rasm/web-effects/programs/dissolve';
import { Lattice } from '@rasm/web-effects/programs/lattice';
import { Noise } from '@rasm/web-effects/programs/noise';
import { Picture } from '@rasm/web-effects/programs/picture';
import { Ripples } from '@rasm/web-effects/programs/ripples';
import { Trail } from '@rasm/web-effects/programs/trail';
import { RenderingContext } from '@rasm/web-effects/rendering-context';
import { Shader } from '@rasm/web-effects/shader';
import { Array, Effect, Function, Layer, Queue, Record, Schedule } from 'effect';
import { BrowserHost } from 'effect/ui/html';
import { ShaderCases } from '#/shader.cases';

// --- [FIXTURES] ------------------------------------------------------------------------

const COLORS = ':root { --color-accent-fill: rgb(255 0 0); --color-accent-tint: rgb(255 200 200); --color-success-fill: rgb(0 255 0); --color-neutral-text: rgb(0 0 0); --color-canvas: rgb(255 255 255); }';

const fallback = [Paint.Solid({ color: 'success-fill' })] as const;

const flat = [[{ color: 'accent-fill' }]] as const;

const clear = [[{ color: 'accent-fill', alpha: 0 }, { color: 'accent-fill' }]] as const;

const until = (test: () => boolean) => Effect.sync(test).pipe(Effect.repeat({ until: Boolean, schedule: Schedule.spaced('16 millis') }), Effect.timeout('10 seconds'), Effect.orDie);

const unhurried = Layer.succeed(Pacing.Tiers)(Record.map({ nominal: 0, fair: 0, serious: 0, critical: 0 }, () => ({ rate: Number.POSITIVE_INFINITY, scale: 1 })));

const split = (left: string, right: string) => `data:image/svg+xml,${encodeURIComponent(`<svg xmlns='http://www.w3.org/2000/svg' width='320' height='256'><rect width='160' height='256' fill='${left}'/><rect x='160' width='160' height='256' fill='${right}'/></svg>`)}`;

const shown = Effect.fnUntraced(function* (look: Omit<Parameters<typeof Shader.make>[0], 'program' | 'fallback'> & { readonly program?: Parameters<typeof Shader.make>[0]['program'] }, pictures: readonly string[] = []) {
    yield* attachElement('style', { textContent: COLORS });
    const page = yield* attachElement('main');
    page.style.inlineSize = '320px';
    yield* BrowserHost.mountEffect(ShaderCases.drift.component, { pictures, look: Shader.make({ program: Noise, fallback, speed: 0, ...look }) }, page, { head: false });
    yield* Effect.forEach(page.querySelectorAll('img'), (image) => Effect.promise(() => image.decode()), { discard: true });
    return page;
});

const picture = Effect.fnUntraced(function* (page: Element) {
    const canvas = yield* Effect.fromNullishOr(page.querySelector('canvas'));
    yield* until(() => 'drawn' in canvas.dataset);
    const painter = yield* Effect.fromNullishOr(canvas.getContext('2d'));
    const { data } = painter.getImageData(0, 0, canvas.width, canvas.height, { colorSpace: 'srgb' });
    const at = (x: number, y: number) => Array.fromIterable(data.subarray((y * canvas.width + x) * 4, (y * canvas.width + x + 1) * 4));
    return { alpha: (x: number, y: number) => at(x, y)[3] ?? 0, at, colors: new Set(Array.makeBy(Math.floor(data.length / 4), (pixel) => data.subarray(pixel * 4, pixel * 4 + 4).join(' '))) };
}, Effect.orDie);

const settled = (page: Element) => Effect.andThen(picture(page), Effect.sleep('100 millis'));

const draws = () => vi.spyOn(CanvasRenderingContext2D.prototype, 'drawImage').mock.calls;

// --- [TESTS] ---------------------------------------------------------------------------

layer(Layer.merge(RenderingContext.layer, unhurried), { excludeTestServices: true })((test) => {
    test.effect.each(
        Record.keys(ShaderCases)
            .filter((state) => state !== 'pointerRipples')
            .map((state) => ({ state })),
    )(
        'draws the state $state in many colors',
        Effect.fnUntraced(function* ({ state }) {
            yield* attachElement('style', { textContent: COLORS });
            const { container } = yield* openCase(ShaderCases[state], { style: 'inline-size: 320px' });
            yield* picture(container).pipe(Effect.repeat({ until: ({ colors }) => colors.size > 3, schedule: Schedule.spaced('16 millis') }), Effect.timeout('10 seconds'));
        }),
    );

    test.effect(
        'takes the colors of its page, and new ones once they change',
        Effect.fnUntraced(function* () {
            const page = yield* shown({ ramp: flat });
            yield* settled(page);
            assert.deepStrictEqual((yield* picture(page)).at(20, 20), [255, 0, 0, 255]);
            const calls = draws();
            page.style.setProperty('--color-accent-fill', 'rgb(0 0 255)');
            yield* until(() => calls.length > 0);
            assert.deepStrictEqual((yield* picture(page)).at(20, 20), [0, 0, 255, 255]);
        }),
    );

    test.effect.each([
        { name: 'where its domain is centered', center: [0.25, 0.5], lit: [80, 60], bare: [240, 60] },
        { name: 'where a signal has moved the center', center: [{ follows: '--place', from: 0.25, to: 0.75 }, 0.5], lit: [240, 60], bare: [80, 60] },
    ] as const)(
        'draws a disc $name and leaves the rest clear',
        Effect.fnUntraced(function* ({ center, lit: [litX, litY], bare: [bareX, bareY] }) {
            yield* attachElement('style', { textContent: ':root { --place: 1; }' });
            const { alpha } = yield* picture(yield* shown({ program: Blobs, ramp: clear, params: { rim: 0, fill: 2, glow: 0, shade: 0 }, domain: { center }, toneMap: { knee: 1 } }));
            assert.deepStrictEqual([alpha(litX, litY), alpha(bareX, bareY)], [255, 0]);
        }),
    );

    test.effect(
        'draws nothing past the horizon of a tilted plane',
        Effect.fnUntraced(function* () {
            const { alpha } = yield* picture(yield* shown({ program: Lattice, ramp: clear, params: { tiles: 1, size: 1 }, domain: { tilt: 68, center: [0.5, 0.5] }, toneMap: { gain: 4, knee: 1 } }));
            assert.deepStrictEqual([alpha(160, 10), alpha(160, 250)], [0, 255]);
        }),
    );

    test.effect.each([{ levels: 2 }, { levels: 4 }])(
        'reduces a field to $levels shades through an ordered screen',
        Effect.fnUntraced(function* ({ levels }) {
            const { colors } = yield* picture(yield* shown({ ramp: [[{ color: 'neutral-text' }, { color: 'canvas' }]], params: { contrast: 4 }, toneMap: { screen: 'ordered', levels } }));
            assert.strictEqual(colors.size, levels);
        }),
    );

    test.effect(
        'reads the picture it is given',
        Effect.fnUntraced(function* () {
            const page = yield* shown({ program: Picture, ramp: [[{ color: 'neutral-text' }, { color: 'canvas' }]], toneMap: { knee: 1 } }, [split('black', 'white')]);
            yield* settled(page);
            const { at } = yield* picture(page);
            assert.deepStrictEqual(
                [at(20, 128), at(300, 128)],
                [
                    [0, 0, 0, 255],
                    [255, 255, 255, 255],
                ],
            );
        }),
    );

    test.effect.each([
        { progress: 0, left: [255, 0, 0, 255], right: [0, 0, 255, 255] },
        { progress: 1, left: [0, 255, 0, 255], right: [255, 255, 0, 255] },
    ])(
        'shows one whole picture of a pair at the end $progress of its way',
        Effect.fnUntraced(function* ({ progress, left, right }) {
            const page = yield* shown({ program: Dissolve, ramp: flat, params: { progress } }, [split('#f00', '#00f'), split('#0f0', '#ff0')]);
            yield* settled(page);
            const { at } = yield* picture(page);
            assert.deepStrictEqual([at(20, 128), at(300, 128)], [left, right]);
        }),
    );

    test.effect(
        'draws lines at equal distances from the shape in a picture',
        Effect.fnUntraced(function* () {
            const page = yield* shown({ program: Contours, ramp: [[{ color: 'accent-fill', alpha: 0 }, { color: 'accent-fill' }]], params: { spacing: 0.25, width: 0.02, reach: 8 }, toneMap: { gain: 2 } }, [split('black', 'none')]);
            yield* settled(page);
            const { alpha } = yield* picture(page);
            assert.deepStrictEqual(
                [192, 224, 256].map((x) => alpha(x, 128) > 200),
                [true, false, true],
            );
        }),
    );

    test.effect(
        'blends the colors of as many points as it is given',
        Effect.fnUntraced(function* () {
            const look = { program: ColorPoints, ramp: [[{ color: 'accent-fill' }, { color: 'success-fill' }]], params: { falloff: 40, grain: 0 } } as const;
            const { at } = yield* picture(yield* shown({ ...look, records: [{ at: [-0.5, 0] }, { at: [0.5, 0] }] }));
            assert.deepStrictEqual(
                [at(4, 60), at(155, 60)],
                [
                    [255, 0, 0, 255],
                    [0, 255, 0, 255],
                ],
            );
            const { colors } = yield* picture(yield* shown({ ...look, records: [{ at: [-0.5, 0] }] }));
            assert.strictEqual(colors.size, 1);
        }),
    );

    test.effect(
        'leaves a trail where a point has been, which fades',
        Effect.fnUntraced(function* () {
            const page = yield* shown({ program: Trail, ramp: clear, rate: 60, params: { at: [{ follows: '--place', from: -0.4, to: 0.4 }, 0], decay: 1, spread: 0 } });
            yield* picture(page);
            const calls = draws();
            page.style.setProperty('--place', '1');
            yield* until(() => calls.length > 2);
            const { alpha } = yield* picture(page);
            assert.isAbove(alpha(262, 128), 200);
            const passed = alpha(160, 128);
            assert.isAbove(passed, 60);
            yield* until(() => calls.length > 12);
            assert.isBelow((yield* picture(page)).alpha(160, 128), passed);
        }),
    );

    test.effect(
        'spreads ripples from a point that moves, and none from one at rest',
        Effect.fnUntraced(function* () {
            const page = yield* shown({ program: Ripples, ramp: [[{ color: 'neutral-text' }, { color: 'canvas' }]], params: { at: [{ follows: '--place', from: -0.1, to: 0.1 }, 0], force: 0.6 } });
            const calls = draws();
            yield* until(() => calls.length > 5);
            assert.strictEqual((yield* picture(page)).colors.size, 1);
            page.style.setProperty('--place', '1');
            const before = calls.length;
            yield* until(() => calls.length > before + 8);
            assert.isAbove((yield* picture(page)).colors.size, 20);
        }),
    );

    test.effect(
        'holds its picture while its page pauses ambient motion, and goes on after',
        Effect.fnUntraced(function* () {
            const page = yield* shown({ ramp: flat, speed: 1 });
            yield* picture(page);
            page.style.setProperty('--motion-ambient', 'paused');
            yield* Effect.sleep('200 millis');
            const calls = draws();
            yield* Effect.sleep('300 millis');
            assert.strictEqual(calls.length, 0);
            page.style.setProperty('--motion-ambient', 'running');
            yield* until(() => calls.length > 2);
        }),
    );

    test.effect(
        'holds its picture while the machine is under critical load',
        Effect.fnUntraced(function* () {
            const reports = yield* Queue.unbounded<(records: readonly { readonly state: string }[]) => void>();
            vi.stubGlobal(
                'PressureObserver',
                class {
                    readonly observe = Function.constant(Promise.resolve());
                    readonly disconnect = Function.constVoid;
                    constructor(report: (records: readonly { readonly state: string }[]) => void) {
                        Queue.offerUnsafe(reports, report);
                    }
                },
            );
            const page = yield* shown({ ramp: flat, speed: 1 }).pipe(Effect.provideService(Pacing.Tiers, { nominal: { rate: 60, scale: 1 }, fair: { rate: 60, scale: 1 }, serious: { rate: 60, scale: 1 }, critical: { rate: 0, scale: 0.5 } }));
            yield* picture(page);
            const report = yield* Queue.take(reports);
            report([{ state: 'critical' }]);
            yield* until(() => page.querySelector('canvas')?.width === 160);
            yield* Effect.sleep('100 millis');
            const calls = draws();
            yield* Effect.sleep('300 millis');
            assert.strictEqual(calls.length, 0);
            report([{ state: 'nominal' }]);
            yield* until(() => calls.length > 2);
        }),
    );

    test.effect(
        'draws nothing far from the viewport, and starts once scrolled near',
        Effect.fnUntraced(function* () {
            const gap = yield* attachElement('div');
            gap.style.blockSize = '6000px';
            const calls = draws();
            const page = yield* shown({ ramp: flat });
            yield* Effect.sleep('300 millis');
            assert.strictEqual(calls.length, 0);
            page.scrollIntoView();
            yield* until(() => calls.length > 0);
        }),
    );
});

it.live(
    'draws every canvas through one context, and opens another once that one is lost',
    Effect.fnUntraced(
        function* () {
            const opened = vi.spyOn(OffscreenCanvas.prototype, 'getContext');
            const contexts = () => Array.dedupe(opened.mock.results.flatMap(({ value }) => (value instanceof WebGL2RenderingContext ? [value] : [])));
            const pages = yield* Effect.forEach([Noise, Blobs], (program) => shown({ program, ramp: flat }));
            yield* Effect.forEach(pages, picture);
            const [first, ...others] = contexts();
            assert.deepStrictEqual(others, []);
            const calls = draws();
            first?.getExtension('WEBGL_lose_context')?.loseContext();
            yield* until(() => contexts().length === 2 && calls.length >= pages.length);
        },
        Effect.provide(RenderingContext.layer),
        Effect.scoped,
    ),
);
