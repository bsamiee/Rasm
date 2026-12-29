import { expect, type Locator, type Page } from '@playwright/test';
import { scanAccessibility } from '@rasm/testing/web/scan-accessibility';
import { publication } from '#/publication';
import { it } from '#/test';

// --- [VALUES] --------------------------------------------------------------------------

const DESKTOP = { width: 1280, height: 900 } as const;
const PHONE = { width: 390, height: 844 } as const;
const ENGINES = { tag: '@engines' } as const;

// --- [OPERATIONS] ----------------------------------------------------------------------

const compositions = (page: Page) => page.getByRole('region', { name: 'Harbour Library compositions' });
const slide = (page: Page, position: number) => compositions(page).getByRole('group', { name: `${position} of 10`, exact: true, includeHidden: true });
const shown = (page: Page, position: number) => slide(page, position).getByRole('figure', { includeHidden: true }).first();
const sheet = (page: Page) => page.getByRole('dialog', { name: 'drawing-set.pdf' });

const frames = (located: Locator) => located.evaluateAll((elements) => elements.map((element) => element.getBoundingClientRect()).map(({ left, top, right, bottom, width, height }) => ({ left, top, right, bottom, width, height })));

const frame = async (located: Locator) => {
    const [only = { left: Number.NaN, top: Number.NaN, right: Number.NaN, bottom: Number.NaN, width: Number.NaN, height: Number.NaN }] = await frames(located);
    return only;
};

const visit = async (page: Page, viewport: typeof DESKTOP | typeof PHONE = DESKTOP) => {
    await page.setViewportSize(viewport);
    await page.goto('/');
};

const showComposition = async (page: Page, position: number) => {
    await compositions(page).scrollIntoViewIfNeeded();
    await expect(shown(page, position)).toBeInViewport();
};

const openSheet = async (page: Page) => {
    await visit(page);
    await page.getByRole('button', { name: 'Expand drawing-set.pdf · Sheet 1 of 1' }).click();
};

// --- [TESTS] ---------------------------------------------------------------------------

// --- [DOCUMENT]

it('serves one title, one description and every published entry in the document itself', async ({ request }) => {
    const html = await request.get('/').then((response) => response.text());
    const read = (pattern: RegExp) => Array.from(html.matchAll(pattern), ({ groups }) => groups?.['text']);

    expect({ titles: read(/<title[^>]*>(?<text>[^<]*)<\/title>/gv), descriptions: read(/<meta(?=[^>]* name="description")[^>]* content="(?<text>[^"]*)"/gv), entries: read(/<h3[^>]*>(?<text>[^<]*)<\/h3>/gv) }).toStrictEqual({
        titles: ['Studio Rasm · Architecture'],
        descriptions: ['Housing, civic buildings, and studies of timber construction.'],
        entries: ['Harbour Library', 'Timber Joints', 'Quay Pavilion', 'Tide Archive'],
    });
});

it('serves its landmarks and headings with no WCAG A or AA violation', async ({ page }) => {
    await visit(page);
    await expect(page.getByRole('main').getByRole('heading', { level: 1 })).toBeVisible();
    await expect(page.getByRole('heading', { level: 2, name: 'Projects and studies' })).toBeVisible();
    await expect(page.getByRole('banner')).toBeVisible();
    await expect(page.getByRole('contentinfo')).toBeVisible();

    expect(await scanAccessibility(page.locator(':root'))).toStrictEqual([]);
});

// --- [INDEX]

(
    [
        { viewport: DESKTOP, form: 'links', offered: (index: Locator) => index.getByRole('link', { name: /Archive|Joints|Library|Pavilion/v }), withheld: (index: Locator) => index.getByRole('combobox') },
        { viewport: PHONE, form: 'one select', offered: (index: Locator) => index.getByRole('combobox'), withheld: (index: Locator) => index.getByRole('link', { name: 'Harbour Library' }) },
    ] as const
).forEach(({ viewport, form, offered, withheld }) =>
    it(`offers the work index as ${form} clear of the page title at ${viewport.width} wide`, ENGINES, async ({ page }) => {
        await visit(page, viewport);
        const index = page.getByRole('navigation', { name: 'Work index' });

        await expect(offered(index).first()).toBeVisible();

        await expect(withheld(index)).toBeHidden();
        const title = await frame(page.getByRole('heading', { level: 1 }));
        const entries = await frames(offered(index));
        expect(entries.filter(({ left, right, top, bottom }) => left < title.right && right > title.left && top < title.bottom && bottom > title.top)).toStrictEqual([]);
    }),
);

it('moves to the entry picked from the index, marks it current and keeps the one title', ENGINES, async ({ page }) => {
    await visit(page);
    const picked = page.getByRole('navigation', { name: 'Work index' }).getByRole('link', { name: 'Timber Joints' });

    await picked.click();

    await expect(page.getByRole('heading', { name: 'Timber Joints' })).toBeFocused();
    await expect(page.getByRole('heading', { name: 'Timber Joints' })).toBeInViewport();
    await expect(picked).toHaveAttribute('aria-current', 'location');
    await expect(page.locator('head > title')).toHaveCount(1);
    await expect(page).toHaveTitle('Timber Joints · Studio Rasm');
});

// --- [MEDIA]

it('frames the hero photograph around its focus point of 20 across and 80 down', async ({ page }) => {
    await visit(page);

    await expect(page.getByRole('main').getByRole('img', { name: 'Reading room' })).toHaveCSS('object-position', '20% 80%');
});

it('holds the 1600 by 1000 shape of a cover from before its image arrives until after', ENGINES, async ({ page }) => {
    const released = Promise.withResolvers<void>();
    await page.route(`**/api/assets/${publication.library.section.asset.id}`, (route) => released.promise.then(() => route.continue()));
    await visit(page);
    const cover = page.getByRole('region', { name: 'Tide Archive', exact: true }).getByRole('figure');
    await cover.scrollIntoViewIfNeeded();
    const held = await frame(cover);

    released.resolve();

    await expect(cover.locator('img')).toHaveJSProperty('complete', true);
    expect((held.width / held.height).toFixed(1)).toBe('1.6');
    expect(await frame(cover)).toStrictEqual(held);
});

// --- [COMPOSITIONS]

it('shows one composition at a time, steps to the next and back, and never scrolls the page sideways', ENGINES, async ({ page }) => {
    await visit(page);
    await showComposition(page, 1);
    await expect(shown(page, 2)).not.toBeInViewport({ ratio: 0.01 });

    await compositions(page).getByRole('button', { name: 'Next slide' }).click();

    await expect(shown(page, 2)).toBeInViewport();
    await expect(shown(page, 1)).not.toBeInViewport({ ratio: 0.01 });
    await expect(shown(page, 3)).not.toBeInViewport({ ratio: 0.01 });
    expect(await page.locator(':root').evaluate(({ scrollWidth, clientWidth }) => scrollWidth - clientWidth)).toBe(0);
    await compositions(page).getByRole('button', { name: 'Previous slide' }).click();
    await expect(shown(page, 1)).toBeInViewport();
});

it('fills the column at full scale, narrows at medium and again at small, and sets each to its own side', async ({ page }) => {
    await visit(page);
    await showComposition(page, 1);

    const placed = await Promise.all(
        [1, 2, 3, 4, 5, 6, 7, 8, 9].map(async (position) => {
            const column = await frame(slide(page, position));
            const { left, width } = await frame(shown(page, position));
            const free = column.width - width;
            return { width, at: Math.round(free) === 0 ? 'fills' : Math.round(((left - column.left) / free) * 100) };
        }),
    );

    expect(placed.map(({ at }) => at)).toStrictEqual(['fills', 0, 0, 'fills', 50, 50, 'fills', 100, 100]);
    [0, 3, 6].forEach((first) => {
        const [full, medium, small] = placed.slice(first, first + 3).map(({ width }) => width);
        expect([small, medium, full]).toStrictEqual([small, medium, full].toSorted((one = 0, other = 0) => one - other));
        expect(new Set([small, medium, full]).size).toBe(3);
    });
});

(
    [
        { viewport: DESKTOP, arrangement: 'side by side at one height', beside: true },
        { viewport: PHONE, arrangement: 'one above the other', beside: false },
    ] as const
).forEach(({ viewport, arrangement, beside }) =>
    it(`sets a drawing and a photograph ${arrangement} at ${viewport.width} wide, each in the shape of its file`, ENGINES, async ({ page }) => {
        await visit(page, viewport);
        await compositions(page).getByRole('button', { name: 'Overview' }).click();
        await page.getByRole('option', { name: 'Composition 10' }).click();
        await showComposition(page, 10);

        await expect
            .poll(async () => {
                const [drawing, photograph] = await Promise.all([frame(slide(page, 10).getByRole('img', { name: 'harbour-section.png' })), frame(slide(page, 10).getByRole('img', { name: 'reading-room.png' }))]);
                return { beside: photograph.left >= drawing.right, beneath: photograph.top >= drawing.bottom, level: Math.round(drawing.height - photograph.height) === 0, shapes: [drawing, photograph].map(({ width, height }) => (width / height).toFixed(1)) };
            })
            .toStrictEqual({ beside, beneath: !beside, level: beside, shapes: ['1.6', '0.7'] });
    }),
);

it('scrolls the contact sheet to its last composition with Close in reach, and turns to the one picked', ENGINES, async ({ page }) => {
    await visit(page);
    await compositions(page).getByRole('button', { name: 'Overview' }).click();
    const contacts = page.getByRole('dialog', { name: 'Contact sheet' });
    const last = contacts.getByRole('option', { name: 'Composition 10' });
    await expect(contacts.getByRole('option', { name: 'Composition 01' })).toBeFocused();

    await last.scrollIntoViewIfNeeded();

    await expect(last).toBeInViewport({ ratio: 0.99 });
    await contacts.getByRole('button', { name: 'Close' }).click({ trial: true });
    await last.click();
    await expect(contacts).toBeHidden();
    await showComposition(page, 10);
});

// --- [VIEWER]

(
    [
        { viewport: DESKTOP, extent: 'with the page in view around it', bleeds: false },
        { viewport: PHONE, extent: 'over the whole page', bleeds: true },
    ] as const
).forEach(({ viewport, extent, bleeds }) =>
    it(`opens a photograph ${extent} at ${viewport.width} wide, takes focus, and gives it back on Escape`, ENGINES, async ({ page }) => {
        await visit(page, viewport);
        const expand = page.getByRole('main').getByRole('button', { name: 'Expand reading-room.png' }).first();
        await expand.click();
        const viewer = page.getByRole('dialog', { name: 'reading-room.png' });

        await viewer.getByRole('button', { name: 'Close' }).click({ trial: true });

        await expect(viewer.locator(':focus')).toHaveCount(1);
        const { left, top, right, bottom } = await frame(viewer);
        expect([left, top, viewport.width - right, viewport.height - bottom].every((margin) => Math.round(margin) === 0)).toBe(bleeds);
        await page.keyboard.press('Escape');
        await expect(viewer).toBeHidden();
        await expect(expand).toBeFocused();
    }),
);

it('fits a sheet in the viewer with its text under the pointer and nothing to scroll', ENGINES, async ({ page }) => {
    await openSheet(page);

    await sheet(page).getByText('Harbour section', { exact: true }).click({ trial: true });

    expect(
        await sheet(page)
            .getByRole('region', { name: 'Document' })
            .evaluate(({ scrollWidth, clientWidth, scrollHeight, clientHeight }) => [scrollWidth - clientWidth, scrollHeight - clientHeight]),
    ).toStrictEqual([0, 0]);
});

it('opens a link of a sheet in a page of its own, and keeps the sheet open', ENGINES, async ({ page, context }) => {
    await context.route('https://example.com/harbour', (route) => route.fulfill({ body: 'Harbour' }));
    await openSheet(page);

    const [opened] = await Promise.all([context.waitForEvent('page'), sheet(page).locator('a[href="https://example.com/harbour"]').click()]);

    await expect(opened).toHaveURL('https://example.com/harbour');
    await expect(sheet(page)).toBeVisible();
});

it('opens the search of a sheet by its shortcut, ready to type in', ENGINES, async ({ page }) => {
    await openSheet(page);
    await sheet(page).getByText('Harbour section', { exact: true }).waitFor();

    await page.keyboard.press((await page.evaluate(() => navigator.userAgent.includes('Mac'))) ? 'Meta+f' : 'Control+f');

    await expect(sheet(page).getByRole('button', { name: 'Find', pressed: true })).toBeVisible();
    await expect(sheet(page).getByRole('textbox').or(sheet(page).getByRole('searchbox')).and(page.locator(':focus'))).toHaveCount(1);
});

it('moves a zoomed sheet under a dragging pointer with Pan on, and leaves the page where it was', ENGINES, async ({ page }) => {
    await openSheet(page);
    const drawing = sheet(page).getByRole('region', { name: 'Document' });
    const room = () => drawing.evaluate(({ scrollWidth, clientWidth, scrollHeight, clientHeight }) => Math.min(scrollWidth - clientWidth, scrollHeight - clientHeight));
    await sheet(page).getByText('Harbour section', { exact: true }).waitFor();
    await sheet(page).getByRole('button', { name: 'Fit width' }).click();
    await sheet(page).getByRole('button', { name: 'Zoom in' }).click();
    await expect.poll(room).toBeGreaterThanOrEqual(30);
    await sheet(page).getByRole('button', { name: 'Pan' }).click();
    await expect(sheet(page).getByRole('button', { name: 'Pan', pressed: true })).toBeVisible();
    const read = () => drawing.evaluate(({ scrollLeft, scrollTop }) => ({ left: Math.round(scrollLeft), top: Math.round(scrollTop), page: Math.round(scrollY) }));
    const before = await read();
    const { left, top, width, height } = await frame(drawing);

    await page.mouse.move(left + width / 2, top + height / 2);
    await page.mouse.down();
    await page.mouse.move(left + width / 2 - 20, top + height / 2 - 25, { steps: 4 });
    await page.mouse.up();

    await expect.poll(read).toStrictEqual({ left: before.left + 20, top: before.top + 25, page: before.page });
    await expect(drawing).toHaveCSS('touch-action', 'none');
});

([0, 1, 2, 3, 4, 5] as const).forEach((wait) =>
    it(`opens a sheet pressed ${wait} frames after the scroll that brings it into view, and keeps it open`, { tag: ['@engines', '@webkit'] }, async ({ page }) => {
        await visit(page);

        await page.getByRole('button', { name: 'Expand drawing-set.pdf · Sheet 1 of 1' }).evaluate((button: HTMLButtonElement, count) => {
            const press = (left: number): void => {
                (left === 0 ? () => button.click() : () => requestAnimationFrame(() => press(left - 1)))();
            };
            button.scrollIntoView({ behavior: 'instant', block: 'center' });
            press(count);
        }, wait);

        await expect(sheet(page).getByText('Harbour section', { exact: true })).toBeVisible();
        await expect(page).toHaveURL(/[&?]picture=/v);
    }),
);

it('says that an enlarged sheet is loading, why it failed, and opens it on a second try', { tag: ['@engines', '@webkit'] }, async ({ page, problems }) => {
    const file = `**/api/assets/${publication.library.drawings.asset.id}`;
    const waiting = Promise.withResolvers<undefined>();
    problems.expect(/^GET .*\/api\/assets\//v);
    await page.goto('/');
    await page.route(file, (route) => waiting.promise.then(() => route.abort('connectionreset')));

    await page.getByRole('button', { name: 'Expand drawing-set.pdf · Sheet 1 of 1' }).click();

    await expect(sheet(page).getByText('Loading…')).toBeVisible();
    waiting.resolve(undefined);
    await expect(sheet(page).getByText('PDF failed to load')).toBeVisible();
    await page.unroute(file);
    await sheet(page).getByRole('button', { name: 'Retry' }).click();
    await expect(sheet(page).getByText('Harbour section', { exact: true })).toBeVisible();
});
