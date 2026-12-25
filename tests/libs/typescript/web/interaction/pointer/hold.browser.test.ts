import { assert, expect, it } from '@effect/vitest';
import { attachElement } from '@rasm/testing/web/attach-element';
import { openCase } from '@rasm/testing/web/open-case';
import { Hold } from '@rasm/web-interaction/pointer/hold';
import { Effect, Stream } from 'effect';
import { page, userEvent } from 'vitest/browser';
import { HoldCases } from '#/pointer/hold.cases';

// --- [FIXTURES] ------------------------------------------------------------------------

const button = page.getByRole('button', { name: 'Delete sheet' });

// --- [TESTS] ---------------------------------------------------------------------------

it.live(
    'reports a hold once and takes the click its release would make',
    Effect.fnUntraced(function* () {
        const { pointer, expectStatus, coordsIn } = yield* openCase(HoldCases.once);
        yield* pointer({ ...coordsIn(button)(20, 20), keys: '[MouseLeft>]' });
        yield* expectStatus('Reports', 'down held 1');
        yield* Effect.promise(() => expect.element(button).toHaveAttribute('data-held'));
        yield* pointer({ keys: '[/MouseLeft]' });
        yield* expectStatus('Reports', 'down held 1 up');
        yield* expectStatus('Clicks', '0');
    }),
);

it.live(
    'repeats while the pointer stays down and stops with it',
    Effect.fnUntraced(function* () {
        const { pointer, expectStatus, coordsIn } = yield* openCase(HoldCases.repeating);
        yield* pointer({ ...coordsIn(button)(20, 20), keys: '[MouseLeft>]' });
        yield* expectStatus('Reports', /held 1 held 2 held 3/v);
        yield* pointer({ keys: '[/MouseLeft]' });
        yield* expectStatus('Reports', / up$/v);
        yield* pointer({ keys: '[MouseLeft>]' });
        yield* expectStatus('Reports', / up down held 1 held 2/v);
        yield* pointer({ keys: '[/MouseLeft]' });
    }),
);

it.live(
    'leaves a quick press to the click',
    Effect.fnUntraced(function* () {
        const { pointer, expectStatus, coordsIn } = yield* openCase(HoldCases.patient);
        yield* pointer({ ...coordsIn(button)(20, 20), keys: '[MouseLeft]' });
        yield* expectStatus('Reports', 'down up');
        yield* expectStatus('Clicks', '1');
    }),
);

it.live(
    'ends where the pointer moves away before the hold',
    Effect.fnUntraced(function* () {
        const { pointer, expectStatus, coordsIn } = yield* openCase(HoldCases.patient);
        const at = coordsIn(button);
        yield* pointer({ ...at(20, 20), keys: '[MouseLeft>]' }, at(40, 20), { keys: '[/MouseLeft]' });
        yield* expectStatus('Reports', 'down cancelled');
    }),
);

it.live(
    'goes on while the pointer crosses the icon inside the button',
    Effect.fnUntraced(function* () {
        const { pointer, expectStatus, coordsIn } = yield* openCase(HoldCases.once);
        const at = coordsIn(page.getByTestId('icon'));
        yield* pointer({ ...at(18, 10), keys: '[MouseLeft>]' }, at(23, 10));
        yield* expectStatus('Reports', 'down held 1');
        yield* pointer({ keys: '[/MouseLeft]' });
        yield* expectStatus('Reports', 'down held 1 up');
    }),
);

it.live(
    'is held with the space bar as with the pointer',
    Effect.fnUntraced(function* () {
        const { keyboard, expectStatus } = yield* openCase(HoldCases.once);
        yield* keyboard('{Tab}{ >}');
        yield* expectStatus('Reports', 'down held 1');
        yield* keyboard('{/ }');
        yield* expectStatus('Reports', 'down held 1 up');
        yield* expectStatus('Clicks', '0');
    }),
);

it.live(
    'leaves a quick press of the space bar to the click',
    Effect.fnUntraced(function* () {
        const { keyboard, expectStatus } = yield* openCase(HoldCases.patient);
        yield* keyboard('{Tab}{ }');
        yield* expectStatus('Reports', 'down up');
        yield* expectStatus('Clicks', '1');
    }),
);

it.live(
    'takes the click of its own release alone, on this button and on the next one pressed',
    Effect.fnUntraced(function* () {
        const { recordEvents, pointer, expectStatus, coordsIn } = yield* openCase(HoldCases.once);
        const clicked = yield* recordEvents('click');
        yield* pointer({ ...coordsIn(button)(20, 40), keys: '[MouseLeft>]' });
        yield* expectStatus('Reports', 'down held 1');
        yield* pointer({ keys: '[/MouseLeft]' });
        yield* expectStatus('Reports', 'down held 1 up');
        yield* Effect.promise(() => userEvent.click(page.getByRole('button', { name: 'Freeze' })));
        yield* Effect.promise(() => userEvent.click(button));
        yield* expectStatus('Clicks', '1');
        assert.deepStrictEqual(
            clicked().map(({ defaultPrevented }) => defaultPrevented),
            [true, false, false],
        );
    }),
);

it.live.each([
    { by: 'the window loses focus', end: () => globalThis.dispatchEvent(new Event('blur')) },
    { by: 'the page is hidden', end: () => document.dispatchEvent(new Event('visibilitychange', { bubbles: true })) },
    { by: 'the page leaves full screen', end: () => document.dispatchEvent(new Event('fullscreenchange', { bubbles: true })) },
    {
        by: 'the button is disabled',
        end: () =>
            page
                .getByRole('button', { name: 'Freeze' })
                .element()
                .dispatchEvent(new MouseEvent('click', { bubbles: true })),
    },
])('stops repeating when $by', ({ end }) =>
    Effect.gen(function* () {
        const { pointer, expectStatus, coordsIn } = yield* openCase(HoldCases.repeating);
        yield* pointer({ ...coordsIn(button)(20, 40), keys: '[MouseLeft>]' });
        yield* expectStatus('Reports', /held 2/v);
        end();
        yield* expectStatus('Reports', / cancelled$/v);
        yield* Effect.promise(() => expect.element(button).not.toHaveAttribute('data-pressing'));
        yield* pointer({ keys: '[/MouseLeft]' });
        yield* expectStatus('Reports', / cancelled$/v);
    }),
);

it.live(
    'draws from where the press landed, in the button as the page lays it out',
    Effect.fnUntraced(function* () {
        const { pointer, expectStatus, coordsIn } = yield* openCase(HoldCases.enlarged);
        yield* pointer({ ...coordsIn(button)(200, 80), keys: '[MouseLeft>]' });
        yield* expectStatus('Reports', 'down held 1');
        const { style } = button.element();
        assert.deepStrictEqual(
            ['--hold-x', '--hold-y', '--hold-delay'].map((name) => Math.round(Number.parseFloat(style.getPropertyValue(name)))),
            [100, 40, 150],
        );
        yield* pointer({ keys: '[/MouseLeft]' });
    }),
);

it.live(
    'takes the middle button before the browser scrolls with it, and leaves the left one alone',
    Effect.fnUntraced(function* () {
        const { recordEvents, pointer, expectStatus, coordsIn } = yield* openCase(HoldCases.middle);
        const pressed = yield* recordEvents('mousedown');
        const at = coordsIn(button);
        yield* pointer({ ...at(20, 40), keys: '[MouseMiddle]' }, { ...at(20, 40), keys: '[MouseLeft]' });
        yield* expectStatus('Clicks', '1');
        yield* expectStatus('Reports', 'down up');
        assert.deepStrictEqual(
            pressed().map(({ button: which, defaultPrevented }) => [which, defaultPrevented]),
            [
                [1, true],
                [0, false],
            ],
        );
    }),
);

it.live(
    'leaves the element as it was once it ends',
    Effect.fnUntraced(function* () {
        const element = yield* attachElement('button');
        yield* Effect.scoped(
            Effect.gen(function* () {
                yield* Effect.forkScoped(Stream.runDrain(Hold.stream(element, {})));
                yield* Effect.promise(() => expect.poll(() => element.style.cssText).toContain('--hold-delay'));
            }),
        );
        assert.strictEqual(element.style.cssText, '');
    }),
);

it.live(
    'takes the press of a screen reader for a click and no hold',
    Effect.fnUntraced(function* () {
        const { pointer, expectStatus, coordsIn } = yield* openCase(HoldCases.patient);
        button.element().dispatchEvent(new PointerEvent('pointerdown', { bubbles: true, isPrimary: true, pointerId: 7, width: 0, height: 0 }));
        yield* pointer({ ...coordsIn(button)(20, 20), keys: '[MouseLeft]' });
        yield* expectStatus('Reports', 'down up');
        yield* expectStatus('Clicks', '1');
    }),
);
