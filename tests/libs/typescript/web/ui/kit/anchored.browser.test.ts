import { assert, expect, it, vi } from '@effect/vitest';
import { animationsOf } from '@rasm/testing/web/animations-of';
import { attachElement } from '@rasm/testing/web/attach-element';
import { nextFrame } from '@rasm/testing/web/next-frame';
import { openCase } from '@rasm/testing/web/open-case';
import { type Duration, Effect } from 'effect';
import { TestClock } from 'effect/testing';
import { page } from 'vitest/browser';
import { AnchoredCases } from '#/kit/anchored.cases';

// --- [VALUES] --------------------------------------------------------------------------

const SIZES = `
    .positioner { width: var(--positioner-width); height: var(--positioner-height); transition: linear var(--pace, 0s); transition-property: left, right, top, bottom }
    .popup { width: var(--popup-width, auto); height: var(--popup-height, auto); transition: linear var(--pace, 0s); transition-property: width, height }
`;

// --- [FIXTURES] ------------------------------------------------------------------------

const advanceClock = (time: Duration.Input) => Effect.all([nextFrame, TestClock.adjust(time), nextFrame], { discard: true });
const button = (name: string) => page.getByRole('button', { name, exact: true });
const toPoint = (x: number, y: number) => ({ coords: { x, y } });

const open = Effect.fnUntraced(function* (state: keyof typeof AnchoredCases, style?: string) {
    const openedCase = yield* openCase(AnchoredCases[state]);
    yield* attachElement('style', { textContent: style ?? '' });
    yield* openedCase.pointer(toPoint(700, 20));
    const popup = () => openedCase.container.querySelector<HTMLElement>('.popup');
    const has = (name: string) => popup()?.hasAttribute(name) ?? false;
    const expectSettled = <Value>(read: () => Value, value: Value) => Effect.promise(() => expect.poll(read).toStrictEqual(value));
    const edges = () => {
        const { left, top, bottom } = popup()?.getBoundingClientRect() ?? new DOMRect();
        return { left: Math.round(left), top: Math.round(top), bottom: Math.round(bottom) };
    };
    return { ...openedCase, popup, has, expectSettled, edges, shows: (name: string) => expectSettled(() => has(name), true) };
});

// --- [TESTS] ---------------------------------------------------------------------------

it.effect(
    'keeps a popover opened by hover for a pointer that leaves its button sideways on a straight way to it',
    Effect.fnUntraced(function* () {
        const { pointer, shows, expectSettled, popup, pressButton } = yield* open('hoverPopover');
        yield* pointer(toPoint(370, 217));
        yield* advanceClock('5 seconds');
        yield* shows('data-open');
        yield* pointer(toPoint(385, 224), toPoint(394, 228), toPoint(440, 250));
        yield* advanceClock(0);
        yield* shows('data-open');
        yield* pressButton('Load drawing');
        yield* expectSettled(() => popup()?.textContent.includes('Drawing A-102'), true);
    }),
);

it.effect.each(['wideTooltip', 'wideHoverPopover'] as const)('opens nothing for a pointer on its way across a button, and opens once it rests there (%s)', (state) =>
    Effect.gen(function* () {
        const { pointer, shows, has } = yield* open(state);
        yield* Effect.forEach([320, 420, 520, 620, 720], (x) => Effect.andThen(pointer(toPoint(x, 215)), advanceClock('3 seconds')), { discard: true });
        assert.isFalse(has('data-open'));
        yield* advanceClock('2 seconds');
        yield* shows('data-open');
    }),
);

it.effect.each(['tooltip', 'card', 'hoverPopover'] as const)('opens a popup that still fades at once for a pointer that comes back (%s)', (state) =>
    Effect.gen(function* () {
        const { pointer, shows } = yield* open(state, '.popup { transition: opacity 60s } .popup[data-ending-style] { opacity: 0 }');
        yield* pointer(toPoint(340, 215));
        yield* advanceClock('5 seconds');
        yield* shows('data-open');
        yield* pointer(toPoint(700, 20));
        yield* advanceClock('1 second');
        yield* shows('data-ending-style');
        yield* pointer(toPoint(350, 220));
        yield* shows('data-open');
    }),
);

it.effect(
    'closes a tooltip whose button has left the page',
    Effect.fnUntraced(function* () {
        const { pointer, keyboard, shows, has, expectSettled } = yield* open('tooltip');
        yield* pointer(toPoint(340, 215));
        yield* advanceClock('5 seconds');
        yield* shows('data-open');
        button('Remove row').element().focus();
        yield* keyboard('{Enter}');
        yield* expectSettled(() => has('data-open'), false);
    }),
);

it.effect(
    'fades a tooltip out before it goes',
    Effect.fnUntraced(function* () {
        const { container, keyboard, shows, popup, expectSettled } = yield* open('tooltip', '.popup { transition: opacity 60s } .popup[data-ending-style] { opacity: 0 }');
        yield* keyboard('{Tab}');
        yield* shows('data-open');
        yield* keyboard('{Escape}');
        yield* expectSettled(() => [popup()?.dataset['closed'], popup()?.checkVisibility(), popup()?.getAnimations().length], ['', true, 1]);
        yield* animationsOf(container).finish;
        yield* expectSettled(() => popup()?.checkVisibility(), false);
    }),
);

it.effect(
    'looks for no element by an empty id while a tooltip opens and closes',
    Effect.fnUntraced(function* () {
        const { keyboard, shows } = yield* open('tooltip');
        const lookup = vi.spyOn(document, 'getElementById');
        yield* keyboard('{Tab}');
        yield* shows('data-open');
        yield* keyboard('{Escape}');
        yield* shows('data-closed');
        yield* advanceClock(0);
        assert.notInclude(lookup.mock.calls.flat(), '');
    }),
);

it.effect(
    'shows the tooltip of a button in a row alone, and that of the row again once the pointer is back on it',
    Effect.fnUntraced(function* () {
        const { pointer, expectStatus } = yield* open('nestedTooltip');
        yield* pointer(toPoint(340, 215));
        yield* advanceClock('5 seconds');
        yield* expectStatus('Shown', 'row');
        yield* pointer(toPoint(440, 225));
        yield* advanceClock('5 seconds');
        yield* advanceClock('1 second');
        yield* expectStatus('Shown', 'action');
        yield* pointer(toPoint(340, 225));
        yield* advanceClock('5 seconds');
        yield* expectStatus('Shown', 'row');
    }),
);

it.effect(
    'opens no tooltip where a dialog closes over a pointer at rest, and opens it once the pointer moves',
    Effect.fnUntraced(function* () {
        const { pointer, shows, has, expectSettled } = yield* open('wideTooltip');
        const row = page.getByRole('link', { name: 'row' }).element();
        const cover = yield* attachElement('dialog');
        cover.style.cssText = 'inline-size:600px;block-size:500px';
        const rests = (element: Element) =>
            Effect.andThen(
                pointer(toPoint(340, 215)),
                expectSettled(() => element.matches(':hover'), true),
            );
        yield* rests(row);
        cover.showModal();
        yield* rests(cover);
        cover.close();
        yield* rests(row);
        yield* advanceClock('10 seconds');
        assert.isFalse(has('data-open'));
        yield* pointer(toPoint(380, 215));
        yield* advanceClock('5 seconds');
        yield* shows('data-open');
    }),
);

it.effect(
    'keeps a popover where it is when the row that opened it goes',
    Effect.fnUntraced(function* () {
        const { edges, expectSettled, pressButton } = yield* open('popover');
        const expectedEdges = { left: 265, top: 230, bottom: 290 };
        yield* pressButton('Walls');
        yield* expectSettled(edges, expectedEdges);
        yield* pressButton('Remove row');
        yield* Effect.promise(() => expect.element(button('Walls')).not.toBeInTheDocument());
        globalThis.dispatchEvent(new Event('resize'));
        yield* nextFrame;
        assert.deepStrictEqual(edges(), expectedEdges);
    }),
);

it.effect(
    'keeps the lower edge of a popover above its buttons on them as it moves from one to the other and grows',
    Effect.fnUntraced(function* () {
        const { container, edges, popup, expectSettled, pressButton } = yield* open('movingPopover', SIZES);
        const readPlacement = () => [popup()?.parentElement?.offsetHeight, edges().bottom];
        container.style.setProperty('--pace', '1ms');
        yield* pressButton('Walls');
        yield* expectSettled(readPlacement, [60, 500]);
        container.style.setProperty('--pace', '60s');
        yield* pressButton('Roof');
        yield* expectSettled(readPlacement, [220, 500]);
    }),
);

it.effect(
    'moves a popover whose content loads late to where it fits in the window',
    Effect.fnUntraced(function* () {
        const { edges, expectSettled, pressButton } = yield* open('loadingPopover', SIZES);
        yield* pressButton('Walls');
        yield* expectSettled(() => edges().top, 510);
        yield* pressButton('Load drawing');
        yield* expectSettled(() => [edges().top, edges().bottom], [220, 480]);
    }),
);

it.effect(
    'brings a popover that opened above its button in from the button',
    Effect.fnUntraced(function* () {
        const { popup, expectSettled, pressButton } = yield* open('lowPopover', '.popup { transition: translate 60s } .popup[data-side="bottom"] { --from: -20px } .popup[data-side="top"] { --from: 20px } .popup[data-starting-style] { translate: 0 var(--from) }');
        const readFirstTranslate = () =>
            popup()
                ?.getAnimations()
                .flatMap(({ effect }) => (effect instanceof KeyframeEffect ? effect.getKeyframes().slice(0, 1) : []))
                .map((frame) => `${frame['translate']}`);
        yield* pressButton('Walls');
        yield* expectSettled(readFirstTranslate, ['0px 20px']);
    }),
);

it.effect(
    'leaves the button of an open modal popover to the pointer, and closes at a press on it',
    Effect.fnUntraced(function* () {
        const { has, pointer, expectSettled, shows, pressButton } = yield* open('modalPopover');
        const trigger = button('Walls').element();
        yield* pressButton('Walls');
        yield* shows('data-open');
        yield* pointer(toPoint(700, 20), toPoint(340, 215));
        yield* advanceClock(0);
        yield* pointer(toPoint(342, 216));
        yield* expectSettled(() => trigger.matches(':hover'), true);
        yield* pressButton('Walls');
        yield* expectSettled(() => has('data-open'), false);
    }),
);
