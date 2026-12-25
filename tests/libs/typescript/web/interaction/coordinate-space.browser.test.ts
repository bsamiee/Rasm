import { assert, expect, it, vi } from '@effect/vitest';
import { attachElement } from '@rasm/testing/web/attach-element';
import { CoordinateSpace } from '@rasm/web-interaction/coordinate-space';
import { Array, Effect, Fiber, MutableRef, Number, Schema, Stream } from 'effect';
import { BrowserHost } from 'effect/ui/html';

// --- [TYPES] ---------------------------------------------------------------------------

const within = (minimum: number, maximum: number) => Schema.Finite.check(Schema.isBetween({ minimum, maximum }));

const Transform = Schema.Struct({ turn: within(-180, 180), lean: within(-30, 30), across: Schema.Literals([-1.5, 0.5, 1, 2]), down: Schema.Literals([-1, 0.7, 1, 1.5]), zoom: Schema.Literals([1, 1.1, 1.5, 2]) });

const Layout = Schema.Struct({ outer: Transform, inner: Transform, direction: Schema.Literals(['ltr', 'rtl']), gutter: Schema.Literals(['auto', 'stable both-edges']), border: within(0, 12), width: within(40, 400), isInShadow: Schema.Boolean });

const Gesture = Schema.Struct({ layout: Layout, x: within(-300, 600), y: within(-300, 600), scroll: within(0, 300), scale: Schema.Literals([-1, 0.5, 0.8, 1.25, 2]) });

// --- [FIXTURES] ------------------------------------------------------------------------

const styleOf = ({ turn, lean, across, down, zoom }: typeof Transform.Type) => `rotate:${turn}deg;scale:${across} ${down};transform:skewX(${lean}deg);zoom:${zoom};`;

const rounding = { width: 0.25, scrollbar: 0.5, zoomedBorder: 1 };

const still: typeof Transform.Type = { turn: 0, lean: 0, across: 1, down: 1, zoom: 1 };

const rest = Effect.repeat(
    Effect.callback<void>((resume) => {
        requestAnimationFrame(() => resume(Effect.void));
    }),
    { times: 5 },
);

const draw = Effect.fnUntraced(function* ({ outer, inner, direction, gutter, border, width, isInShadow }: typeof Layout.Type) {
    yield* attachElement('style', { textContent: 'body{margin:0;inline-size:4000px;block-size:4000px}' });
    const plane = yield* attachElement('div');
    plane.style.cssText = 'position:absolute;inset:0 auto auto 0;inline-size:900px;block-size:700px;transform-origin:0 0';
    const root = isInShadow ? plane.attachShadow({ mode: 'closed' }) : plane;
    root.innerHTML = `<style>.box::-webkit-scrollbar{inline-size:15px;block-size:15px}</style>
        <div style="position:absolute;left:300px;top:200px;width:420px;height:300px;direction:${direction};${styleOf(outer)}">
            <div class="box" style="position:absolute;left:31px;top:17px;box-sizing:border-box;width:${width + 2 * border}px;height:${140 + border}px;border:${border}px solid;border-top-width:${border / 2}px;overflow:scroll;scrollbar-gutter:${gutter};${styleOf(inner)}">
                <div style="width:900px;height:900px"></div>
                <i style="position:absolute;width:0;height:0"></i>
            </div>
        </div>`;
    const box = root.querySelector<HTMLElement>('.box') ?? plane;
    const mark = root.querySelector('i') ?? document.createElement('i');
    box.scrollTop = 40;
    return {
        plane,
        box,
        missedBy: (map: DOMMatrixReadOnly, x: number, y: number) => {
            Object.assign(mark.style, { left: `${x + box.scrollLeft}px`, top: `${y + box.scrollTop}px` });
            const { left, top } = mark.getBoundingClientRect();
            const found = map.transformPoint({ x: left, y: top });
            return Math.hypot(found.x - x, found.y - y);
        },
    };
});

const findPlace = Effect.fnUntraced(function* ({ layout, x, y, scroll, scale }: typeof Gesture.Type) {
    const { plane, box, missedBy } = yield* draw(layout);
    const space = new CoordinateSpace(box);
    const border = layout.outer.zoom * layout.inner.zoom === 1 ? 0 : rounding.zoomedBorder;
    const bound = Math.hypot(rounding.width + rounding.scrollbar + border, rounding.width + border);

    assert.isBelow(missedBy(space.fromClient(), x, y), bound);

    scrollTo(scroll, scroll / 2);

    assert.isBelow(missedBy(space.fromClient(), y, x), bound);

    Object.assign(plane.style, { translate: `${scroll}px 21.5px`, scale: `${scale}` });

    assert.isBelow(missedBy(space.fromClient(), x, y), bound);
});

// --- [TESTS] ---------------------------------------------------------------------------

it.effect.prop('finds the place in a box where a child of it would lie under the pointer, also once its plane was panned and zoomed', Gesture.fields, findPlace);

it.effect.each([{ gutter: 'auto' }, { gutter: 'stable both-edges' }] as const)('finds the place beside a left scrollbar, gutter $gutter, whose zoomed border is drawn a pixel narrower than its style says', ({ gutter }) =>
    findPlace({ layout: { outer: { ...still, across: -1.5, zoom: 1.5 }, inner: { ...still, zoom: 1.1 }, direction: 'rtl', gutter, border: 2.9999998807907104, width: 40, isInShadow: false }, x: 0, y: 0, scroll: 0, scale: 2 }),
);

it.effect(
    'asks a box for its shape once however far it moves, and again when it is scaled',
    Effect.fnUntraced(function* () {
        const { plane, box, missedBy } = yield* draw({ outer: { ...still, turn: 12.3, across: 2, down: 1.5 }, inner: { ...still, turn: 20 }, direction: 'ltr', gutter: 'auto', border: 3, width: 200, isInShadow: false });
        const asked = vi.spyOn(box, 'dispatchEvent');
        const space = new CoordinateSpace(box);
        const once = asked.mock.calls.length;
        const furthest = Array.makeBy(200, (step) => {
            scrollTo(step / 3, step / 7);
            Object.assign(plane.style, { translate: `${step * 0.37}px 0`, transform: `translateY(${step * 0.21}px)` });
            return missedBy(space.fromClient(), 90, 60);
        });

        assert.isAbove(once, 0);
        assert.isBelow(Number.ReducerMax.combineAll(furthest), 1);
        assert.lengthOf(asked.mock.calls, once);

        Object.assign(plane.style, { scale: '1.1' });

        assert.isBelow(missedBy(space.fromClient(), 90, 60), 1);
        assert.lengthOf(asked.mock.calls, 2 * once);
        assert.isFalse(asked.mock.calls.some(([event]) => event.bubbles || `on${event.type}` in globalThis));
    }),
);

it.effect.each([
    { change: 'mirrored', on: 'box', style: { scale: '-1 1' } },
    { change: 'turned over in space', on: 'box', style: { transform: 'rotateY(180deg)' } },
    { change: 'leaning as far to the other side', on: 'box', style: { rotate: '-20deg' } },
    { change: 'turned by half with its plane', on: 'plane', style: { rotate: '180deg' } },
    { change: 'led along a path that runs backwards', on: 'plane', style: { offsetPath: 'path("M 900 500 H 0")' } },
    { change: 'laid out at half its width and drawn at twice', on: 'box', style: { width: '103px', scale: '2 1' } },
    { change: 'laid out at half its size and zoomed to twice', on: 'box', style: { width: '103px', height: '71.5px', zoom: '2' } },
    { change: 'given a wider border', on: 'box', style: { borderLeftWidth: '23px' } },
] as const)(
    'finds the place in a box $change, whose rectangle keeps its size',
    Effect.fnUntraced(function* ({ on, style }) {
        const { missedBy, ...drawn } = yield* draw({ outer: still, inner: { ...still, turn: 20 }, direction: 'ltr', gutter: 'auto', border: 3, width: 200, isInShadow: false });
        const space = new CoordinateSpace(drawn.box);
        const { width, height } = drawn.box.getBoundingClientRect();
        Object.assign(drawn[on].style, style);
        const changed = drawn.box.getBoundingClientRect();

        assert.closeTo(changed.width, width, 0.1);
        assert.closeTo(changed.height, height, 0.1);
        assert.isBelow(missedBy(space.fromClient(), 90, 60), 1);
    }),
);

it.effect(
    'finds the place in a box of a frame that had no size when the space was made',
    Effect.fnUntraced(function* () {
        const frame = yield* attachElement('iframe');
        frame.style.cssText = 'width:0;height:0;border:0';
        const page = frame.contentDocument ?? document;
        const box = page.createElement('div');
        box.style.cssText = 'width:100px;height:50px;scale:2';
        page.body.append(box);
        const space = new CoordinateSpace(box);
        Object.assign(frame.style, { width: '600px', height: '400px' });
        const { left, top } = box.getBoundingClientRect();
        const { x, y } = space.fromClient().transformPoint({ x: left + 60, y: top + 30 });

        assert.closeTo(x, 30, 0.1);
        assert.closeTo(y, 15, 0.1);
    }),
);

it.live(
    'tells of a box that moves before the first frame is drawn, and how it lay before',
    Effect.fnUntraced(function* () {
        const { box, missedBy } = yield* draw({ outer: still, inner: still, direction: 'ltr', gutter: 'auto', border: 0, width: 240, isInShadow: false });
        const space = new CoordinateSpace(box);
        const before = space.fromClient();
        const told = yield* space.changes.pipe(Stream.take(2), Stream.runCollect, Effect.provide(BrowserHost.layer()), Effect.forkScoped({ startImmediately: true }));
        scrollTo(60, 90);
        const maps = yield* Fiber.join(told);

        assert.strictEqual(maps[0], before);
        assert.isBelow(missedBy(maps[1] ?? before, 50, 70), 1);
    }),
);

it.live(
    'tells a pointer at rest that its box went elsewhere, by a scroll, a write or a running animation, and nothing while it stands',
    Effect.fnUntraced(function* () {
        const { plane, box, missedBy } = yield* draw({ outer: { ...still, turn: 30 }, inner: still, direction: 'rtl', gutter: 'auto', border: 5, width: 240, isInShadow: true });
        const told = MutableRef.make<readonly DOMMatrixReadOnly[]>([]);
        const count = () => MutableRef.get(told).length;
        const isRight = () => missedBy(MutableRef.get(told).at(-1) ?? new DOMMatrixReadOnly(), 50, 70) < 1;
        yield* new CoordinateSpace(box).changes.pipe(
            Stream.runForEach((map) => Effect.sync(() => MutableRef.update(told, Array.append(map)))),
            Effect.provide(BrowserHost.layer()),
            Effect.forkScoped,
        );
        yield* Effect.promise(() => expect.poll(count).toBe(1));
        yield* rest;

        assert.strictEqual(count(), 1);

        scrollTo(60, 90);
        yield* Effect.promise(() => expect.poll(isRight).toBe(true));

        assert.strictEqual(count(), 2);

        Object.assign(plane.style, { scale: '0.6' });
        yield* Effect.promise(() => expect.poll(isRight).toBe(true));

        assert.strictEqual(count(), 3);

        yield* Effect.promise(() => plane.animate({ translate: ['0 0', '80px 40px'], rotate: ['0deg', '45deg'] }, { duration: 200, fill: 'forwards' }).finished);
        yield* Effect.promise(() => expect.poll(isRight).toBe(true));
        yield* rest;
        const ended = count();
        yield* rest;

        assert.isAbove(ended, 4);
        assert.strictEqual(count(), ended);
    }),
);
