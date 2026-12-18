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
        const marks = new Map<string, (id: number) => Promise<unknown>>([
            ['music.example', (id) => browser.tabs.update(id, { muted: true })],
            ['pin.example', (id) => browser.tabs.update(id, { pinned: true })],
            ['work.example', (id) => browser.tabs.group({ tabIds: [id] }).then((groupId) => browser.tabGroups.update(groupId, { title: 'Product', color: 'blue' }))],
            ['sleep.example', (id) => browser.tabs.discard(id)],
        ]);
        const all = await browser.tabs.query({});
        await Promise.all(marks.entries().flatMap(([host, mark]) => all.flatMap(({ url, id }) => (id !== undefined && url?.includes(host) === true ? [mark(id)] : []))));
    });

    await context.route('https://other-win.example/', (route) => route.fulfill({ contentType: 'text/html', body: '<!doctype html><title>Other Window</title>' }));
    const [otherPage] = await Promise.all([context.waitForEvent('page'), worker.evaluate(() => browser.windows.create({ url: 'https://other-win.example/', focused: false }))]);
    await expect(otherPage).toHaveTitle('Other Window');

    await page.goto(fixtures.url('/'));
    await page.bringToFront();

    const panel = await openOverlay(page, 'action');
    const query = panel.locator('.query-input');
    await expect(query).toHaveAttribute('placeholder', 'Type to search');

    const checkScope = async (input: string, expectedTitle: string) => {
        await query.fill(input);
        await expect(panel.locator('.card[aria-selected="true"] .card-title')).toHaveText(expectedTitle);
    };

    await checkScope('Other Window', 'Other Window');
    await query.fill('/w Other Window');
    await expect(panel.locator('.empty')).toBeVisible();
    await checkScope('cafe', 'Café Espresso Guide');
    await expect(panel.locator('.card[aria-selected="true"] mark.match')).toHaveText(/café/iv);
    await checkScope('h:roast', 'Café Espresso Guide');
    await checkScope('g:product', 'Sprint Planning');
    await checkScope('/a', 'Ambient Radio');
    await checkScope('/p', 'Pinned Dashboard');
    await checkScope('/g', 'Sprint Planning');
    await checkScope('/dup', 'Duplicate Spec');
    await checkScope('/z', 'Sleeping Archive');
    await checkScope('/c', 'Archived Report');

    await checkScope('/w cafe', 'Café Espresso Guide');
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
    await expect(next).toHaveText(/^\d+ ›$/v);

    const beforeRect = await panel.locator('.search-bar').boundingBox();
    await next.click();
    await expect(prev).toBeEnabled();
    await expect(prev).toHaveText(/^‹ \d+$/v);
    const afterRect = await panel.locator('.search-bar').boundingBox();
    expect(afterRect).toStrictEqual(beforeRect);
});
