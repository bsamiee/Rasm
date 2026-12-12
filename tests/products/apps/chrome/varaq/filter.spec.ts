import { expect } from '@playwright/test';
import { Array, Effect } from 'effect';
import { it } from '#/fixtures';

// --- [COMPOSITION] ---------------------------------------------------------------------

it('filters across all 7 grammar scopes, ranks multi-field matches, and folds diacritics', async ({ page, context, fixtures, extension, openSite, openOverlay }) => {
    const doomed = await openSite('https://archive.example/report', 'Archived Report');
    await doomed.close();

    await openSite('https://roast.example/beans/espresso', 'Café Espresso Guide');
    await openSite('https://music.example/live', 'Ambient Radio');
    await openSite('https://pin.example/home', 'Pinned Dashboard');
    await openSite('https://work.example/sprint', 'Sprint Planning');
    await openSite('https://dup.example/doc', 'Duplicate Spec');
    await openSite('https://dup.example/doc', 'Duplicate Spec');
    await openSite('https://sleep.example/idle', 'Sleeping Archive');

    const worker = await extension.liveWorker();
    await worker.evaluate(async () => {
        const all = await browser.tabs.query({});
        const byHost = (host: string) => all.find(({ url }) => url?.includes(host));
        const audio = byHost('music.example');
        const pinned = byHost('pin.example');
        const grouped = byHost('work.example');
        const asleep = byHost('sleep.example');
        if (audio?.id !== undefined) {
            await browser.tabs.update(audio.id, { muted: true });
        }
        if (pinned?.id !== undefined) {
            await browser.tabs.update(pinned.id, { pinned: true });
        }
        if (grouped?.id !== undefined) {
            const groupId = await browser.tabs.group({ tabIds: [grouped.id] });
            await browser.tabGroups.update(groupId, { title: 'Product', color: 'blue' });
        }
        if (asleep?.id !== undefined) {
            await browser.tabs.discard(asleep.id);
        }
    });

    const otherWindowPage = context.waitForEvent('page');
    await worker.evaluate(() => browser.windows.create({ url: 'https://other-win.example/', focused: false }));
    const otherPage = await otherWindowPage;
    await otherPage.waitForLoadState('domcontentloaded').catch(() => undefined);

    await page.goto(fixtures.url('/'));
    await page.bringToFront();

    const panel = await openOverlay(page, 'action');
    const query = panel.locator('.query-input');
    await expect(query).toHaveAttribute('placeholder', 'Type to search');
    expect(await query.getAttribute('placeholder')).not.toMatch(/\.\.\.|…/u);

    const checkScope = async (input: string, expectedTitle: string) => {
        await query.fill(input);
        await expect(panel.locator('.card[aria-selected="true"] .card-title')).toHaveText(expectedTitle);
    };

    await checkScope('cafe', 'Café Espresso Guide');
    await expect(panel.locator('.card[aria-selected="true"] mark.match')).toHaveText(/café/iu);
    await checkScope('h:roast', 'Café Espresso Guide');
    await checkScope('g:product', 'Sprint Planning');
    await checkScope('/a', 'Ambient Radio');
    await checkScope('/p', 'Pinned Dashboard');
    await checkScope('/g', 'Sprint Planning');
    await checkScope('/dup', 'Duplicate Spec');
    await checkScope('/z', 'Sleeping Archive');
    await checkScope('/c', 'Archived Report');

    await query.fill('/w');
    const windowCards = await panel.locator('.card .card-title').allTextContents();
    expect(windowCards.some((title) => title.includes('other-win.example'))).toBe(false);
});

it('shows zero-shift overflow counters and pages cleanly across more than 5 tabs', async ({ page, fixtures, openSite, openOverlay }) => {
    await Effect.forEach(Array.range(1, 7), (index) => Effect.promise(() => openSite(`https://slot-${index}.example/`, `Slot ${index}`)), { discard: true }).pipe(Effect.runPromise);
    await page.goto(fixtures.url('/'));
    await page.bringToFront();

    const panel = await openOverlay(page, 'action');
    const prev = panel.locator('.overflow-chip.prev');
    const next = panel.locator('.overflow-chip.next');
    await expect(prev).toBeDisabled();
    await expect(next).toBeEnabled();
    await expect(next).toHaveText(/^\d+ ›$/u);

    const beforeRect = await panel.locator('.search-bar').boundingBox();
    await next.click();
    await expect(prev).toBeEnabled();
    await expect(prev).toHaveText(/^‹ \d+$/u);
    const afterRect = await panel.locator('.search-bar').boundingBox();
    expect(afterRect).toEqual(beforeRect);
});
