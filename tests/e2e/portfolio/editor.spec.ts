import { Buffer } from 'node:buffer';
import { expect, type Page } from '@playwright/test';
import { scanAccessibility } from '@rasm/testing/web/scan-accessibility';
import { parseMetadata, writeMetadata } from '@uswriting/exiftool';
import { Schema } from 'effect';
import { portfolio } from '#/portfolio';

// --- [VALUES] --------------------------------------------------------------------------

const EDITING = '/?edit=true';
const UNREVISED = { 'if-match': '"0"' } as const;

// --- [OPERATIONS] ----------------------------------------------------------------------

const editing = (owner: Page) => owner.getByRole('dialog', { name: /Portfolio editor/v });

const entries = (owner: Page) => editing(owner).getByRole('list', { name: 'Projects and studies' });

const decodeUpload = Schema.decodeUnknownSync(Schema.Struct({ id: Schema.String, renditions: Schema.NonEmptyArray(Schema.Struct({ width: Schema.Finite })) }));

const chapters = (page: Page) => page.getByRole('heading', { level: 3 });

// --- [FIXTURES] ------------------------------------------------------------------------

const SPARE = { id: 'c3d4e5f6-a7b8-4c9d-8e0f-2a3b4c5d6e7f', name: 'spare-section.png' } as const;

const blank = portfolio.extend<{ readonly blank: void }>({ blank: [({ site: { reset } }, use) => reset().then(use), { auto: true }] });

// --- [TESTS] ---------------------------------------------------------------------------

blank('offers each identity its own action and opens the editor when the owner follows the visitor sign-in', async ({ page, owner, browser, site }) => {
    await using signed = await browser.newContext({ extraHTTPHeaders: site.headers.guest, baseURL: site.origin });
    const guest = await signed.newPage();
    await Promise.all([page, guest, owner].map((visitor) => visitor.goto('/')));
    await Promise.all(
        (
            [
                [page, 'Owner sign-in'],
                [guest, 'Sign out'],
                [owner, 'Edit portfolio'],
            ] as const
        ).map(([visitor, label]) => expect(visitor.getByRole('link', { name: /^(?:Owner sign-in|Sign out)$/v }).or(visitor.getByRole('button', { name: 'Edit portfolio' }))).toHaveText([label])),
    );
    await owner.goto(await page.getByRole('link', { name: 'Owner sign-in' }).evaluate((link: HTMLAnchorElement) => link.href));
    await expect(editing(owner)).toBeVisible();
});

blank('answers the draft only to the owner, and refuses the owner a write another site sends', async ({ request, site: { headers } }) => {
    const read = (identity: Record<string, string>) => request.get('/api/draft', { headers: identity }).then((response) => response.status());
    const written = (fetchSite: Record<string, string>) => request.put('/api/draft', { headers: { ...headers.owner, ...UNREVISED, ...fetchSite }, data: {} }).then((response) => response.status());
    expect({ visitor: await read({}), guest: await read(headers.guest), owner: await read(headers.owner), crossSite: await written({ 'sec-fetch-site': 'cross-site' }), sameOrigin: await written(headers.sameOrigin) }).toStrictEqual({ visitor: 401, guest: 403, owner: 200, crossSite: 403, sameOrigin: 204 });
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
    await expect(entries(owner).getByRole('button', { name: /^Harbour Library/v })).toBeVisible();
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
        .getByRole('button', { name: /Title required to publish/v });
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
    await site.publish(site.content);
    await page.goto('/');
    await expect(page.getByRole('main').getByRole('heading', { level: 1 })).toBeVisible();
    await expect(page.getByRole('heading', { level: 2, name: 'Projects and studies' })).toBeVisible();
    await expect(page.getByRole('banner')).toBeVisible();
    await expect(page.getByRole('contentinfo')).toBeVisible();
    expect(await scanAccessibility(page.locator(':root'))).toStrictEqual([]);
});

blank('removes an entry from the published page once its removal is published', async ({ page, owner, site }) => {
    const [kept, removed] = site.content.portfolio.entries;
    await site.publish({ files: [], portfolio: { entries: [kept, removed].map(({ id, kind, title }) => ({ id, kind, title })) } });
    await owner.goto(EDITING);
    await entries(owner).getByRole('listitem').filter({ hasText: removed.title }).getByRole('button', { name: 'Remove entry' }).click();
    await owner.getByRole('alertdialog').getByRole('button', { name: 'Remove entry' }).click();
    await editing(owner).getByRole('button', { name: 'Publish', exact: true }).click();
    await expect(editing(owner).getByText('Draft saved and published')).toBeVisible();
    await page.goto('/');
    await expect(chapters(page)).toHaveText([kept.title]);
});

blank('keeps edits when another tab saved a newer draft, and saves them over it on request', async ({ owner, request, site: { headers } }) => {
    await owner.goto(EDITING);
    await editing(owner).getByRole('button', { name: 'New project' }).click();
    await editing(owner).getByRole('textbox', { name: 'Title' }).fill('Harbour Library');
    expect(await request.put('/api/draft', { headers: { ...headers.owner, ...headers.sameOrigin, ...UNREVISED }, data: { name: 'Second tab' } }).then((response) => response.status())).toBe(204);
    await editing(owner).getByRole('button', { name: 'Save draft' }).click();
    await expect(editing(owner).getByRole('alert')).toContainText('Draft revision 1 saved in another tab');
    await expect(editing(owner).getByRole('textbox', { name: 'Title' })).toHaveValue('Harbour Library');
    await editing(owner).getByRole('button', { name: 'Replace newer draft' }).click();
    await owner.getByRole('alertdialog').getByRole('button', { name: 'Replace newer draft' }).click();
    await expect(editing(owner).getByText('Draft saved. Published work unchanged')).toBeVisible();
    const refreshed = await request.get('/api/draft', { headers: headers.owner });
    expect(refreshed.headers()['draft-etag']).toBe('"2"');
    const stored: unknown = await refreshed.json();
    expect(stored).toMatchObject({ portfolio: { entries: [{ title: 'Harbour Library' }] } });
    expect(stored).not.toHaveProperty('portfolio.name');
});

blank('deletes a library file no work places, and refuses to delete a file the published page places', async ({ site, request }) => {
    const [placed] = site.content.files;
    await site.publish({ files: [...site.content.files, { asset: { ...placed.asset, ...SPARE }, bytes: placed.bytes }], portfolio: site.content.portfolio });
    const deleted = (id: string) => request.delete(`/api/assets/${id}`, { headers: { ...site.headers.owner, ...site.headers.sameOrigin } }).then((response) => response.status());
    const read = (id: string) => request.get(`/api/assets/${id}`, { headers: site.headers.owner }).then((response) => response.status());
    expect({ placed: await deleted(placed.asset.id), spare: await deleted(SPARE.id), kept: await read(placed.asset.id), gone: await read(SPARE.id) }).toStrictEqual({ placed: 409, spare: 204, kept: 200, gone: 404 });
});

blank('lists an upload that never finished for recovery, and removes it once discarded', async ({ request, site }) => {
    const owned = { ...site.headers.owner, ...site.headers.sameOrigin };
    const listed = (): Promise<unknown> => request.get('/api/assets/recovery', { headers: site.headers.owner }).then((response) => response.json());
    const discarded = () => request.post(`/api/assets/${SPARE.id}/discard`, { headers: owned }).then((response) => response.status());
    expect({ begun: await request.post('/api/assets', { headers: owned, data: { ...site.content.files[0].asset, ...SPARE } }).then((response) => response.status()), before: await listed(), discarded: await discarded(), after: await listed(), again: await discarded() }).toStrictEqual({
        begun: 200,
        before: [{ ...SPARE, status: 'incomplete' }],
        discarded: 204,
        after: [],
        again: 404,
    });
});

blank('uploads a photograph beside a smaller copy, without the place it was taken at', async ({ owner, request, site: { headers } }) => {
    await owner.goto(EDITING);
    const picture = await owner.evaluate(async () => {
        const context = new OffscreenCanvas(1200, 800).getContext('2d');
        Array.from({ length: 2000 }, (_, index) => context && Object.assign(context, { fillStyle: `hsl(${index} 60% 50%)` }).fillRect((index * 97) % 1200, (index * 61) % 800, 40, 30));
        const blob = await context?.canvas.convertToBlob({ type: 'image/jpeg' });
        const bytes = await blob?.bytes();
        return bytes?.toBase64() ?? '';
    });
    const tagged = await writeMetadata(new File([Uint8Array.fromBase64(picture)], 'site.jpg'), { GPSLatitude: 30, GPSLatitudeRef: 'N', GPSLongitude: 97, GPSLongitudeRef: 'W', Copyright: 'Studio' });
    await editing(owner).getByRole('tab', { name: 'Files' }).click();
    const [chooser] = await Promise.all([owner.waitForEvent('filechooser'), editing(owner).getByRole('button', { name: 'Choose files' }).click()]);
    await chooser.setFiles({ name: 'site.jpg', mimeType: 'image/jpeg', buffer: Buffer.from(tagged.data ?? new ArrayBuffer()) });
    const [begun] = await Promise.all([owner.waitForRequest((sent) => sent.method() === 'POST' && new URL(sent.url()).pathname === '/api/assets'), editing(owner).getByRole('button', { name: 'Upload 1 file' }).click()]);
    const { id, renditions } = decodeUpload(begun.postDataJSON());
    await expect(editing(owner).getByRole('progressbar', { name: 'site.jpg upload progress' })).toHaveAttribute('aria-valuetext', 'Uploaded');
    const stored = await request.get(`/api/assets/${id}`, { headers: headers.owner });
    const body = await stored.body();
    const tags = (file: Uint8Array<ArrayBuffer>) => parseMetadata(new File([file], 'site.jpg'), { args: ['-S', '-n', '-GPSLatitude', '-Copyright'] }).then(({ data }) => data);
    expect({ chosen: await tags(new Uint8Array(tagged.data ?? new ArrayBuffer())), stored: await tags(new Uint8Array(body)), smaller: renditions.every(({ width }) => width < 1200) }).toStrictEqual({ chosen: 'GPSLatitude: 30\nCopyright: Studio\n', stored: 'Copyright: Studio\n', smaller: true });
});
