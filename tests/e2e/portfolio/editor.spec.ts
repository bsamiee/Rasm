import { AxeBuilder } from '@axe-core/playwright';
import { expect, type Page } from '@playwright/test';
import { Accessibility } from '@rasm/testing/web/accessibility';
import { portfolio } from '#/fixtures';
import { Rendering } from '#/rendering';
import { Published } from '#/served';

// --- [CONSTANTS] -----------------------------------------------------------------------

const EDITING = '/?edit=true';
const UNREVISED = { 'if-match': '"0"' } as const;
const [PLACED] = Rendering.content.files;
const SPARE = { asset: { ...PLACED.asset, id: 'c3d4e5f6-a7b8-4c9d-8e0f-2a3b4c5d6e7f', name: 'spare-section.png' }, bytes: PLACED.bytes } as const;
const OWNED = { ...Published.OWNER, ...Published.SAME_ORIGIN } as const;
const TWO = {
    files: [],
    portfolio: {
        entries: [
            { id: '7f1c2a4e-3b5d-4c6e-8f90-1a2b3c4d5e6f', kind: 'project', title: 'Harbour Library' },
            { id: '0a9b8c7d-6e5f-4a3b-9c2d-1e0f9a8b7c6d', kind: 'study', title: 'Timber Joints' },
        ],
    },
} as const;

// --- [OPERATIONS] ----------------------------------------------------------------------

const editing = (owner: Page) => owner.getByRole('dialog', { name: /Portfolio editor/u });

const entries = (owner: Page) => editing(owner).getByRole('list', { name: 'Projects and studies' });

const chapters = (page: Page) => page.getByRole('heading', { level: 3 });

const offered = async (shown: Page) => [await shown.getByRole('link', { name: 'Owner sign-in' }).count(), await shown.getByRole('link', { name: 'Sign out' }).count(), await shown.getByRole('button', { name: 'Edit portfolio' }).count()];

// --- [COMPOSITION] ---------------------------------------------------------------------

const blank = portfolio.extend<{ readonly blank: void }>({ blank: [({ site: { reset } }, use) => reset().then(use), { auto: true }] });

blank('offers a visitor the owner sign-in, a signed-in guest only sign-out, and the owner the editor', async ({ page, owner, browser, baseURL }) => {
    await using signed = await browser.newContext({ extraHTTPHeaders: Published.GUEST, ...(baseURL !== undefined && { baseURL }) });
    const guest = await signed.newPage();
    await page.goto('/');
    await guest.goto('/');
    await owner.goto('/');
    expect({ visitor: await offered(page), guest: await offered(guest), owner: await offered(owner) }).toStrictEqual({ visitor: [1, 0, 0], guest: [0, 1, 0], owner: [0, 0, 1] });
});

blank('opens the editor for the owner who follows the sign-in link a visitor is offered', async ({ page, owner }) => {
    await page.goto('/');
    await owner.goto(await page.getByRole('link', { name: 'Owner sign-in' }).evaluate((link: HTMLAnchorElement) => link.href));
    await expect(editing(owner)).toBeVisible();
});

blank('answers the draft only to the owner, and refuses the owner a write another site sends', async ({ request }) => {
    const read = (identity: Record<string, string>) => request.get('/api/draft', { headers: identity }).then((response) => response.status());
    const written = (fetchSite: Record<string, string>) => request.put('/api/draft', { headers: { ...Published.OWNER, ...UNREVISED, ...fetchSite }, data: {} }).then((response) => response.status());
    expect({ visitor: await read({}), guest: await read(Published.GUEST), owner: await read(Published.OWNER), crossSite: await written({ 'sec-fetch-site': 'cross-site' }), sameOrigin: await written(Published.SAME_ORIGIN) }).toStrictEqual({
        visitor: 401,
        guest: 403,
        owner: 200,
        crossSite: 403,
        sameOrigin: 204,
    });
});

blank('keeps a saved draft with the owner across a reload while visitors see no work', async ({ page, owner }) => {
    await owner.goto(EDITING);
    await editing(owner).getByRole('button', { name: 'New project' }).click();
    await editing(owner).getByRole('textbox', { name: 'Title' }).fill('Harbour Library');
    await editing(owner).getByRole('button', { name: 'Save draft' }).click();
    await expect(editing(owner).getByText('Draft saved. Published work unchanged')).toBeVisible();
    await page.goto('/');
    await expect(page.getByRole('heading', { name: 'No work published yet' })).toBeVisible();
    await owner.reload();
    await expect(entries(owner).getByRole('button', { name: /^Harbour Library/u })).toBeVisible();
});

blank('saves an untitled entry as a draft, refuses to publish it, and moves to its title from the issue it names', async ({ page, owner }) => {
    await owner.goto(EDITING);
    await editing(owner).getByRole('button', { name: 'New project' }).click();
    await editing(owner).getByRole('button', { name: 'Back to entries' }).click();
    await editing(owner).getByRole('button', { name: 'Save draft' }).click();
    await expect(editing(owner).getByText('Draft saved. Published work unchanged')).toBeVisible();
    await editing(owner).getByRole('button', { name: 'Publish', exact: true }).click();
    const issue = editing(owner)
        .getByRole('alert')
        .getByRole('button', { name: /Title required to publish/u });
    await expect(issue).toBeVisible();
    await page.goto('/');
    await expect(page.getByRole('heading', { name: 'No work published yet' })).toBeVisible();
    await issue.click();
    await expect(editing(owner).getByRole('textbox', { name: 'Title' })).toBeFocused();
});

blank('previews an unsaved draft on the page, and returns to the published page', async ({ owner }) => {
    await owner.goto(EDITING);
    await editing(owner).getByRole('button', { name: 'New project' }).click();
    await editing(owner).getByRole('textbox', { name: 'Title' }).fill('Harbour Library');
    await editing(owner).getByRole('button', { name: 'Preview draft' }).click();
    await expect(owner.getByText('Private draft preview')).toBeVisible();
    await expect(chapters(owner)).toHaveText(['Harbour Library']);
    await owner.getByRole('button', { name: 'Return to published' }).click();
    await expect(owner.getByRole('heading', { name: 'No work published yet' })).toBeVisible();
    await expect(owner.getByText('Private draft preview')).toBeHidden();
});

blank('publishes a draft to the page of the owner at once and of a visitor on the next load', async ({ page, owner }) => {
    await owner.goto(EDITING);
    await editing(owner).getByRole('button', { name: 'New project' }).click();
    await editing(owner).getByRole('textbox', { name: 'Title' }).fill('Harbour Library');
    await editing(owner).getByRole('button', { name: 'Publish', exact: true }).click();
    await expect(editing(owner).getByText('Draft saved and published')).toBeVisible();
    await editing(owner).getByRole('button', { name: 'Close', exact: true }).click();
    await expect(chapters(owner)).toHaveText(['Harbour Library']);
    await page.goto('/');
    await expect(chapters(page)).toHaveText(['Harbour Library']);
});

blank('serves the published site with its landmarks and no WCAG A or AA violation', async ({ page, site }) => {
    await site.publish(Rendering.content);
    await page.goto('/');
    await expect(page.getByRole('main').getByRole('heading', { level: 1 })).toBeVisible();
    await expect(page.getByRole('heading', { level: 2, name: 'Projects and studies' })).toBeVisible();
    await expect(page.getByRole('banner')).toBeVisible();
    await expect(page.getByRole('contentinfo')).toBeVisible();
    const { violations } = await new AxeBuilder({ page }).withTags([...Accessibility.tags]).analyze();
    expect(violations.map(({ id, nodes }) => ({ id, targets: nodes.map(({ target }) => target) }))).toEqual([]);
});

blank('removes an entry from the published page once its removal is published', async ({ page, owner, site }) => {
    await site.publish(TWO);
    await owner.goto(EDITING);
    await entries(owner).getByRole('listitem').filter({ hasText: 'Timber Joints' }).getByRole('button', { name: 'Remove entry' }).click();
    await owner.getByRole('alertdialog').getByRole('button', { name: 'Remove entry' }).click();
    await editing(owner).getByRole('button', { name: 'Publish', exact: true }).click();
    await expect(editing(owner).getByText('Draft saved and published')).toBeVisible();
    await page.goto('/');
    await expect(chapters(page)).toHaveText(['Harbour Library']);
});

blank('keeps edits when another tab saved a newer draft, and saves them over it on request', async ({ owner, request }) => {
    await owner.goto(EDITING);
    await editing(owner).getByRole('button', { name: 'New project' }).click();
    await editing(owner).getByRole('textbox', { name: 'Title' }).fill('Harbour Library');
    expect(await request.put('/api/draft', { headers: { ...OWNED, ...UNREVISED }, data: { name: 'Second tab' } }).then((response) => response.status())).toBe(204);
    await editing(owner).getByRole('button', { name: 'Save draft' }).click();
    await expect(editing(owner).getByRole('alert')).toContainText('Draft revision 1 saved in another tab');
    await expect(editing(owner).getByRole('textbox', { name: 'Title' })).toHaveValue('Harbour Library');
    await editing(owner).getByRole('button', { name: 'Replace newer draft' }).click();
    await owner.getByRole('alertdialog').getByRole('button', { name: 'Replace newer draft' }).click();
    await expect(editing(owner).getByText('Draft saved. Published work unchanged')).toBeVisible();
    const stored: unknown = await request.get('/api/draft', { headers: Published.OWNER }).then((response) => response.json());
    expect(stored).toMatchObject({ portfolio: { entries: [{ title: 'Harbour Library' }] } });
    expect(stored).not.toHaveProperty('portfolio.name');
});

blank('deletes a library file no work places, and refuses to delete a file the published page places', async ({ site, request }) => {
    await site.publish({ files: [...Rendering.content.files, SPARE], portfolio: Rendering.content.portfolio });
    const deleted = (id: string) => request.delete(`/api/assets/${id}`, { headers: OWNED }).then((response) => response.status());
    const read = (id: string) => request.get(`/api/assets/${id}`, { headers: Published.OWNER }).then((response) => response.status());
    expect({ placed: await deleted(PLACED.asset.id), spare: await deleted(SPARE.asset.id), kept: await read(PLACED.asset.id), gone: await read(SPARE.asset.id) }).toStrictEqual({ placed: 409, spare: 204, kept: 200, gone: 404 });
});

blank('lists an upload that never finished for recovery, and removes it once discarded', async ({ request }) => {
    const listed = (): Promise<unknown> => request.get('/api/assets/recovery', { headers: Published.OWNER }).then((response) => response.json());
    const discarded = () => request.post(`/api/assets/${SPARE.asset.id}/discard`, { headers: OWNED }).then((response) => response.status());
    expect({ begun: await request.post('/api/assets', { headers: OWNED, data: SPARE.asset }).then((response) => response.status()), before: await listed(), discarded: await discarded(), after: await listed(), again: await discarded() }).toStrictEqual({
        begun: 200,
        before: [{ id: SPARE.asset.id, name: 'spare-section.png', status: 'incomplete' }],
        discarded: 204,
        after: [],
        again: 404,
    });
});
