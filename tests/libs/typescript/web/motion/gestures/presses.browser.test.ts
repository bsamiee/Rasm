import '@rasm/web-motion/styles/motion.css';
import { assert, expect, it } from '@effect/vitest';
import { animationsOf } from '@rasm/testing/web/animations-of';
import { attachElement } from '@rasm/testing/web/attach-element';
import { openCase } from '@rasm/testing/web/open-case';
import { Presses } from '@rasm/web-motion/gestures/presses';
import { MotionScheme } from '@rasm/web-motion/scheme';
import { Array, Effect, Number, Schema, Stream, Struct } from 'effect';
import { TestClock } from 'effect/testing';
import { HtmlMount } from 'effect/ui/html';
import { page } from 'vitest/browser';
import { PressesCases } from '#/gestures/presses.cases';

// --- [VALUES] --------------------------------------------------------------------------

const HOURS = 36_000_000;

// --- [TYPES] ---------------------------------------------------------------------------

const Act = Schema.Struct({ type: Schema.Literals(['pointerdown', 'pointerdown', 'pointerup', 'pointercancel', 'contextmenu', 'blur']), pointerId: Schema.Int.check(Schema.isBetween({ minimum: 1, maximum: 3 })) });

// --- [FIXTURES] ------------------------------------------------------------------------

const expectEventually = (read: () => unknown, value: unknown) => Effect.promise(() => expect.poll(read, { timeout: 5000 }).toStrictEqual(value));

const numbers = (element: Element, name: string) => getComputedStyle(element).getPropertyValue(name).trim().split(' ').map(globalThis.Number);

const listed = (element: Element) =>
    Array.chunksOf(numbers(element, '--presses'), 5)
        .filter((press) => press.length === 5)
        .map(([x, y = 0, began = 0, ended = 0, strength = 0]) => ({ at: [Number.round(x, 2), Number.round(y, 2)], began, ended, strength }));

const open = Effect.fnUntraced(function* (state: (typeof PressesCases)[keyof typeof PressesCases]) {
    yield* TestClock.adjust('0 millis');
    yield* attachElement('style', { textContent: MotionScheme.default.toCss() });
    const opened = yield* openCase(state);
    yield* Effect.addFinalizer(() => opened.pointer({ keys: '[/MouseLeft]' }));
    const drawings = { pad: page.getByRole('group', { name: 'Pad' }), backdrop: page.getByRole('img', { name: 'Backdrop' }), save: page.getByRole('button', { name: 'Save' }) };
    const places = (name: keyof typeof drawings) => listed(drawings[name].element()).map(({ at, ended }) => [...at, ended < 0 ? 'held' : 'ended']);
    return { ...opened, at: opened.coordsIn(drawings.pad), pad: drawings.pad.element(), places, depths: () => Object.values(drawings).map((drawing) => numbers(drawing.element(), '--press-depth')[0]) };
});

// --- [TESTS] ---------------------------------------------------------------------------

it.effect(
    'gives a press to the control it lands on alone, and one beside every control to the area and to a drawing its content covers',
    Effect.fnUntraced(function* () {
        const { at, depths, places, pointer } = yield* open(PressesCases.lasting);
        yield* pointer({ ...at(100, 50), keys: '[MouseLeft>]' }, at(350, 175));
        yield* expectEventually(depths, [1, 1, 0]);

        expect([places('pad'), places('backdrop'), places('save')]).toStrictEqual([[[-0.5, -0.5, 'held']], [[-2, -0.5, 'held']], []]);

        yield* pointer({ keys: '[/MouseLeft]' }, { ...at(375, 175), keys: '[MouseLeft>]' });
        yield* expectEventually(depths, [0, 0, 1]);

        expect([places('pad'), places('backdrop'), places('save')]).toStrictEqual([[[-0.5, -0.5, 'ended']], [[-2, -0.5, 'ended']], [[0.5, 0, 'held']]]);
    }),
);

it.effect(
    'counts a control run by its key at its center, and a click a label hands on to its field once',
    Effect.fnUntraced(function* () {
        const { keyboard, places, pointer, coordsIn } = yield* open(PressesCases.everywhere);
        yield* pointer({ ...coordsIn(page.getByText('Loud'))(40, 10), keys: '[MouseLeft]' });
        yield* expectEventually(() => places('pad').length, 1);
        yield* keyboard('{Tab}{Enter}');
        yield* expectEventually(() => places('save'), [[0, 0, 'ended']]);

        expect(places('pad').slice(1)).toStrictEqual([[0.75, 0.75, 'ended']]);
    }),
);

it.effect.prop(
    'holds every finger still down and the last ones lifted, to the millisecond on a page open for hours',
    { acts: Schema.Array(Act).check(Schema.isMaxLength(16)) },
    Effect.fnUntraced(function* ({ acts }) {
        const { pad } = yield* open(PressesCases.few);
        yield* expectEventually(() => pad.style.getPropertyValue('--presses'), '0');
        const { left, top } = pad.getBoundingClientRect();
        ['pointerup', 'pointercancel'].forEach((type) => pad.addEventListener(type, (event) => event.stopPropagation()));
        const at = (index: number) => HOURS + index * 100 + 1;
        acts.forEach(({ type, pointerId }, index) => {
            const [target, event] = type === 'blur' ? [globalThis, new FocusEvent(type)] : [pad, new PointerEvent(type, { bubbles: true, clientX: left + 10, clientY: top + 10, pointerId })];
            target.dispatchEvent(Object.defineProperty(event, 'timeStamp', { value: at(index) }));
        });
        const known = acts.flatMap(({ type, pointerId }, index) => {
            const end = acts.findIndex((act, later) => later > index && (act.type === 'blur' || act.pointerId === pointerId));
            return type === 'pointerdown' ? [{ began: at(index) / 1000, ended: end === -1 ? -1 : at(end) / 1000 }] : [];
        });
        const lifted = known.filter(({ ended }) => ended > 0).toSorted((one, other) => one.ended - other.ended);

        assert.deepStrictEqual(listed(pad).map(Struct.pick(['began', 'ended'])), [...lifted, ...known.filter(({ ended }) => ended < 0)].slice(-3));
    }),
    { arbitrary: { runs: 40 } },
);

it.effect(
    'forgets a press once its lifetime has passed since it was let go',
    Effect.fnUntraced(function* () {
        const { at, places, pointer } = yield* open(PressesCases.brief);
        yield* pointer({ ...at(100, 50), keys: '[MouseLeft>]' });
        yield* TestClock.adjust('1 second');
        yield* pointer({ keys: '[/MouseLeft]' });
        yield* expectEventually(() => places('pad'), [[-0.5, -0.5, 'ended']]);
        yield* TestClock.adjust('199 millis');

        expect(places('pad')).toHaveLength(1);

        yield* TestClock.adjust('1 millis');

        expect(places('pad')).toStrictEqual([]);
    }),
);

it.effect(
    'sheds a press each time a pointer has gone its spacing, however few events report the way, and keeps the one still held',
    Effect.fnUntraced(function* () {
        const { at, pad, places, pointer } = yield* open(PressesCases.trail);
        const shed = [-0.7, -0.45, -0.2, 0.05, 0.3].map((x) => [x, 0, 'ended']);
        yield* pointer(at(10, 100), at(270, 100));
        yield* expectEventually(() => places('pad'), shed);
        yield* pointer(...Array.makeBy(20, (step) => at(270 + (step % 2) * 4, 100)));

        expect(places('pad')).toStrictEqual(shed);

        yield* pointer(at(270, 400), at(10, 100), ...Array.makeBy(26, (step) => at(20 + step * 10, 100)));
        yield* expectEventually(() => places('pad'), [...shed, ...shed].slice(-7));
        yield* pointer({ ...at(270, 100), keys: '[MouseLeft>]' }, at(10, 100), at(390, 100));

        expect(listed(pad).map(({ ended, strength }) => [ended < 0, strength])).toStrictEqual([...Array.replicate([false, 0.3], 6), [true, 1]]);
    }),
);

it.effect(
    'presses by itself at its own beat for as long as it is on screen',
    Effect.fnUntraced(function* () {
        const { container, pad, places } = yield* open(PressesCases.pulse);
        yield* expectEventually(() => listed(pad).map(({ at, strength }) => [...at, strength]), [[0, -1, 0.5]]);
        yield* TestClock.adjust('1999 millis');

        expect(places('pad')).toHaveLength(1);

        yield* TestClock.adjust('1 millis');

        expect(places('pad')).toHaveLength(2);

        container.style.translate = '0 5000px';
        yield* HtmlMount.onScreen(pad, {}).pipe(
            Stream.filter((seen) => !seen),
            Stream.runHead,
        );
        yield* TestClock.adjust('10 seconds');

        expect(places('pad')).toHaveLength(2);
    }),
);

it.effect(
    'presses at places and times of chance where none is given',
    Effect.fnUntraced(function* () {
        const { pad, places } = yield* open(PressesCases.chance);
        yield* expectEventually(() => places('pad').length, 1);
        yield* TestClock.adjust('1599 millis');

        expect(places('pad')).toHaveLength(1);

        yield* TestClock.adjust('9 seconds');
        const found = listed(pad).flatMap(({ at }) => at);

        expect(new Set(found).size).toBeGreaterThan(4);
        expect(found.every((share) => Math.abs(share) <= 1)).toBe(true);
    }),
);

it.effect(
    'runs one number from each press for a drawing in CSS',
    Effect.fnUntraced(function* () {
        const { at, pad, pointer } = yield* open(PressesCases.progress);
        const read = () => ['x', 'y', 'progress'].map((name) => numbers(pad, `--press-${name}`)[0]);

        expect(read()).toStrictEqual([0, 0, 1]);

        yield* pointer({ ...at(100, 50), keys: '[MouseLeft]' }, { ...at(300, 50), keys: '[MouseLeft]' });
        yield* expectEventually(() => read()[0], 0.5);
        yield* animationsOf(pad).seek({ progress: 0.25 });

        expect(read()).toStrictEqual([0.5, -0.5, 0.25]);

        yield* animationsOf(pad).finish;

        expect(read()).toStrictEqual([0.5, -0.5, 1]);
    }),
);

it.effect.each([
    { state: 'reduced' as const, pressed: [] },
    { state: 'paused' as const, pressed: [[-0.5, -0.5, 'held']] },
])(
    'records $pressed of hand, way and clock where motion is $state',
    Effect.fnUntraced(function* ({ state, pressed }) {
        const { at, places, pointer } = yield* open(PressesCases[state]);
        yield* TestClock.adjust('10 seconds');
        yield* pointer(at(300, 50), { ...at(100, 50), keys: '[MouseLeft>]' });
        yield* expectEventually(() => places('pad'), pressed);
    }),
);

it.effect(
    'leaves an element as it was once its drawing is gone, a press still held included',
    Effect.fnUntraced(function* () {
        yield* attachElement('style', { textContent: MotionScheme.default.toCss() });
        const node = yield* attachElement('div', { textContent: 'Drawing' });
        const bare = node.outerHTML;
        yield* Effect.scoped(
            Effect.gen(function* () {
                yield* Effect.forkScoped(Stream.runDrain(Presses.stream(node, {})), { startImmediately: true });
                node.dispatchEvent(new PointerEvent('pointerdown', { bubbles: true, button: 0, pointerId: 1 }));
                yield* expectEventually(() => listed(node).length, 1);
            }),
        );

        expect(node.outerHTML.replace(' style=""', '')).toBe(bare);
    }),
);
