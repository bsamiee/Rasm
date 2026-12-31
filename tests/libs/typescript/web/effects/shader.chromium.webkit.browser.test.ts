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
import { Truchet } from '@rasm/web-effects/programs/truchet';
import { RenderingContext } from '@rasm/web-effects/rendering-context';
import { Shader } from '@rasm/web-effects/shader';
import { Array, Effect, Formatter, Function, Layer, Logger, Option, Queue, Record, Schedule } from 'effect';
import { BrowserHost } from 'effect/ui/html';
import { ShaderCases } from '#/shader.cases';

// --- [FIXTURES] ------------------------------------------------------------------------

const COLORS = ':root { --color-accent-fill: rgb(255 0 0); --color-accent-tint: rgb(255 200 200); --color-success-fill: rgb(0 255 0); --color-neutral-text: rgb(0 0 0); --color-canvas: rgb(255 255 255); }';

const fallback = [Paint.Solid({ color: 'success-fill' })] as const;

const clear = [[{ color: 'accent-fill', alpha: 0 }, { color: 'accent-fill' }]] as const;
const flat = [[{ color: 'accent-fill' }]] as const;
const gray = [[{ color: 'neutral-text' }, { color: 'canvas' }]] as const;

const corner = [0.25, 0.25] as const;

const unlimitedRates = Layer.succeed(Pacing.Tiers)(Record.map({ nominal: 0, fair: 0, serious: 0, critical: 0 }, () => ({ rate: Number.POSITIVE_INFINITY, scale: 1 })));

const split = (left: string, right: string) => `data:image/svg+xml,${encodeURIComponent(`<svg xmlns='http://www.w3.org/2000/svg' width='320' height='256'><rect width='160' height='256' fill='${left}'/><rect x='160' width='160' height='256' fill='${right}'/></svg>`)}`;

const until = (test: () => boolean) => Effect.sync(test).pipe(Effect.repeat({ until: Boolean, schedule: Schedule.spaced('16 millis') }), Effect.timeout('10 seconds'), Effect.orDie);

const shown = Effect.fnUntraced(function* (look: Omit<Parameters<typeof Shader.make>[0], 'program' | 'fallback'> & { readonly program?: Parameters<typeof Shader.make>[0]['program'] }, pictures: readonly string[] = [], css = '') {
    yield* attachElement('style', { textContent: `${COLORS}${css}` });
    const page = yield* attachElement('main');
    page.style.inlineSize = '320px';
    yield* BrowserHost.mountEffect(ShaderCases.drift.component, { pictures, look: Shader.make({ program: Noise, fallback, speed: 0, ...look }) }, page, { head: false, key: `${document.querySelectorAll('main').length}` });
    return page;
});

const picture = Effect.fnUntraced(function* (page: Element) {
    const canvas = yield* Effect.fromNullishOr(page.querySelector('canvas'));
    yield* until(() => 'drawn' in canvas.dataset);
    const painter = yield* Effect.fromNullishOr(canvas.getContext('2d'));
    const { data } = painter.getImageData(0, 0, canvas.width, canvas.height, { colorSpace: 'srgb' });
    const pixels = Array.chunksOf(data, 4);
    const at = (x: number, y: number) => pixels[y * canvas.width + x] ?? [];
    const lit = pixels.map(([red], index) => ({ red, x: index % canvas.width, y: Math.floor(index / canvas.width) }));
    const peak = lit.reduce((most, pixel) => (pixel.red > most.red ? pixel : most));
    return { at, alpha: (x: number, y: number) => at(x, y)[3] ?? 0, coverage: pixels.reduce((sum, pixel) => sum + (pixel[3] ?? 0), 0) / (255 * pixels.length), colors: new Set(pixels.map((pixel) => pixel.join(' '))), lit, peak };
}, Effect.orDie);

const frozen = Effect.acquireRelease(
    Effect.sync(() => vi.useFakeTimers({ toFake: ['requestAnimationFrame', 'cancelAnimationFrame'] })),
    (timers) => Effect.sync(() => timers.useRealTimers()),
);

const draws = () => vi.spyOn(CanvasRenderingContext2D.prototype, 'drawImage').mock.calls;

const rests = Effect.suspend(() => {
    const calls = draws();
    const quiet = Effect.suspend(() => {
        const before = calls.length;
        return Effect.map(Effect.sleep('300 millis'), () => calls.length === before);
    });
    return quiet.pipe(Effect.repeat({ until: Boolean }), Effect.timeout('10 seconds'), Effect.orDie, Effect.as(calls));
});

const settled = (page: Element) => Effect.andThen(picture(page), rests);

// --- [TESTS] ---------------------------------------------------------------------------

layer(Layer.merge(RenderingContext.layer, unlimitedRates), { excludeTestServices: true })((test) => {
    // --- [RENDERING]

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
            const calls = yield* settled(page);
            const before = calls.length;
            assert.deepStrictEqual((yield* picture(page)).at(20, 20), [255, 0, 0, 255]);
            page.style.setProperty('--color-accent-fill', 'rgb(0 0 255)');
            yield* until(() => calls.length > before);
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
            const { alpha } = yield* picture(yield* shown({ program: Lattice, ramp: clear, params: { tiles: 1, size: 1 }, domain: { tilt: [68, 0] }, toneMap: { gain: 4, knee: 1 } }));
            assert.deepStrictEqual([alpha(160, 10), alpha(160, 250)], [0, 255]);
        }),
    );

    test.effect.each([{ levels: 2 }, { levels: 4 }])(
        'reduces a field to $levels shades through an ordered screen',
        Effect.fnUntraced(function* ({ levels }) {
            const { colors } = yield* picture(yield* shown({ ramp: gray, params: { contrast: 4 }, toneMap: { screen: 'ordered', levels } }));
            assert.strictEqual(colors.size, levels);
        }),
    );

    // --- [PROGRAMS]

    test.effect.each([
        { fit: 'cover', place: '0% 50%', left: [255, 0, 0, 255], right: [255, 0, 0, 255] },
        { fit: 'cover', place: '100% 50%', left: [0, 0, 255, 255], right: [0, 0, 255, 255] },
        { fit: 'fill', place: '50% 50%', left: [255, 0, 0, 255], right: [0, 0, 255, 255] },
        { fit: 'none', place: '200px 0px', left: [0, 0, 0, 0], right: [255, 0, 0, 255] },
        { fit: 'none', place: 'right 200px top 0px', left: [0, 0, 255, 255], right: [0, 0, 0, 0] },
    ])(
        'places a picture as $fit at $place, as the page places its image',
        Effect.fnUntraced(function* ({ fit, place, left, right }) {
            const wide = `data:image/svg+xml,${encodeURIComponent("<svg xmlns='http://www.w3.org/2000/svg' width='1280' height='256'><rect width='640' height='256' fill='#f00'/><rect x='640' width='640' height='256' fill='#00f'/></svg>")}`;
            const { at } = yield* picture(yield* shown({ program: Picture }, [wide], `canvas + * > img { object-fit: ${fit}; object-position: ${place} }`));
            assert.deepStrictEqual([at(20, 128), at(300, 128)], [left, right]);
        }),
    );

    test.effect(
        'shrinks a picture by the light in it',
        Effect.fnUntraced(function* () {
            const canvas = new OffscreenCanvas(1280, 1024);
            const painter = yield* Effect.fromNullishOr(canvas.getContext('2d'));
            const board = painter.createImageData(1280, 1024);
            board.data.set(Array.makeBy(1280 * 1024 * 4, (byte) => (byte % 4 === 3 || (Math.floor(byte / 4) + Math.floor(byte / 5120)) % 2 === 0 ? 255 : 0)));
            painter.putImageData(board, 0, 0);
            const address = URL.createObjectURL(yield* Effect.promise(() => canvas.convertToBlob()));
            const { at } = yield* picture(yield* shown({ program: Picture }, [address]));
            assert.closeTo(at(160, 128)[0] ?? 0, 188, 3);
        }),
    );

    test.effect.each([
        { state: 'is broken', program: Picture, pictures: ['data:image/png;base64,AAAA'] },
        { state: 'of a pair is absent', program: Dissolve, pictures: [split('#f00', '#f00')] },
    ])(
        'keeps its fallback while a picture $state, and draws once every one is there',
        Effect.fnUntraced(function* ({ program, pictures }) {
            const page = yield* shown({ program }, pictures);
            yield* Effect.sleep('300 millis');
            const canvas = yield* Effect.fromNullishOr(page.querySelector('canvas'));
            assert.notProperty(canvas.dataset, 'drawn');
            assert.include(getComputedStyle(canvas).backgroundImage, 'rgb(0, 255, 0)');
            canvas.nextElementSibling?.replaceChildren(...Array.makeBy(2, () => Object.assign(new Image(), { src: split('#f00', '#f00') })));
            assert.deepStrictEqual((yield* picture(page)).at(20, 20), [255, 0, 0, 255]);
        }),
    );

    test.effect(
        'plays a film it draws, and holds it while ambient motion rests',
        Effect.fnUntraced(function* () {
            const page = yield* shown({ program: Picture }, [split('#0f0', '#0f0')]);
            const video = Object.assign(document.createElement('video'), { autoplay: true, loop: true, muted: true, src: new URL('./two-colors.webm', import.meta.url).href });
            page.querySelector('img')?.replaceWith(video);
            const shows = (channel: number) => picture(page).pipe(Effect.repeat({ until: ({ at }) => (at(160, 128)[channel] ?? 0) > 128 && (at(160, 128)[1] ?? 0) < 128, schedule: Schedule.spaced('16 millis') }), Effect.timeout('10 seconds'));
            yield* Effect.andThen(shows(0), shows(2));
            page.style.setProperty('--motion-ambient', 'paused');
            yield* until(() => video.paused);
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
            const page = yield* shown({ program: Contours, ramp: clear, params: { spacing: 0.25, width: 0.02, reach: 8 }, toneMap: { gain: 2 } }, [split('black', 'none')]);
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
            const look = { program: ColorPoints, ramp: [[{ color: 'accent-fill' }, { color: 'success-fill' }]], params: { falloff: 40 } } as const;
            const { at } = yield* picture(yield* shown({ ...look, records: [{ position: [0.1, 0.5] }, { position: [0.9, 0.5] }] }));
            assert.deepStrictEqual(
                [at(4, 60), at(315, 60)],
                [
                    [255, 0, 0, 255],
                    [0, 255, 0, 255],
                ],
            );
            const { colors } = yield* picture(yield* shown({ ...look, records: [{ position: [0.1, 0.5] }] }));
            assert.strictEqual(colors.size, 1);
        }),
    );

    test.effect(
        'carries the beads of a tangled line on from tile to tile',
        Effect.fnUntraced(function* () {
            const { at } = yield* picture(yield* shown({ program: Truchet, ramp: gray, start: 0.25, params: { width: 0.4, flow: 1, contrast: 1 }, domain: { pitch: 64, scale: 1 }, toneMap: { knee: 1 } }));
            const lit = (x: number, y: number) => Math.sign((at(x, y)[0] ?? 0) - 128);
            const crossings = [96, 160, 224].flatMap((x) => [32, 96, 160, 224].map((y) => lit(x - 8, y) * lit(x + 7, y)));
            assert.deepStrictEqual(crossings, crossings.map(Function.constant(-1)));
        }),
    );

    test.effect(
        'glows in the color of what glows',
        Effect.fnUntraced(function* () {
            const rows = [
                [{ color: 'accent-fill', alpha: 0 }, { color: 'accent-fill' }],
                [{ color: 'success-fill', alpha: 0 }, { color: 'success-fill' }],
            ] as const;
            const { at, alpha } = yield* picture(yield* shown({ program: Lattice, ramp: rows, params: { dots: 1, tiles: 0, size: 0.1 }, domain: { pitch: 640, scale: 1, center: [-0.5, -0.5] }, toneMap: { halo: 4, knee: 1 } }));
            const [around, inside] = [at(160, 135), at(160, 192)].map(([red = 0, green = 0]) => green / (red + green));
            assert.isAbove(alpha(160, 135), 10);
            assert.closeTo(around ?? 0, inside ?? 1, 0.08);
        }),
    );

    test.effect.each([{ sides: 3 }, { sides: 4 }, { sides: 6 }] as const)(
        'covers as much with lines of a lattice of $sides sides too fine to see as with coarse ones',
        Effect.fnUntraced(function* ({ sides }) {
            const lined = (pitch: number) => Effect.flatMap(shown({ program: Lattice, ramp: clear, params: { sides, tiles: 0, lines: 0.08 }, domain: { pitch, scale: 1 }, toneMap: { knee: 1 } }), picture);
            const [coarse, fine] = yield* Effect.all([lined(40), lined(0.7)]);
            assert.closeTo(fine.coverage, coarse.coverage, 0.04);
            assert.isBelow(fine.colors.size, 6);
        }),
    );

    // --- [INTERACTION]

    test.effect(
        'lights what lies under a fixed point of a wide box',
        Effect.fnUntraced(function* () {
            const { peak } = yield* picture(yield* shown({ ramp: gray, params: { contrast: 0, bias: -0.3 }, influence: { position: corner, presence: 1, radius: 0.2, light: 2, life: 0.4 } }));
            assert.closeTo(peak.x, 80, 4);
            assert.closeTo(peak.y, 64, 4);
        }),
    );

    test.effect(
        'leaves a light where a point has been, which fades until nothing moves',
        Effect.fnUntraced(function* () {
            const page = yield* shown({ ramp: gray, params: { contrast: 0, bias: -0.4 }, influence: { position: [{ follows: '--place', from: 0.1, to: 0.9 }, 0.5], presence: 1, radius: 0.1, light: 6, life: 0.15 } });
            const { at: before } = yield* picture(page);
            const dark = before(160, 128)[0] ?? 0;
            page.style.setProperty('--place', '1');
            yield* picture(page).pipe(Effect.repeat({ until: ({ at }) => (at(160, 128)[0] ?? 0) > dark + 30, schedule: Schedule.spaced('8 millis') }), Effect.timeout('10 seconds'));
            yield* picture(page).pipe(Effect.repeat({ until: ({ at }) => (at(160, 128)[0] ?? 0) <= dark + 1, schedule: Schedule.spaced('16 millis') }), Effect.timeout('10 seconds'));
            assert.closeTo((yield* picture(page)).peak.x, 288, 4);
            yield* rests;
        }),
    );

    test.effect(
        'answers a press where it falls',
        Effect.fnUntraced(function* () {
            yield* attachElement('style', { textContent: ':root { --motion-travel: 1; }' });
            const page = yield* shown({ ramp: gray, params: { contrast: 0, bias: -0.3 }, influence: { presence: 0, ringLight: 3, ringSpeed: 0.05, ringWidth: 0.05, ringLife: 2 } });
            yield* picture(page);
            const calls = draws();
            const { left, top } = page.getBoundingClientRect();
            page.querySelector('section')?.dispatchEvent(new PointerEvent('pointerdown', { bubbles: true, pointerId: 1, isPrimary: true, button: 0, clientX: left + 240, clientY: top + 192 }));
            yield* until(() => calls.length > 6);
            const { peak } = yield* picture(page);
            assert.isAtMost(Math.hypot(peak.x - 240, peak.y - 192), 40);
        }),
    );

    test.effect(
        'spreads ripples from a point that moves, equally far at any rate of frames, and none from one at rest',
        Effect.fnUntraced(function* () {
            const timers = yield* frozen;
            const reached = yield* Effect.forEach(
                [{ rate: 60 }, { rate: 20 }, { program: { ...Ripples, passes: Ripples.passes.map((pass) => ({ ...pass, rate: 30 })) } }],
                Effect.fnUntraced(function* (look) {
                    const page = yield* shown({ program: Ripples, ...look, ramp: gray, params: { position: [{ follows: '--place', from: 0.4, to: 0.6 }, 0.5], force: 0.6 } });
                    const spread = Effect.map(picture(page), ({ lit }) => lit.filter(({ y, red }) => y === 128 && Math.abs(red - (lit[0]?.red ?? 0)) > 6).reduce((most, { x }) => Math.max(most, x), 0));
                    yield* Effect.repeat(
                        Effect.andThen(
                            Effect.sync(() => timers.advanceTimersToNextFrame()),
                            Effect.sleep('4 millis'),
                        ),
                        { times: 12 },
                    );
                    assert.strictEqual(yield* spread, 0);
                    page.style.setProperty('--place', '1');
                    const next = Effect.andThen(
                        until(() => timers.getTimerCount() > 0),
                        Effect.sync(() => timers.advanceTimersToNextFrame()),
                    );
                    yield* Effect.repeat(next, { times: 36 });
                    yield* until(() => timers.getTimerCount() > 0);
                    return yield* spread;
                }, Effect.scoped),
            );
            const [often = 0, seldom = 0, stepped = 0] = reached;
            assert.isAbove(often, 210);
            assert.closeTo(often, seldom, 12);
            assert.isAbove(stepped, 192);
        }),
    );

    // --- [PACING]

    test.effect(
        'draws a still picture once, and again only once something it reads has changed',
        Effect.fnUntraced(function* () {
            const page = yield* shown({ speed: 1, ramp: clear, params: { evolution: 0, drift: [0, 0], bias: { follows: '--place', from: 0, to: 0.5 } } });
            const passes = vi.spyOn(WebGL2RenderingContext.prototype, 'drawArrays').mock.calls;
            const calls = yield* settled(page);
            const once = calls.length;
            const drawn = passes.length;
            page.style.setProperty('--motion-ambient', 'running');
            yield* rests;
            assert.deepStrictEqual([calls.length, passes.length], [once, drawn]);
            page.style.setProperty('--place', '1');
            yield* until(() => calls.length > once);
            yield* rests;
            assert.isBelow(calls.length, once + 4);
        }),
    );

    test.effect(
        'holds its picture while its page pauses ambient motion, and goes on after',
        Effect.fnUntraced(function* () {
            const page = yield* shown({ ramp: flat, speed: 1 });
            yield* picture(page);
            page.style.setProperty('--motion-ambient', 'paused');
            const calls = yield* rests;
            const held = calls.length;
            page.style.setProperty('--motion-ambient', 'running');
            yield* until(() => calls.length > held + 2);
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
            const calls = yield* rests;
            const held = calls.length;
            report([{ state: 'nominal' }]);
            yield* until(() => calls.length > held + 2);
        }),
    );

    test.effect(
        'gives up pixels while the machine is late, and takes them back',
        Effect.fnUntraced(function* () {
            vi.stubGlobal('PressureObserver', undefined);
            const { drawImage } = CanvasRenderingContext2D.prototype;
            vi.spyOn(CanvasRenderingContext2D.prototype, 'drawImage').mockImplementation(function draw(this: CanvasRenderingContext2D, ...image: Parameters<typeof drawImage>) {
                const free = performance.now() + (this.canvas.width > 160 ? 60 : 0);
                Array.unfold(performance.now(), (now) => (now < free ? Option.some([now, performance.now()]) : Option.none()));
                Reflect.apply(drawImage, this, image);
            });
            const page = yield* shown({ speed: 1, params: { octaves: 1 } }).pipe(Effect.provideService(Pacing.Tiers, { nominal: { rate: 60, scale: 1 }, fair: { rate: 1, scale: 0.5 }, serious: { rate: 1, scale: 0.5 }, critical: { rate: 1, scale: 0.5 } }));
            const canvas = yield* Effect.fromNullishOr(page.querySelector('canvas'));
            yield* Effect.forEach([320, 160, 320], (width) => until(() => canvas.width === width), { discard: true });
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

    // --- [RESILIENCE]

    test.effect(
        'keeps the page and says why once the machine refuses one shader, and draws the others',
        Effect.fnUntraced(function* () {
            const logged = yield* Queue.unbounded<unknown>();
            const [pass] = Noise.passes;
            const broken = { ...Noise, passes: Array.fromNullishOr(pass).map((held) => ({ ...held, fragment: `#version 300 es\nrefused();` })) };
            const page = yield* shown({ program: broken }).pipe(Effect.provide(Logger.layer([Logger.make(({ message }) => Queue.offerUnsafe(logged, message))])));
            const other = yield* shown({ ramp: flat });
            assert.include(Formatter.format(yield* Queue.take(logged)), 'refused');
            assert.deepStrictEqual((yield* picture(other)).at(20, 20), [255, 0, 0, 255]);
            assert.strictEqual(page.querySelector('a')?.textContent, 'Harbour Library');
            assert.notProperty(page.querySelector('canvas')?.dataset, 'drawn');
        }),
    );

    test.effect(
        'fills a box longer than the machine can draw',
        Effect.fnUntraced(function* () {
            const page = yield* shown({ ramp: flat, maxPixelRatio: 1 }, [], 'section { block-size: 40000px !important }');
            const canvas = yield* Effect.fromNullishOr(page.querySelector('canvas'));
            yield* until(() => 'drawn' in canvas.dataset);
            const painter = yield* Effect.fromNullishOr(canvas.getContext('2d'));
            assert.deepStrictEqual([...painter.getImageData(canvas.width - 1, canvas.height - 1, 1, 1, { colorSpace: 'srgb' }).data], [255, 0, 0, 255]);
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
