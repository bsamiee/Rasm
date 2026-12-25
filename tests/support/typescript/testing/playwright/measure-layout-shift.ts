import type { Page } from '@playwright/test';
import { waitForPaint } from '#/playwright/wait-for-paint';

// --- [OPERATIONS] ----------------------------------------------------------------------

const measureLayoutShift = async (page: Page, action: () => Promise<unknown>): Promise<number> => {
    await using observed = await page.evaluateHandle(() => {
        const shifts = new Set<PerformanceEntry>();
        const observer = new PerformanceObserver((list) => {
            list.getEntries().forEach((entry) => {
                shifts.add(entry);
            });
        });
        observer.observe({ type: 'layout-shift' });
        return { shifts, observer };
    });
    await using observation = new AsyncDisposableStack();
    observation.defer(() => observed.evaluate(({ observer }) => observer.disconnect()));
    await action();
    await waitForPaint(page);
    return await observed.evaluate(({ shifts, observer }) => {
        const entries = [...shifts, ...observer.takeRecords()];
        return PerformanceObserver.supportedEntryTypes.includes('layout-shift') ? entries.reduce((sum, entry) => sum + ('value' in entry && typeof entry.value === 'number' ? entry.value : 0), 0) : Promise.reject(new TypeError('The browser reports no layout-shift entries'));
    });
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { measureLayoutShift };
