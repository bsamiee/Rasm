import type { Page } from '@playwright/test';

// --- [COMPOSITION] ---------------------------------------------------------------------

const layoutShift = async (page: Page, action: () => Promise<unknown>): Promise<number> => {
    const observed = await page.evaluateHandle(() => {
        const shifts = new Set<PerformanceEntry>();
        const observer = new PerformanceObserver((list) => {
            list.getEntries().forEach((entry) => {
                shifts.add(entry);
            });
        });
        observer.observe({ type: 'layout-shift' });
        return { shifts, observer };
    });
    await action();
    return observed.evaluate(({ shifts, observer }) => {
        const { promise, resolve } = Promise.withResolvers<void>();
        requestAnimationFrame(() => {
            requestAnimationFrame(() => {
                resolve();
            });
        });
        return promise.then(() => {
            const entries = [...shifts, ...observer.takeRecords()];
            observer.disconnect();
            return PerformanceObserver.supportedEntryTypes.includes('layout-shift') ? entries.reduce((sum, entry) => sum + ('value' in entry && typeof entry.value === 'number' ? entry.value : 0), 0) : Promise.reject(new TypeError('The browser reports no layout-shift entries'));
        });
    });
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { layoutShift };
