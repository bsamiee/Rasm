import { Effect } from 'effect';
import { BrowserCase } from 'effect/ui/html/testing';
import type { Case } from 'effect/ui/testing';
import { expect } from 'vitest';
import { type Locator, page, type UserEventPointerInput, userEvent } from 'vitest/browser';
import { attachElement } from '#/web/attach-element';

// --- [OPERATIONS] ----------------------------------------------------------------------

const openCase = Effect.fnUntraced(function* (state: Parameters<typeof BrowserCase.mount<Case.AnyComponent, never>>[0], { width = 900, height = 700, style = '' }: { readonly width?: number; readonly height?: number; readonly style?: string } = {}) {
    yield* Effect.promise(() => page.viewport(width, height));
    const container = yield* attachElement('main');
    container.style.cssText = style;
    yield* BrowserCase.mount<Case.AnyComponent, never>(state, container);
    return {
        container,
        within: (locator: Locator) => {
            const { left, top } = locator.element().getBoundingClientRect();
            return (x: number, y: number) => ({ coords: { x: left + x, y: top + y } });
        },
        point: (...actions: readonly Exclude<UserEventPointerInput, string | readonly unknown[]>[]) => Effect.promise(() => userEvent.pointer([...actions])),
        keys: (text: string) => Effect.promise(() => userEvent.keyboard(text)),
        focused: (locator: Locator) => Effect.promise(() => expect.element(locator).toHaveFocus()),
        reads: (name: string, text: string | RegExp) => Effect.promise(() => expect.poll(() => page.getByRole('status', { name }).element().textContent).toEqual(typeof text === 'string' ? text : expect.stringMatching(text))),
    };
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { openCase };
