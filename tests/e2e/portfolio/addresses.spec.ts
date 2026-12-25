import { expect, type Page } from '@playwright/test';
import { it } from '#/test';

// --- [VALUES] --------------------------------------------------------------------------

const projects = { harbour: '7f1c2a4e-3b5d-4c6e-8f90-1a2b3c4d5e6f', timber: '0a9b8c7d-6e5f-4a3b-9c2d-1e0f9a8b7c6d', quay: '3c1f0e52-8a47-4d19-b6c3-2e5d7a9f1b04', tide: '9d2e4b61-5f38-4c07-a1d4-6b8c0e2f3a15', removed: 'b7c8d9e0-f1a2-4b3c-8d4e-5f6a7b8c9d0e' } as const;
const compositions = { second: '4c0d1e2f-5a6b-4c7d-8e9f-000000000001', fourth: '4c0d1e2f-5a6b-4c7d-8e9f-000000000010', fifth: '4c0d1e2f-5a6b-4c7d-8e9f-000000000011' } as const;
const ENGINES = { tag: '@engines' } as const;

// --- [OPERATIONS] ----------------------------------------------------------------------

const place = (page: Page) =>
    page.getByRole('heading', { name: 'Quay Pavilion' }).evaluate((heading) => {
        const { top } = heading.getBoundingClientRect();
        return { address: location.pathname + location.search + location.hash, arrived: top >= 0 && top < innerHeight / 2, top: scrollY === 0 };
    });

const index = (page: Page) => page.getByRole('navigation', { name: 'Work index' });
const editing = (owner: Page) => owner.getByRole('dialog', { name: /Portfolio editor/v });

// --- [TESTS] ---------------------------------------------------------------------------

it('tells a reader without scripts what each address holds, in its status, title, description and picture', async ({ browser, app, problems }) => {
    problems.expect(/^GET .*\.js csp$/v);
    problems.expect(/^GET .*\/works\/harbour 404$/v);
    problems.expect(new RegExp(`^GET .*project=${projects.removed} 404$`, 'v'));
    await using context = await browser.newContext({ baseURL: app.origin, javaScriptEnabled: false });
    const reader = await context.newPage();
    const says = async (address: string) => {
        const response = await reader.goto(address);
        return reader.evaluate((status) => {
            const content = (selector: string) => document.querySelector(selector)?.getAttribute('content') ?? null;
            return {
                status,
                title: document.title,
                shared: content('meta[property="og:title"]'),
                description: content('meta[name="description"]'),
                picture: content('meta[property="og:image"]')?.replace(location.origin, '') ?? null,
                canonical: document.querySelector('link[rel="canonical"]')?.getAttribute('href')?.replace(location.origin, '') ?? null,
            };
        }, response?.status() ?? null);
    };
    const [section, room, panorama] = app.content.files.map(({ asset }) => `/api/assets/${asset.id}`);
    const introduction = 'Housing, civic buildings, and studies of timber construction.';

    expect({
        site: await says('/'),
        cover: await says(`/?project=${projects.tide}`),
        composition: await says(`/?project=${projects.harbour}&composition=${compositions.fourth}&edit=true`),
        bare: await says(`/?project=${projects.timber}`),
        removed: await says(`/?project=${projects.removed}`),
        unknown: await says('/works/harbour'),
    }).toStrictEqual({
        site: { status: 200, title: 'Studio Rasm · Architecture', shared: 'Studio Rasm · Architecture', description: introduction, picture: room, canonical: '/' },
        cover: { status: 200, title: 'Tide Archive · Studio Rasm', shared: 'Tide Archive · Studio Rasm', description: introduction, picture: section, canonical: `/?project=${projects.tide}` },
        composition: { status: 200, title: 'Harbour Library · Studio Rasm', shared: 'Harbour Library · Studio Rasm', description: introduction, picture: panorama, canonical: `/?project=${projects.harbour}` },
        bare: { status: 200, title: 'Timber Joints · Studio Rasm', shared: 'Timber Joints · Studio Rasm', description: introduction, picture: room, canonical: `/?project=${projects.timber}` },
        removed: { status: 404, title: 'Studio Rasm · Architecture', shared: 'Studio Rasm · Architecture', description: introduction, picture: room, canonical: '/' },
        unknown: { status: 404, title: 'Page not found · Studio Rasm', shared: null, description: introduction, picture: null, canonical: null },
    });
});

(
    [
        { link: 'the address of a project', from: `/?project=${projects.quay}` },
        { link: 'a link of the index', from: `/?project=${projects.quay}#entry-${projects.quay}` },
        { link: 'a link to an entry from before', from: `/#entry-${projects.quay}` },
        { link: 'an address with a composition nobody can read', from: `/?project=${projects.quay}&composition=not-an-id` },
    ] as const
).forEach(({ link, from }) =>
    it(`lands on the project of ${link}, under its own address`, ENGINES, async ({ page }) => {
        await page.goto(from);
        await expect.poll(() => place(page)).toStrictEqual({ address: `/?project=${projects.quay}`, arrived: true, top: false });
    }),
);

(
    [
        { link: 'an address', from: `/?project=${projects.harbour}&composition=${compositions.fifth}` },
        { link: 'a link from before', from: `/#project=${projects.harbour}&composition=${compositions.fifth}` },
    ] as const
).forEach(({ link, from }) =>
    it(`shows the composition of ${link}`, async ({ page }) => {
        await page.goto(from);
        await expect(page.getByRole('region', { name: 'Harbour Library compositions' }).locator('[data-slide]:not([inert])')).toHaveAttribute('aria-label', '5 of 10');
        await expect(page).toHaveURL(`/?project=${projects.harbour}&composition=${compositions.fifth}`);
    }),
);

it('goes back, forward and over a reload to the place and composition of each address', ENGINES, async ({ page }) => {
    await page.setViewportSize({ width: 1280, height: 900 });
    const carousel = page.getByRole('region', { name: 'Harbour Library compositions' });
    const shown = carousel.locator('[data-slide]:not([inert])');
    await page.goto('/');
    await index(page).getByRole('link', { name: 'Harbour Library' }).click();
    await expect(page.getByRole('heading', { name: 'Harbour Library' })).toBeFocused();
    await expect(page).toHaveTitle('Harbour Library · Studio Rasm');
    await carousel.getByRole('button', { name: 'Next slide' }).click();
    await expect(shown).toHaveAttribute('aria-label', '2 of 10');
    await index(page).getByRole('link', { name: 'Quay Pavilion' }).click();
    await expect.poll(() => place(page)).toStrictEqual({ address: `/?project=${projects.quay}`, arrived: true, top: false });

    await page.reload();
    await expect(index(page).locator('[aria-current="location"]')).toHaveCount(1);
    expect(await place(page)).toStrictEqual({ address: `/?project=${projects.quay}`, arrived: true, top: false });
    await page.goBack();
    await expect(page).toHaveURL(`/?project=${projects.harbour}&composition=${compositions.second}`);
    await expect(shown).toHaveAttribute('aria-label', '2 of 10');
    await expect.poll(() => place(page).then(({ arrived }) => arrived)).toBe(false);
    await page.goBack();
    await expect(shown).toHaveAttribute('aria-label', '1 of 10');
    await page.goBack();
    await expect.poll(() => place(page).then(({ address, top }) => ({ address, top }))).toStrictEqual({ address: '/', top: true });
    await page.goForward();
    await expect(page).toHaveURL(`/?project=${projects.harbour}`);
});

it('names in a link of the index the project it leads to, and the composition last shown there', async ({ page }) => {
    await page.goto('/');
    await page.getByRole('region', { name: 'Harbour Library compositions' }).getByRole('button', { name: 'Next slide' }).click();
    await expect(page).toHaveURL(`/?project=${projects.harbour}&composition=${compositions.second}`);
    const [harbour, timber] = await Promise.all(['Harbour Library', 'Timber Joints'].map((name) => index(page).getByRole('link', { name }).getAttribute('href')));

    expect({ harbour, timber }).toStrictEqual({ harbour: `/?project=${projects.harbour}&composition=${compositions.second}#entry-${projects.harbour}`, timber: `/?project=${projects.timber}#entry-${projects.timber}` });
});

it('says that a project of an old link is not published, and leads to the work', async ({ page, problems }) => {
    problems.expect(/^GET .* 404$/v);
    await page.goto(`/?project=${projects.removed}`);
    const notice = page.getByText('This project is not published');
    await expect(notice).toBeVisible();
    await page.getByRole('link', { name: 'View work' }).first().click();
    await expect(notice).toBeHidden();
    await expect(page.getByRole('region', { name: 'Projects and studies' })).toBeFocused();
});

it('leads from an unknown address to the work without loading the site again', async ({ page, problems }) => {
    problems.expect(/^GET .* 404$/v);
    await page.goto('/works/harbour');
    await expect(page.getByRole('heading', { level: 1, name: 'Page not found' })).toBeVisible();
    await page.evaluate(() => Object.assign(globalThis, { kept: true }));
    await page.getByRole('link', { name: 'See the work' }).click();
    await expect(page.getByRole('heading', { name: 'Harbour Library' })).toBeVisible();
    expect(await page.evaluate(() => 'kept' in globalThis)).toBe(true);
});

it('moves focus past the header by the skip link', ENGINES, async ({ page }) => {
    await page.goto('/');
    await expect(page.getByRole('radiogroup', { name: 'Appearance' })).toBeAttached();
    await page.keyboard.press('Tab');
    await expect(page.getByRole('link', { name: 'Skip to content' })).toBeFocused();
    await expect(page.locator(`[part~='Tooltip-popup']`)).toBeHidden();
    await page.keyboard.press('Enter');
    await expect(page.getByRole('main')).toBeFocused();
});

it('moves focus past the header by the skip link pressed before the page has started', ENGINES, async ({ page }) => {
    await page.addInitScript(() => {
        const listen = document.addEventListener.bind(document);
        Object.assign(document, {
            addEventListener: (...registration: Parameters<typeof listen>) => {
                listen(...registration);
                (registration[0] === 'submit' && Reflect.deleteProperty(document, 'addEventListener') ? document.querySelector<HTMLAnchorElement>('[data-skip-link]') : null)?.click();
            },
        });
    });

    await page.goto('/');

    await expect(page.getByRole('main')).toBeFocused();
});

it('keeps the page whole, its links working and its drawings open without what Safari 18.2 and Firefox 133 lack', ENGINES, async ({ page }) => {
    await page.addInitScript(() => {
        const late: readonly (readonly [object, readonly string[]])[] = [
            [globalThis, ['navigation', 'CloseWatcher', 'cookieStore', 'scheduler', 'Temporal', 'DisposableStack', 'AsyncDisposableStack', 'SuppressedError']],
            [Document.prototype, ['startViewTransition', 'moveBefore']],
            [Element.prototype, ['moveBefore']],
            [DocumentFragment.prototype, ['moveBefore']],
            [Iterator.prototype, ['drop', 'every', 'filter', 'find', 'flatMap', 'forEach', 'map', 'reduce', 'some', 'take', 'toArray']],
            [Map.prototype, ['getOrInsert', 'getOrInsertComputed']],
            [WeakMap.prototype, ['getOrInsert', 'getOrInsertComputed']],
            [Intl, ['DurationFormat']],
            [Promise, ['try']],
            [Error, ['captureStackTrace']],
            [Math, ['sumPrecise']],
        ];
        late.forEach(([holder, names]) =>
            names.forEach((name) => {
                Reflect.deleteProperty(holder, name);
            }),
        );
    });
    await page.setViewportSize({ width: 1280, height: 900 });
    await page.goto(`/?project=${projects.quay}`);
    expect(await page.evaluate(() => ['navigation' in globalThis, 'toArray' in Iterator.prototype, 'try' in Promise])).toStrictEqual([false, false, false]);
    await expect(page.getByRole('radiogroup', { name: 'Appearance' })).toBeAttached();
    await expect(page.getByRole('heading', { level: 3 })).toHaveText(['Harbour Library', 'Timber Joints', 'Quay Pavilion', 'Tide Archive']);
    await expect(page.getByRole('heading', { name: 'Quay Pavilion' })).toBeInViewport();
    await page.getByRole('button', { name: 'Expand drawing-set.pdf · Sheet 1 of 1' }).click();
    const viewer = page.getByRole('dialog', { name: 'drawing-set.pdf' });
    await expect(viewer.getByText('Harbour section', { exact: true })).toBeVisible();
    await viewer.getByRole('button', { name: 'Close' }).click();
    await index(page).getByRole('link', { name: 'Harbour Library' }).click();
    await expect(page.getByRole('heading', { name: 'Harbour Library' })).toBeFocused();
    await expect(page).toHaveURL(`/?project=${projects.harbour}`);
});

it('says which entry failed in its own place, keeps the others, and still leads to it from the index', ENGINES, async ({ page }) => {
    await page.addInitScript((failing) => {
        IntersectionObserver.prototype.observe = new Proxy(IntersectionObserver.prototype.observe, { apply: (observe, observer, [target]: [Element]) => observe.call(target.id === failing ? null : observer, target) });
    }, `entry-${projects.timber}`);
    await page.setViewportSize({ width: 1280, height: 900 });
    await page.goto('/');
    await expect(page.getByRole('alert')).toHaveText(['This entry could not be shown']);
    await expect(page.getByRole('heading', { level: 3 })).toHaveText(['Harbour Library', 'Timber Joints', 'Quay Pavilion', 'Tide Archive']);
    await index(page).getByRole('link', { name: 'Timber Joints' }).click();
    await expect(page.getByRole('heading', { name: 'Timber Joints' })).toBeFocused();
});

it('closes the editor on Back, and takes it out of the address when it closes', async ({ owner }) => {
    await owner.goto('/');
    const opener = owner.getByRole('button', { name: 'Edit portfolio' });
    await opener.click();
    await expect(editing(owner)).toBeVisible();
    await expect(owner).toHaveURL('/?edit=true');
    await owner.goBack();
    await expect(editing(owner)).toBeHidden();
    await expect(owner).toHaveURL('/');
    await opener.click();
    await editing(owner).getByRole('button', { name: 'Close', exact: true }).click();
    await expect(owner).toHaveURL('/');
    await owner.goBack();
    await expect(owner).toHaveURL('about:blank');

    await owner.goto('/?edit=true');
    await editing(owner).getByRole('button', { name: 'Close', exact: true }).click();
    await expect(owner).toHaveURL('/');
    await expect(opener).toBeFocused();
    await owner.reload();
    await expect(opener).toBeVisible();
    await expect(editing(owner)).toBeHidden();
});

it('closes the contact sheet on Back, opens it from its address, and leaves no step behind once it closes', { tag: ['@engines', '@webkit'] }, async ({ page }) => {
    await page.setViewportSize({ width: 1280, height: 900 });
    await page.goto('/');
    await page.goto(`/?project=${projects.harbour}`);
    const sheet = page.getByRole('dialog', { name: 'Contact sheet' });
    const opener = page.getByRole('region', { name: 'Harbour Library compositions' }).getByRole('button', { name: 'Overview' });
    const close = sheet.getByRole('button', { name: 'Close' });
    await opener.click();
    await expect(sheet).toBeVisible();
    await expect(page).toHaveURL(/overview=true/v);
    await page.goBack();
    await expect(sheet).toBeHidden();
    await expect(opener).toBeFocused();
    await expect(page).not.toHaveURL(/overview/v);

    await opener.click();
    await close.click();
    await expect(sheet).toBeHidden();
    await expect(page).not.toHaveURL(/overview/v);
    await page.goBack();
    await expect(page).toHaveURL('/');

    await page.goto(`/?project=${projects.harbour}&overview=true`);
    await expect(sheet).toBeVisible();
    await sheet.getByRole('option', { name: 'Composition 02' }).click();
    await expect(sheet).toBeHidden();
    await expect(page).toHaveURL(`/?project=${projects.harbour}&composition=${compositions.second}`);
});

it('loads the contact sheet again on Retry, and offers the whole page once that fails too', ENGINES, async ({ page, problems }) => {
    const chunk = /\/assets\/contact-sheet-[^\/]+\.js/v;
    problems.expect(chunk);
    await page.goto(`/?project=${projects.harbour}`);
    await page.route(chunk, (route) => route.abort());
    const failure = page.getByRole('alert');
    await page.getByRole('region', { name: 'Harbour Library compositions' }).getByRole('button', { name: 'Overview' }).click();
    await expect(failure).toContainText('Contact sheet failed to load');
    await page.goBack();
    await expect(failure).toBeHidden();
    await page.goForward();
    await failure.getByRole('button', { name: 'Retry' }).click();
    await expect(failure.getByRole('link', { name: 'Load page again' })).toBeVisible();
    await page.unroute(chunk);
    await failure.getByRole('link', { name: 'Load page again' }).click();
    await expect(page.getByRole('dialog', { name: 'Contact sheet' })).toBeVisible();
});

it('closes an open picture on Back, opens it from its address, and takes it out of the address when it closes', { tag: ['@engines', '@webkit'] }, async ({ page }) => {
    await page.setViewportSize({ width: 1280, height: 900 });
    await page.goto('/');
    await page.goto(`/?project=${projects.quay}`);
    const sheet = page.getByRole('dialog', { name: 'drawing-set.pdf' });
    const opener = page.getByRole('button', { name: 'Expand drawing-set.pdf · Sheet 1 of 1' });
    await opener.click();
    await expect(sheet).toBeVisible();
    await expect(page).toHaveURL(/picture=first/v);
    await page.goBack();
    await expect(sheet).toBeHidden();
    await expect(opener).toBeFocused();
    await expect(page).not.toHaveURL(/picture/v);

    await opener.click();
    await sheet.getByRole('button', { name: 'Close' }).click();
    await expect(sheet).toBeHidden();
    await page.goBack();
    await expect(page).toHaveURL('/');

    await page.goto('/?picture=hero');
    const hero = page.getByRole('dialog', { name: 'reading-room.png' });
    await expect(hero).toBeVisible();
    await hero.getByRole('button', { name: 'Close' }).click();
    await expect(hero).toBeHidden();
    await expect(page).toHaveURL('/');
});

it('opens a picture in its viewer on Retry, after the script of the viewer failed to load once', ENGINES, async ({ page, problems }) => {
    const chunk = /\/assets\/image-viewer-[^\/]+\.js/v;
    problems.expect(chunk);
    await page.goto('/');
    await page.route(chunk, (route) => route.abort());
    await page.getByRole('main').getByRole('button', { name: 'Expand reading-room.png' }).first().click();
    const viewer = page.getByRole('dialog', { name: 'reading-room.png' });
    await expect(viewer.getByText('Viewer failed to load')).toBeVisible();
    await page.unroute(chunk);
    await viewer.getByRole('button', { name: 'Retry' }).click();
    await expect(viewer.getByRole('button', { name: 'Zoom in' })).toBeVisible();
});
