import { expect, type Page } from '@playwright/test';
import { portfolio } from '#/portfolio';

// --- [OPERATIONS] ----------------------------------------------------------------------

const recordSchemes = () => {
    const record = () => {
        performance.mark('color-scheme', { detail: document.querySelector('body') === null ? null : getComputedStyle(document.documentElement).colorScheme });
    };
    const frame = () => {
        record();
        requestAnimationFrame(frame);
    };
    new MutationObserver(record).observe(document, { subtree: true, childList: true, characterData: true });
    requestAnimationFrame(frame);
};

const drawnSchemes = (page: Page) => page.evaluate(() => [...new Set(performance.getEntriesByName('color-scheme').flatMap((entry) => (entry instanceof PerformanceMark && typeof entry.detail === 'string' ? [entry.detail] : [])))]);

const choose = (page: Page, name: string) => page.getByRole('radio', { name, exact: true }).click();

// --- [TESTS] ---------------------------------------------------------------------------

(
    [
        { chosen: { name: 'Dark', scheme: 'dark' }, next: { name: 'Light', scheme: 'light' } },
        { chosen: { name: 'Light', scheme: 'light' }, next: { name: 'Dark', scheme: 'dark' } },
    ] as const
).forEach(({ chosen, next }) =>
    portfolio(`draws the ${chosen.name} appearance a visitor chose from the first frame of the next visit on, against a ${next.scheme} system`, { tag: '@gecko' }, async ({ page, context }) => {
        await page.emulateMedia({ colorScheme: next.scheme });
        await page.goto('/');
        await choose(page, chosen.name);
        await expect.poll(() => context.cookies()).toMatchObject([{ name: 'Appearance' }]);
        await page.addInitScript(recordSchemes);
        await page.reload();
        await choose(page, next.name);
        await expect.poll(() => drawnSchemes(page)).toContain(next.scheme);
        expect(await drawnSchemes(page)).toStrictEqual([chosen.scheme, next.scheme]);
    }),
);
