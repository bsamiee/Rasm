import 'virtual:@rasm/web-ui/theme.css';
import '@rasm/web-ui/styles/ui.css';
import '@rasm/web-media/view/picture.css';
import '@rasm/web-media/view/lightbox.css';
import { expect, it } from '@effect/vitest';
import { openCase } from '@rasm/testing/web/open-case';
import { scanAccessibility } from '@rasm/testing/web/scan-accessibility';
import { Effect } from 'effect';
import { page, userEvent } from 'vitest/browser';
import { LightboxCases } from '#/view/lightbox.cases';

// --- [FIXTURES] ------------------------------------------------------------------------

const dialog = page.getByRole('dialog', { name: 'Project gallery' });

const button = (name: string) => page.getByRole('button', { name, exact: true });

const stands = (position: string) =>
    Effect.promise(async () => {
        await expect.element(page.getByText(position, { exact: true })).toBeVisible();
        await expect.poll(() => document.activeViewTransition ?? null).toBeNull();
    });

const picture = page.getByRole('img', { name: 'Courtyard facade' }).first();

const drag = Effect.fnUntraced(function* (pointer: Effect.Success<ReturnType<typeof openCase>>['pointer'], { x, y }: { readonly x: number; readonly y: number }) {
    const { left, top, width, height } = picture.element().getBoundingClientRect();
    const at = (share: number) => ({ coords: { x: left + width / 2 + x * share, y: top + height / 2 + y * share } });
    yield* pointer({ keys: '[MouseLeft>]', ...at(0) }, at(0.5), at(1), { keys: '[/MouseLeft]' });
});

// --- [TESTS] ---------------------------------------------------------------------------

it.live(
    'opens an accessible dialog that arrow keys and filmstrip clicks move through and Escape closes',
    Effect.fnUntraced(function* () {
        const { container, keyboard, expectFocus } = yield* openCase(LightboxCases.gallery);
        yield* Effect.promise(() => expect.element(page.getByRole('listbox', { name: 'Filmstrip' })).toBeVisible());
        yield* expectFocus(page.elementLocator(yield* Effect.fromNullishOr(container.querySelector<HTMLElement>('[part~="Lightbox-viewport"]'))));

        expect(yield* Effect.promise(() => scanAccessibility(container))).toStrictEqual([]);

        yield* keyboard('{ArrowRight}');
        yield* stands('2 of 3');
        yield* Effect.promise(() => userEvent.click(page.getByRole('option', { name: 'Courtyard facade' })));
        yield* stands('1 of 3');
        yield* keyboard('{Escape}');
        yield* Effect.promise(() => expect.element(dialog).not.toBeInTheDocument());
    }),
);

it.live(
    'leaves focus on the button that steps, also past the last picture',
    Effect.fnUntraced(function* () {
        const { keyboard, expectFocus } = yield* openCase(LightboxCases.gallery);
        yield* Effect.promise(() => userEvent.click(button('Next image')));
        yield* stands('2 of 3');
        yield* expectFocus(button('Next image'));
        yield* keyboard('{Enter}');
        yield* stands('3 of 3');
        yield* expectFocus(button('Next image'));
        yield* keyboard('{Enter}{Shift>}{Tab}{/Shift}{Enter}');
        yield* stands('2 of 3');
    }),
);

it.live.each([
    { x: -120, y: 0, position: '2 of 3', by: 'to the left' },
    { x: 120, y: 0, position: '1 of 3', by: 'to the right, where no picture is' },
    { x: -20, y: 0, position: '1 of 3', by: 'by a part of the way' },
])('stands at $position after a drag $by', ({ x, y, position }) =>
    Effect.gen(function* () {
        const { pointer } = yield* openCase(LightboxCases.gallery);
        yield* Effect.promise(() => expect.element(page.getByRole('group', { name: 'Project gallery' })).not.toHaveAttribute('data-pannable'));
        yield* drag(pointer, { x, y });
        yield* Effect.sleep('100 millis');
        yield* stands(position);
    }),
);

it.live(
    'pans a zoomed picture by drag and by arrow, and turns no page',
    Effect.fnUntraced(function* () {
        const { pointer, keyboard } = yield* openCase(LightboxCases.gallery);
        yield* Effect.promise(() => userEvent.click(picture));
        yield* keyboard('{+}{+}{+}');
        yield* drag(pointer, { x: -120, y: 0 });
        yield* keyboard('{ArrowRight}');
        yield* Effect.sleep('100 millis');
        yield* stands('1 of 3');
        yield* keyboard('{End}');
        yield* stands('3 of 3');
    }),
);
