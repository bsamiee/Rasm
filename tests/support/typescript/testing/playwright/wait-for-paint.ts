import type { Frame, Page } from '@playwright/test';

// --- [OPERATIONS] ----------------------------------------------------------------------

const waitForPaint = (target: Frame | Page): Promise<void> =>
    target.evaluate(() => {
        const { promise, resolve } = Promise.withResolvers<void>();
        requestAnimationFrame(() => {
            requestAnimationFrame(() => resolve());
        });
        return promise;
    });

// --- [EXPORTS] -------------------------------------------------------------------------

export { waitForPaint };
