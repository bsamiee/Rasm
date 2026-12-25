import { Array, Effect, MutableRef } from 'effect';
import { BrowserCase } from 'effect/ui/html/testing';
import type { Case } from 'effect/ui/testing';
import { expect } from 'vitest';
import { type Locator, page, type UserEventPointerInput, userEvent } from 'vitest/browser';
import { attachElement } from '#/web/attach-element';

// --- [OPERATIONS] ----------------------------------------------------------------------

const openCase = Effect.fnUntraced(function* (state: Parameters<typeof BrowserCase.mount<Case.AnyComponent, never>>[0], { width = 900, height = 700, style = '', tag = 'main' }: { readonly width?: number; readonly height?: number; readonly style?: string; readonly tag?: 'main' | 'div' } = {}) {
    yield* Effect.promise(() => page.viewport(width, height));
    yield* Effect.promise(() => userEvent.pointer([{ keys: '[/MouseLeft]' }, { coords: { x: width - 1, y: height - 1 } }]));
    const container = yield* attachElement(tag);
    container.style.cssText = style;
    yield* BrowserCase.mount<Case.AnyComponent, never>(state, container);
    yield* Effect.addFinalizer(() => Effect.sync(() => (document.activeElement instanceof HTMLElement ? document.activeElement.blur() : undefined)));
    const mod = navigator.userAgent.includes('Macintosh') ? ('Meta' as const) : ('Control' as const);
    const keyboard = (text: string) => Effect.promise(() => userEvent.keyboard(text));
    return {
        container,
        mod,
        coordsIn: (locator: Locator) => {
            const { left, top } = locator.element().getBoundingClientRect();
            return (x: number, y: number) => ({ coords: { x: left + x, y: top + y } });
        },
        pointer: (...actions: readonly Exclude<UserEventPointerInput, string | readonly unknown[]>[]) => Effect.promise(() => userEvent.pointer([...actions])),
        keyboard,
        pressShortcut: (text: string) => keyboard(`{${mod}>}${text}{/${mod}}`),
        expectFocus: (locator: Locator) => Effect.promise(() => expect.element(locator).toHaveFocus()),
        recordEvents: Effect.fnUntraced(function* <Type extends keyof WindowEventMap>(type: Type) {
            const events = MutableRef.make<readonly WindowEventMap[Type][]>([]);
            const signal = yield* Effect.abortSignal;
            globalThis.addEventListener(
                type,
                (event) => {
                    MutableRef.update(events, Array.append(event));
                },
                { capture: true, signal },
            );
            return () => MutableRef.get(events);
        }),
        expectStatus: (name: string, text: string | RegExp) => Effect.promise(() => expect.poll(() => page.getByRole('status', { name }).element().textContent).toEqual(typeof text === 'string' ? text : expect.stringMatching(text))),
    };
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { openCase };
