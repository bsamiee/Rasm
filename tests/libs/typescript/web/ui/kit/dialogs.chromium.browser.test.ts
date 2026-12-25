import 'virtual:@rasm/web-ui/theme.css';
import '@rasm/web-ui/styles/ui.css';
import { assert, expect, it } from '@effect/vitest';
import { animationsOf } from '@rasm/testing/web/animations-of';
import { attachElement } from '@rasm/testing/web/attach-element';
import { DeviceInput } from '@rasm/testing/web/device-input';
import { openCase } from '@rasm/testing/web/open-case';
import { LocaleProvider } from '@rasm/web-ui/localization';
import { OverlayDrawer } from '@rasm/web-ui/overlays/drawer';
import { Effect, Schema } from 'effect';
import { UiSchema } from 'effect/ui';
import { BrowserHost, Html } from 'effect/ui/html';
import { type Locator, page, userEvent } from 'vitest/browser';
import { DialogCases } from '#/kit/dialogs.cases';

// --- [FIXTURES] ------------------------------------------------------------------------

const layers = page.getByTestId('layers');

const viewport = page.getByTestId('viewport');

const readSwipeMovement = (axis: 'x' | 'y') => Number.parseFloat(getComputedStyle(layers.element()).getPropertyValue(`--drawer-swipe-movement-${axis}`));

const enters = (locator: Locator) => Effect.promise(() => expect.poll(() => locator.element().contains(document.activeElement)).toBe(true));

const openDrawer = Effect.fnUntraced(function* (state: Parameters<typeof openCase>[0]) {
    yield* openCase(state);
    yield* Effect.promise(() => userEvent.click(page.getByRole('button', { name: 'Open layers' })));
    yield* enters(layers);
});

const Message = UiSchema.TaggedEnum({ Closed: { reason: Schema.String } });

const Sheet = Html.component({ name: 'Sheet', model: Schema.String, message: Message, reads: { locale: { provider: LocaleProvider, optional: true } } }).make({
    init: () => '',
    update: { Closed: (_, { reason }) => reason },
    view: (h, report) => h.main.children(h.output.attr('aria-label', 'Reports').children(report), OverlayDrawer(h, { title: 'Layers', side: 'end', trigger: h.button.children('Open layers'), onOpen: (open, reason) => (open ? undefined : Message.Closed({ reason })), children: () => h.p('Walls and doors') })),
});

// --- [TESTS] ---------------------------------------------------------------------------

it.live(
    'closes a drawer of the library under a finger that swipes from its text to its edge',
    Effect.fnUntraced(function* () {
        yield* BrowserHost.mountEffect(Sheet, {}, yield* attachElement('div'), { head: false });
        yield* Effect.promise(() => userEvent.click(page.getByRole('button', { name: 'Open layers' })));
        const popup = page.getByRole('dialog', { name: 'Layers' });
        yield* animationsOf(yield* Effect.promise(() => popup.findElement())).settle;
        yield* DeviceInput.touch(popup.getByText('Walls and doors')).swipe({ x: 300, y: 0 });
        yield* Effect.promise(() => expect.element(page.getByLabelText('Reports')).toHaveTextContent('swipe'));
        yield* Effect.promise(() => expect.element(popup).not.toBeInTheDocument());
    }),
);

it.live(
    'keeps a dialog open under a finger that slides over its backdrop, and closes it on a tap that presses nothing behind',
    Effect.fnUntraced(function* () {
        const { expectFocus, keyboard, expectStatus } = yield* openCase(DialogCases.modal);
        yield* keyboard('{Tab}{Enter}');
        yield* expectFocus(page.getByRole('button', { name: 'Save' }));
        const finger = DeviceInput.touch(page.getByTestId('backdrop'));
        yield* finger.swipe({ x: 0, y: -90 });
        yield* expectStatus('Reports', '');
        yield* finger.tap;
        yield* expectStatus('Reports', 'outside-press');
        yield* expectFocus(page.getByRole('button', { name: 'Export' }));
        yield* expectStatus('Reports', 'outside-press');
    }),
);

it.live.each([
    { content: 'a list at its top', state: DialogCases.list, on: 'list', axis: 'y', travel: { x: 0, y: 60 } },
    { content: 'a right-to-left strip at its start', state: DialogCases.strip, on: 'strip', axis: 'x', travel: { x: -60, y: 0 } },
] as const)('moves a drawer by all of a swipe on $content', ({ state, on, axis, travel }) =>
    Effect.gen(function* () {
        yield* openDrawer(state);
        const finger = DeviceInput.touch(page.getByTestId(on));
        yield* finger.press;
        yield* finger.move(travel);
        yield* Effect.promise(() => expect.poll(() => readSwipeMovement(axis)).toBeCloseTo(travel[axis], 0));
        yield* finger.release;
    }),
);

it.live(
    'scrolls a drawer taller than the window back up under a finger',
    Effect.fnUntraced(function* () {
        yield* openDrawer(DialogCases.tall);
        viewport.element().scrollTop = 500;
        yield* DeviceInput.touch(layers).swipe({ x: 0, y: 90 });
        yield* Effect.promise(() => expect.poll(() => viewport.element().scrollTop).toBeLessThan(500));
        assert.strictEqual(readSwipeMovement('y'), 0);
    }),
);
