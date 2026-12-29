import { Chunk, Effect, MutableRef } from 'effect';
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
        press: (locator: Locator) => Effect.promise(() => userEvent.click(locator)),
        readerPress: (locator: Locator) =>
            Effect.sync(() => {
                const init = { bubbles: true, cancelable: true, composed: true, button: 0, detail: 0 };
                const contact = { ...init, isPrimary: true, pointerType: 'mouse', width: 1, height: 1, pressure: 0 };
                [new PointerEvent('pointerdown', contact), new MouseEvent('mousedown', init), new PointerEvent('pointerup', contact), new MouseEvent('mouseup', init), new PointerEvent('click', contact)].forEach((event) => {
                    locator.element().dispatchEvent(event);
                });
            }),
        pressButton: (name: string | RegExp) => Effect.promise(() => page.getByRole('button', { name, exact: true }).click()),
        pressShortcut: (text: string) => keyboard(`{${mod}>}${text}{/${mod}}`),
        expectFocus: (locator: Locator) => Effect.promise(() => expect.element(locator).toHaveFocus()),
        recordEvents: Effect.fnUntraced(function* <Type extends keyof WindowEventMap>(type: Type) {
            const events = MutableRef.make(Chunk.empty<WindowEventMap[Type]>());
            const signal = yield* Effect.abortSignal;
            globalThis.addEventListener(
                type,
                (event) => {
                    MutableRef.update(events, Chunk.append(event));
                },
                { capture: true, signal },
            );
            return () => Chunk.toReadonlyArray(MutableRef.get(events));
        }),
        expectStatus: (name: string, text: string | RegExp) => Effect.promise(() => expect.poll(() => page.getByRole('status', { name }).element().textContent).toEqual(typeof text === 'string' ? text : expect.stringMatching(text))),
    };
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { openCase };
