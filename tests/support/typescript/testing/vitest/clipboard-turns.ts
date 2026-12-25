import type { Browser, Page } from '@playwright/test';
import type { BrowserCommand } from 'vitest/node';

// --- [VALUES] --------------------------------------------------------------------------

const lastTurns = new WeakMap<Browser, Promise<void>>();

const heldTurns = new WeakMap<Page, () => void>();

// --- [OPERATIONS] ----------------------------------------------------------------------

const release = (page: Page) => {
    heldTurns.get(page)?.();
    heldTurns.delete(page);
};

const takeTurn = (page: Page, browser: Browser): Promise<void> => {
    const { promise, resolve } = Promise.withResolvers<void>();
    const lastTurn = lastTurns.get(browser) ?? Promise.resolve();
    heldTurns.set(page, resolve);
    page.once('close', () => release(page));
    lastTurns.set(
        browser,
        lastTurn.then(() => promise),
    );
    return lastTurn;
};

const holdClipboard: BrowserCommand<[]> = ({ page }) => {
    const browser = page.context().browser();
    return browser === null || heldTurns.has(page) ? Promise.resolve() : takeTurn(page, browser);
};

const releaseClipboard: BrowserCommand<[]> = ({ page }) => release(page);

const clipboardTurns = { holdClipboard, releaseClipboard };

// --- [EXPORTS] -------------------------------------------------------------------------

export { clipboardTurns };
