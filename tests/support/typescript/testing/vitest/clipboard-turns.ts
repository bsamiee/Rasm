import type { Browser, Page } from '@playwright/test';
import type { BrowserCommand } from 'vitest/node';

// --- [VALUES] --------------------------------------------------------------------------

const lastTurns = new WeakMap<Browser, Promise<void>>();

const heldTurns = new WeakMap<Page, { readonly ready: Promise<void>; readonly release: () => void }>();

// --- [OPERATIONS] ----------------------------------------------------------------------

const clipboardTurns = {
    holdClipboard: ({ page }) => {
        const browser = page.context().browser();
        return browser === null
            ? Promise.resolve()
            : heldTurns.getOrInsertComputed(page, () => {
                  const { promise, resolve } = Promise.withResolvers<void>();
                  const ready = lastTurns.get(browser) ?? Promise.resolve();
                  const release = () => {
                      page.off('close', release);
                      heldTurns.delete(page);
                      resolve();
                  };
                  page.once('close', release);
                  lastTurns.set(
                      browser,
                      ready.then(() => promise),
                  );
                  return { ready, release };
              }).ready;
    },
    releaseClipboard: ({ page }) => heldTurns.get(page)?.release(),
} satisfies Record<string, BrowserCommand<[]>>;

// --- [EXPORTS] -------------------------------------------------------------------------

export { clipboardTurns };
