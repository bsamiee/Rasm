import { Buffer } from 'node:buffer';
import { expect, type Page } from '@playwright/test';
import { Color } from '@rasm/color/color';
import { scanAccessibility } from '@rasm/testing/web/scan-accessibility';
import { parseMetadata, writeMetadata } from '@uswriting/exiftool';
import { Number, Result, Schema } from 'effect';
import { it } from '#/test';

// --- [VALUES] --------------------------------------------------------------------------

const DESKTOP = { width: 1280, height: 900 } as const;
const PHONE = { width: 390, height: 844 } as const;
const ENGINES = { tag: '@engines' } as const;
const UNREVISED = { 'if-match': '"0"' } as const;

// --- [OPERATIONS] ----------------------------------------------------------------------

const parsed = (css: string) => Result.getOrThrow(Color.parse(css));

const decodeAsset = Schema.decodeUnknownSync(Schema.Struct({ id: Schema.String }));
const decodeSheets = Schema.decodeUnknownSync(Schema.Struct({ id: Schema.String, pages: Schema.Array(Schema.Struct({ renditions: Schema.Array(Schema.Struct({ width: Schema.Finite, size: Schema.Finite, mime: Schema.String })) })) }));
const decodeUpload = Schema.decodeUnknownSync(Schema.Struct({ id: Schema.String, renditions: Schema.NonEmptyArray(Schema.Struct({ width: Schema.Finite })) }));

const decodeFiles = Schema.decodeUnknownSync(Schema.Struct({ assets: Schema.Record(Schema.String, Schema.Struct({ name: Schema.String, mime: Schema.String })) }));

const editing = (owner: Page) => owner.getByRole('dialog', { name: /Portfolio editor/v });
const entries = (owner: Page) => editing(owner).getByRole('grid', { name: 'Projects and studies' });
const chapters = (page: Page) => page.getByRole('heading', { level: 3 });

const edit = async (owner: Page, viewport: { readonly width: number; readonly height: number } = DESKTOP) => {
    await owner.setViewportSize(viewport);
    await owner.goto('/?edit=true');
    await expect(editing(owner).getByRole('button', { name: 'New project' })).toBeVisible();
};

const create = async (owner: Page, title: string) => {
    await edit(owner);
    await editing(owner).getByRole('button', { name: 'New project' }).click();
    await editing(owner).getByRole('textbox', { name: 'Title' }).fill(title);
};

const isStored = (url: URL) => url.searchParams.has('X-Amz-Signature');
const isPart = (part: string) => (url: URL) => isStored(url) && url.searchParams.get('partNumber') === part;
const uploading = (owner: Page, name: string) => editing(owner).getByRole('progressbar', { name: `${name} upload progress` });

const upload = async (owner: Page, files: readonly { readonly name: string; readonly mimeType: string; readonly buffer: Buffer }[]) => {
    await edit(owner);
    await editing(owner).getByRole('tab', { name: 'Files' }).click();
    await editing(owner)
        .getByText('Drop files here or choose files from device')
        .drop({ files: [...files] });
    await editing(owner)
        .getByRole('button', { name: /^Upload \d+ files?$/v })
        .click();
};

const drawingSet = ({ files }: { readonly files: readonly { readonly asset: { readonly kind: string }; readonly bytes: Uint8Array }[] }) => {
    const [sheet = Buffer.alloc(0)] = files.filter(({ asset }) => asset.kind === 'pdf').map(({ bytes }) => Buffer.from(bytes));
    return { name: 'site-set.pdf', mimeType: 'application/pdf', buffer: Buffer.concat([sheet, Buffer.alloc(11 * 2 ** 20, '\n'), sheet.subarray(sheet.lastIndexOf('startxref'))]) };
};

const contrasts = async (owner: Page, targets: readonly string[]) => {
    const texts = await owner.evaluate(
        (selectors) =>
            selectors.flatMap((target) =>
                [...document.querySelectorAll(target)].map((element) => {
                    const contents = document.createRange();
                    contents.selectNodeContents(element);
                    const { left, top, right, bottom } = contents.getBoundingClientRect();
                    return { target, ink: getComputedStyle(element).color, x: Math.ceil(left), y: Math.ceil(top), width: Math.floor(right) - Math.ceil(left), height: Math.floor(bottom) - Math.ceil(top) };
                }),
            ),
        targets,
    );
    const picture = await owner.screenshot({ animations: 'disabled', scale: 'css', style: '* { color: transparent !important; text-decoration-color: transparent !important; }' });
    const drawn = await owner.evaluate(
        async ({ image, boxes }) => {
            const bitmap = await createImageBitmap(new Blob([Uint8Array.fromBase64(image)], { type: 'image/png' }));
            const context = new OffscreenCanvas(bitmap.width, bitmap.height).getContext('2d', { willReadFrequently: true });
            context?.drawImage(bitmap, 0, 0);
            return boxes.map(({ target, ink, x, y, width, height }) => {
                const bytes = new Uint8Array(context?.getImageData(x, y, width, height).data ?? []);
                const pixels = bytes
                    .keys()
                    .filter((index) => index % 4 === 0)
                    .map((index) => `#${bytes.subarray(index, index + 3).toHex()}`);
                return { target, ink, surfaces: [...new Set(pixels)] };
            });
        },
        { image: picture.toString('base64'), boxes: texts },
    );
    return drawn.map(({ target, ink, surfaces }) => ({ target, contrast: surfaces.length === 0 ? 0 : Number.ReducerMin.combineAll(surfaces.map((surface) => parsed(ink).contrast(parsed(surface)))) }));
};

// --- [TESTS] ---------------------------------------------------------------------------

// --- [ACCESS]

it('offers each identity its own action and opens the editor when the owner follows the visitor sign-in', async ({ page, owner, browser, app }) => {
    await using context = await browser.newContext({ extraHTTPHeaders: app.headers.signedIn, baseURL: app.origin });
    const signedIn = await context.newPage();
    await Promise.all([page, signedIn, owner].map((visitor) => visitor.goto('/')));
    await Promise.all(
        (
            [
                [page, 'Owner sign-in'],
                [signedIn, 'Sign out'],
                [owner, 'Edit portfolio'],
            ] as const
        ).map(([visitor, label]) => expect(visitor.getByRole('link', { name: /^(?:Owner sign-in|Sign out)$/v }).or(visitor.getByRole('button', { name: 'Edit portfolio' }))).toHaveText([label])),
    );

    await owner.goto(await page.getByRole('link', { name: 'Owner sign-in' }).evaluate((link: HTMLAnchorElement) => link.href));

    await expect(editing(owner)).toBeVisible();
});

it('answers the draft only to the owner, and refuses the owner a write another site sends', async ({ request, app: { headers } }) => {
    const read = (identity: Record<string, string>) => request.get('/api/draft', { headers: identity }).then((response) => response.status());
    const written = (fetchSite: Record<string, string>) => request.put('/api/draft', { headers: { ...headers.owner, 'if-match': '"1"', ...fetchSite }, data: {} }).then((response) => response.status());

    expect({ visitor: await read({}), signedIn: await read(headers.signedIn), owner: await read(headers.owner), crossSite: await written({ 'sec-fetch-site': 'cross-site' }), sameOrigin: await written(headers.sameOrigin) }).toStrictEqual({ visitor: 401, signedIn: 403, owner: 200, crossSite: 403, sameOrigin: 204 });
});

(
    [
        {
            draft: 'is there at once',
            open: async (owner) => {
                await edit(owner);
                await editing(owner).getByRole('button', { name: 'Close', exact: true }).click();
                await owner.getByRole('button', { name: 'Edit portfolio' }).click();
                return () => undefined;
            },
        },
        {
            draft: 'comes late',
            open: async (owner) => {
                const { promise, resolve } = Promise.withResolvers<void>();
                await owner.route('**/api/draft', (route) => promise.then(() => route.continue()));
                await owner.goto('/?edit=true');
                return resolve;
            },
        },
    ] satisfies readonly { readonly draft: string; readonly open: (owner: Page) => Promise<() => void> }[]
).forEach(({ draft, open }) =>
    it(`begins on Close where the draft ${draft}, and stays there`, ENGINES, async ({ owner }) => {
        const release = await open(owner);
        const close = editing(owner).getByRole('button', { name: 'Close', exact: true });
        await expect(close).toBeFocused();
        release();
        await expect(editing(owner).getByRole('button', { name: 'New project' })).toBeVisible();
        await expect(close).toBeFocused();
    }),
);

// --- [LAYOUT]

(
    [
        { viewport: DESKTOP, extent: 'at the end of the page with the page beside it', beside: true },
        { viewport: PHONE, extent: 'over the whole page', beside: false },
    ] as const
).forEach(({ viewport, extent, beside }) =>
    it(`docks the editor from top to bottom ${extent} at ${viewport.width} wide`, ENGINES, async ({ owner }) => {
        await edit(owner, viewport);

        await expect
            .poll(() =>
                editing(owner)
                    .evaluate((editor) => editor.getBoundingClientRect())
                    .then(({ left, top, right, bottom }) => ({ edges: [top, viewport.width - right, viewport.height - bottom].map((gap) => Math.abs(Math.round(gap))), beside: Math.round(left) > 0 })),
            )
            .toStrictEqual({ edges: [0, 0, 0], beside });
    }),
);

it('keeps the sequence beside the composition it edits on a wide page, and behind Choose on a phone', ENGINES, async ({ owner }) => {
    await edit(owner);
    await entries(owner)
        .getByRole('button', { name: /^Harbour Library/v })
        .click();
    const sequence = editing(owner).getByRole('grid', { name: 'Harbour Library compositions' });
    const choose = editing(owner).getByRole('button', { name: 'Choose composition' });
    const caption = editing(owner).getByRole('textbox', { name: 'Caption' });
    await expect(sequence).toBeVisible();
    await expect(choose).toBeHidden();
    await expect.poll(() => Promise.all([sequence.evaluate((list) => list.getBoundingClientRect().right), caption.evaluate((field) => field.getBoundingClientRect().left)]).then(([end, start]) => end <= start)).toBe(true);

    await owner.setViewportSize(PHONE);

    await expect(sequence).toBeHidden();
    await choose.click();
    await expect(sequence).toBeVisible();
});

it('sorts entries by hand and by key, and publishes them in that order', ENGINES, async ({ page, owner }) => {
    await edit(owner);
    const order = () =>
        entries(owner)
            .locator('.entry-open')
            .evaluateAll((rows) => rows.map((row) => row.firstChild?.textContent ?? ''));
    await expect.poll(order).toStrictEqual(['Harbour Library', 'Timber Joints', 'Quay Pavilion', 'Tide Archive']);
    await entries(owner).getByRole('button', { name: 'Move Tide Archive' }).hover();
    await owner.mouse.down();
    const { x = 0, y = 0 } = (await entries(owner).getByRole('button', { name: 'Move Harbour Library' }).boundingBox()) ?? {};
    await owner.mouse.move(x + 8, y + 8, { steps: 6 });
    await owner.mouse.up();

    await expect.poll(order).toStrictEqual(['Tide Archive', 'Harbour Library', 'Timber Joints', 'Quay Pavilion']);

    await entries(owner).getByRole('button', { name: 'Move Timber Joints' }).press('Enter');
    await owner.keyboard.press('ArrowDown');
    await owner.keyboard.press('Enter');

    await expect.poll(order).toStrictEqual(['Tide Archive', 'Harbour Library', 'Quay Pavilion', 'Timber Joints']);

    await editing(owner).getByRole('button', { name: 'Publish', exact: true }).click();
    await expect(editing(owner).getByText('Draft saved and published')).toBeVisible();
    await page.goto('/');
    await expect(chapters(page)).toHaveText(['Tide Archive', 'Harbour Library', 'Quay Pavilion', 'Timber Joints']);
});

it('turns from the entries to the profile, each focal point thumb standing at its value along its track', ENGINES, async ({ owner }) => {
    await edit(owner);

    await editing(owner).getByRole('tab', { name: 'Profile and hero' }).click();

    await expect(editing(owner).getByRole('button', { name: 'New project' })).toBeHidden();
    const thumb = (name: string) => editing(owner).getByRole('slider', { name });
    const across = (name: string) => thumb(name).evaluate((element) => element.getBoundingClientRect().left + element.getBoundingClientRect().width / 2);
    await expect(thumb('Vertical focal point')).toHaveValue('80');
    await thumb('Horizontal focal point').focus();
    await expect(thumb('Horizontal focal point')).toHaveValue('20');
    const held = await across('Horizontal focal point');
    await owner.keyboard.press('Home');
    await expect(thumb('Horizontal focal point')).toHaveValue('0');
    const least = await across('Horizontal focal point');
    await owner.keyboard.press('End');
    await expect(thumb('Horizontal focal point')).toHaveValue('100');
    expect(Math.round(((held - least) / ((await across('Horizontal focal point')) - least)) * 100)).toBe(20);
});

it('moves the focal point to the place pressed on the photograph, and back when Escape ends a drag', ENGINES, async ({ owner }) => {
    await edit(owner);
    await editing(owner).getByRole('tab', { name: 'Profile and hero' }).click();
    const photograph = editing(owner).getByRole('img', { name: 'reading-room.png' });
    await photograph.scrollIntoViewIfNeeded();
    const values = () =>
        Promise.all(
            ['Horizontal', 'Vertical'].map((direction) =>
                editing(owner)
                    .getByRole('slider', { name: `${direction} focal point` })
                    .inputValue(),
            ),
        );
    const { left, top, width, height } = await photograph.evaluate((element) => element.getBoundingClientRect());
    const at = (across: number, down: number) => [Math.round(left + width * across), Math.round(top + height * down)] as const;

    await owner.mouse.click(...at(0.25, 0.5));

    await expect.poll(values).toStrictEqual(['25', '50']);
    await owner.mouse.move(...at(0.5, 0.5));
    await owner.mouse.down();
    await owner.mouse.move(...at(0.75, 0.25));
    await expect.poll(values).toStrictEqual(['75', '25']);
    await owner.keyboard.press('Escape');
    await expect.poll(values).toStrictEqual(['25', '50']);
    await owner.mouse.up();
    await expect(editing(owner)).toBeVisible();
});

(['light', 'dark'] as const)
    .flatMap((colorScheme) => ['Projects and studies', 'Files', 'Profile and hero'].map((tab) => ({ colorScheme, tab })))
    .forEach(({ colorScheme, tab }) =>
        it(`has no WCAG A or AA violation on its ${tab} tab in the ${colorScheme} scheme, with the text over its glass at 4.5:1 or more`, async ({ owner }) => {
            await owner.emulateMedia({ colorScheme });
            await edit(owner, { width: 1280, height: 2000 });
            await editing(owner).getByRole('tab', { name: tab }).click();
            await expect(editing(owner).getByRole('tab', { name: tab, selected: true })).toBeVisible();

            const found = await scanAccessibility(editing(owner));

            expect(found.filter(({ rule, reasons }) => rule !== 'color-contrast' || !reasons.includes("Element's background color could not be determined due to a background gradient"))).toStrictEqual([]);
            const measured = await contrasts(
                owner,
                found.map(({ target }) => target),
            );
            expect(measured).not.toHaveLength(0);
            expect(measured.filter(({ contrast }) => contrast < Color.contrastRequirements.text.WCAG21)).toStrictEqual([]);
        }),
    );

// --- [LIBRARY]

it('walks the files by arrow and by letter with one stop for Tab, and chooses one by Enter', ENGINES, async ({ owner }) => {
    await edit(owner);
    await editing(owner).getByRole('tab', { name: 'Files' }).click();
    const files = editing(owner).getByRole('listbox', { name: 'Source files' }).getByRole('option');
    const third = files.nth(2);
    await files.first().focus();

    await owner.keyboard.press('ArrowRight');
    await expect(files.nth(1)).toBeFocused();
    await owner.keyboard.press('Home');
    await owner.keyboard.press('ArrowDown');
    await expect(third).toBeFocused();
    await expect(editing(owner).locator('.library-file[tabindex="0"]')).toHaveCount(1);
    await owner.keyboard.press('Enter');

    await expect(third).toHaveAttribute('aria-selected', 'true');
    await expect(editing(owner).getByRole('button', { name: 'Use as hero' })).toBeVisible();
});

// --- [MENUS]

it('offers a file to each entry in a menu over the editor, and opens the entry picked', ENGINES, async ({ owner }) => {
    await edit(owner);
    await editing(owner).getByRole('tab', { name: 'Files' }).click();
    await editing(owner).getByRole('option', { name: 'harbour-section.png' }).click();

    await editing(owner).getByRole('button', { name: 'Add to entry' }).click();

    const menu = owner.getByRole('menu');
    await expect(menu.getByRole('menuitem')).toHaveText(['Harbour Library', 'Timber Joints', 'Quay Pavilion', 'Tide Archive']);
    await expect(menu.locator(':focus').or(menu.and(owner.locator(':focus')))).toHaveCount(1);
    await menu.getByRole('menuitem', { name: 'Timber Joints' }).click();
    await expect(editing(owner).getByRole('heading', { name: 'Add to Timber Joints' })).toBeVisible();
});

it('lists the library, the hero and each entry as destinations over the editor, and keeps the one picked', ENGINES, async ({ owner }) => {
    await edit(owner);
    await editing(owner).getByRole('tab', { name: 'Files' }).click();
    const destination = editing(owner).getByRole('combobox', { name: 'Destination for new files' });

    await destination.click();

    await expect(owner.getByRole('option')).toHaveText(['Library', 'Hero (one file)', 'Harbour Library · Project', 'Timber Joints · Study', 'Quay Pavilion · Project', 'Tide Archive · Project']);
    await owner.getByRole('option', { name: 'Timber Joints · Study' }).click();
    await expect(destination).toContainText('Timber Joints · Study');
});

it('asks before it removes an entry with Keep focused and Save out of reach, then publishes the page without it', ENGINES, async ({ page, owner }) => {
    await edit(owner);
    await entries(owner)
        .getByRole('row')
        .filter({ has: owner.getByRole('button', { name: /^Harbour Library/v }) })
        .getByRole('button', { name: 'Remove entry' })
        .click();
    const question = owner.getByRole('alertdialog');
    await expect(question.getByRole('button', { name: 'Keep' })).toBeFocused();
    expect(
        await editing(owner)
            .getByRole('button', { name: 'Save draft', includeHidden: true })
            .evaluate((save) => {
                const { left, top, width, height } = save.getBoundingClientRect();
                return save.contains(document.elementFromPoint(left + width / 2, top + height / 2));
            }),
    ).toBe(false);

    await question.getByRole('button', { name: 'Remove entry' }).click();

    await editing(owner).getByRole('button', { name: 'Publish', exact: true }).click();
    await expect(editing(owner).getByText('Draft saved and published')).toBeVisible();
    await page.goto('/');
    await expect(chapters(page)).toHaveText(['Timber Joints', 'Quay Pavilion', 'Tide Archive']);
});

// --- [FILES]

it('uploads a photograph dropped for an entry and shows it to visitors once published', ENGINES, async ({ page, owner }) => {
    await edit(owner);
    const photograph = await owner.screenshot({ clip: { x: 0, y: 0, width: 160, height: 100 } });
    await editing(owner).getByRole('tab', { name: 'Files' }).click();
    await editing(owner).getByRole('combobox', { name: 'Destination for new files' }).click();
    await owner.getByRole('option', { name: 'Timber Joints · Study' }).click();
    await editing(owner)
        .getByText('Drop files here or choose files from device')
        .drop({ files: { name: 'joint.png', mimeType: 'image/png', buffer: photograph } });

    await editing(owner).getByRole('button', { name: 'Upload 1 file' }).click();

    await expect(editing(owner).getByRole('progressbar', { name: 'joint.png upload progress' })).toHaveAttribute('aria-valuetext', 'Uploaded');
    await editing(owner).getByRole('button', { name: 'Publish', exact: true }).click();
    await expect(editing(owner).getByText('Draft saved and published')).toBeVisible();
    await page.goto('/');
    const joints = page.getByRole('region', { name: 'Timber Joints', exact: true });
    await joints.scrollIntoViewIfNeeded();
    const shown = joints.getByRole('img', { name: 'joint.png' });
    await expect.poll(() => shown.evaluate((image: HTMLImageElement) => image.complete && image.naturalWidth > 0)).toBe(true);
    const served = await page.request.get('/').then((response) => response.text());
    expect(served).toMatch(/"name":"joint\.png"[^<]*"placeholder":\{"hash":"/v);
});

it('uploads photographs chosen from the device through one worker, each beside a smaller copy and without the place it was taken at', async ({ owner, request, app: { headers } }) => {
    await edit(owner);
    const picture = await owner.evaluate(async () => {
        const context = new OffscreenCanvas(1200, 800).getContext('2d');
        Array.from({ length: 2000 }, (_, index) => context && Object.assign(context, { fillStyle: `hsl(${index} 60% 50%)` }).fillRect((index * 97) % 1200, (index * 61) % 800, 40, 30));
        const blob = await context?.canvas.convertToBlob({ type: 'image/jpeg' });
        const bytes = await blob?.bytes();
        return bytes?.toBase64() ?? '';
    });
    const names = ['site.jpg', 'court.jpg', 'stair.jpg'];
    const tagged = await writeMetadata(new File([Uint8Array.fromBase64(picture)], 'site.jpg'), { GPSLatitude: 30, GPSLatitudeRef: 'N', GPSLongitude: 97, GPSLongitudeRef: 'W', Copyright: 'Studio' });
    await editing(owner).getByRole('tab', { name: 'Files' }).click();
    const [chooser] = await Promise.all([owner.waitForEvent('filechooser'), editing(owner).getByRole('button', { name: 'Choose files' }).click()]);
    await chooser.setFiles(names.map((name) => ({ name, mimeType: 'image/jpeg', buffer: Buffer.from(tagged.data ?? new ArrayBuffer()) })));
    const [begun] = await Promise.all([owner.waitForRequest((sent) => sent.method() === 'POST' && new URL(sent.url()).pathname === '/api/assets'), editing(owner).getByRole('button', { name: 'Upload 3 files' }).click()]);
    const { id, renditions } = decodeUpload(begun.postDataJSON());
    await Promise.all(names.map((name) => expect(editing(owner).getByRole('progressbar', { name: `${name} upload progress` })).toHaveAttribute('aria-valuetext', 'Uploaded')));
    const stored = await request.get(`/api/assets/${id}`, { headers: headers.owner });
    const body = await stored.body();
    const tags = (file: Uint8Array<ArrayBuffer>) => parseMetadata(new File([file], 'site.jpg'), { args: ['-S', '-n', '-GPSLatitude', '-Copyright'] }).then(({ data }) => data);
    expect({ chosen: await tags(new Uint8Array(tagged.data ?? new ArrayBuffer())), stored: await tags(new Uint8Array(body)), smaller: renditions.every(({ width }) => width < 1200), workers: owner.workers().filter((worker) => worker.url().includes('runner.worker')).length }).toStrictEqual({
        chosen: 'GPSLatitude: 30\nCopyright: Studio\n',
        stored: 'Copyright: Studio\n',
        smaller: true,
        workers: 1,
    });
});

it('sends a failed upload again as the same file, and leaves nothing of the first try to discard', async ({ owner, problems, request, app: { headers } }) => {
    const stored = (url: URL) => url.searchParams.has('X-Amz-Signature');
    const progress = editing(owner).getByRole('progressbar', { name: 'site.png upload progress' });
    problems.expect(/^PUT .*X-Amz-Signature/v);
    await edit(owner);
    const photograph = await owner.screenshot({ clip: { x: 0, y: 0, width: 160, height: 100 } });
    await editing(owner).getByRole('tab', { name: 'Files' }).click();
    await editing(owner)
        .getByText('Drop files here or choose files from device')
        .drop({ files: { name: 'site.png', mimeType: 'image/png', buffer: photograph } });
    await owner.route(stored, (route) => route.abort());
    await editing(owner).getByRole('button', { name: 'Upload 1 file' }).click();
    await expect(progress).toHaveAttribute('aria-valuetext', 'Upload could not reach storage. Retry', { timeout: 30_000 });
    await owner.unroute(stored);

    await editing(owner).getByRole('button', { name: 'Retry' }).click();

    await expect(progress).toHaveAttribute('aria-valuetext', 'Uploaded');
    expect(await request.get('/api/assets/recovery', { headers: headers.owner }).then((response) => response.json())).toStrictEqual([]);
});

(
    [
        { listed: 'the parts it holds', behavior: 'sends the part it lacks', sent: ['2'] },
        { listed: 'nothing, as it dropped the upload', behavior: 'sends the whole file', sent: ['1', '2', '3'] },
    ] as const
).forEach(({ listed, behavior, sent: expected }) =>
    it(`goes on after a broken connection where the store lists ${listed}, and ${behavior}`, async ({ owner, problems, request, app: { content, headers } }) => {
        const isHeld = listed === 'the parts it holds';
        [/^PUT .*partNumber=2/v, ...(isHeld ? [] : [/^GET .*uploadId=.* 404/v])].forEach(problems.expect);
        const file = drawingSet(content);
        const refused = isPart('2');
        const others = Promise.all(['1', '3'].map((part) => owner.waitForResponse((answer) => answer.request().method() === 'PUT' && isPart(part)(new URL(answer.url())))));
        await owner.route(refused, async (route) => {
            await others;
            await route.abort('connectionreset');
        });
        await owner.route(
            (url) => isStored(url) && url.searchParams.has('uploadId') && !url.searchParams.has('partNumber'),
            async (route) => {
                const held = await others;
                const parts = held.map((answer) => ({ part: new URL(answer.url()).searchParams.get('partNumber'), etag: answer.headers()['etag'], size: answer.request().postDataBuffer()?.length }));
                await (route.request().method() === 'GET'
                    ? route.fulfill({
                          status: isHeld ? 200 : 404,
                          contentType: 'application/xml',
                          headers: { 'access-control-allow-origin': '*' },
                          body: `<ListPartsResult><IsTruncated>false</IsTruncated>${parts.map(({ part, etag, size }) => `<Part><PartNumber>${part}</PartNumber><ETag>${etag}</ETag><Size>${size}</Size></Part>`).join('')}</ListPartsResult>`,
                      })
                    : route.continue());
            },
        );
        await upload(owner, [file]);
        await expect(uploading(owner, file.name)).toHaveAttribute('aria-valuetext', 'Upload could not reach storage. Retry', { timeout: 30_000 });
        await owner.unroute(refused);
        const sent = new Set<string | null>();
        owner.on('request', (part) => (part.method() === 'PUT' ? sent.add(new URL(part.url()).searchParams.get('partNumber')) : undefined));
        const begun = owner.waitForRequest((started) => started.method() === 'POST' && new URL(started.url()).pathname === '/api/assets');

        await editing(owner).getByRole('button', { name: 'Retry' }).click();

        await expect(uploading(owner, file.name)).toHaveAttribute('aria-valuetext', 'Uploaded');
        const asset = await begun;
        const { id } = decodeAsset(asset.postDataJSON());
        const stored = await request.get(`/api/assets/${id}`, { headers: headers.owner }).then((response) => response.body());
        expect({ sent, whole: stored.equals(file.buffer) }).toStrictEqual({ sent: new Set(expected), whole: true });
        expect(await request.get('/api/assets/recovery', { headers: headers.owner }).then((response) => response.json())).toStrictEqual([]);
    }),
);

it('sends a part the store refused once again by itself, and a picture of each sheet beside the set', async ({ owner, problems, request, app: { content, headers } }) => {
    problems.expect(/^PUT .*partNumber=2/v);
    const file = drawingSet(content);
    await owner.route(isPart('2'), (route) => route.fulfill({ status: 503, headers: { 'access-control-allow-origin': '*' } }), { times: 1 });
    const begun = owner.waitForRequest((started) => started.method() === 'POST' && new URL(started.url()).pathname === '/api/assets');

    await upload(owner, [file]);

    await expect(uploading(owner, file.name)).toHaveAttribute('aria-valuetext', 'Uploaded', { timeout: 30_000 });
    const asset = await begun;
    const { id, pages } = decodeSheets(asset.postDataJSON());
    expect(pages.map(({ renditions }) => renditions.map(({ width, mime }) => ({ width, mime })))).toStrictEqual([[1600, 480].map((width) => ({ width, mime: 'image/jpeg' }))]);
    const pictures = await Promise.all(pages.flatMap(({ renditions }) => renditions.map(({ width }) => request.get(`/api/assets/${id}/${width}?sheet=1`, { headers: headers.owner }))));
    const bodies = await Promise.all(pictures.map((picture) => picture.body()));
    const stored = pictures.map((picture, index) => ({ mime: picture.headers()['content-type'], size: bodies[index]?.length }));
    expect(stored).toStrictEqual(pages.flatMap(({ renditions }) => renditions.map(({ mime, size }) => ({ mime, size }))));
});

it('uploads two files at a time, and says which ones wait', async ({ owner }) => {
    await edit(owner);
    const buffer = await owner.screenshot({ clip: { x: 0, y: 0, width: 160, height: 100 } });
    const names = ['north.png', 'east.png', 'south.png', 'west.png'];
    const opened = Promise.withResolvers<void>();
    await owner.route(isStored, async (route) => {
        await opened.promise;
        await route.continue();
    });

    await upload(
        owner,
        names.map((name) => ({ name, mimeType: 'image/png', buffer })),
    );

    await expect.poll(() => Promise.all(names.map((name) => uploading(owner, name).getAttribute('aria-valuetext')))).toStrictEqual(['Uploading 0%', 'Uploading 0%', 'Waiting for other uploads', 'Waiting for other uploads']);
    opened.resolve();
    await Promise.all(names.map((name) => expect(uploading(owner, name)).toHaveAttribute('aria-valuetext', 'Uploaded', { timeout: 30_000 })));
});

it('stores the film of a phone as MP4 under its name, and names the one this browser cannot play', async ({ owner, request, app: { headers } }) => {
    await upload(owner, [
        {
            name: 'stair.mov',
            mimeType: 'video/quicktime',
            buffer: Buffer.from(
                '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',
                'base64',
            ),
        },
        {
            name: 'court.mov',
            mimeType: 'video/quicktime',
            buffer: Buffer.from(
                'AAAAFGZ0eXBxdCAgAAACAHF0ICAAAAAId2lkZQAAALttZGF0AAAAs2ljcGYAlAAATGF2YwAQABCAAAICAgAAAwQHCQsNDg8/BwcLDA4PPz8JCw0ODz8/PwsLDQ4/Pz8/Cw0OPz8/Pz8NDj8/Pz8/Pw0/Pz8/Pz8/Pz8/Pz8/Pz8EBwkLDQ4/PwcHCwwOPz8/CQsNDj8/Pz8LCw0OPz8/PwsNDj8/Pz8/DQ4/Pz8/Pz8NPz8/Pz8/Pz8/Pz8/Pz8/QAAAABcAATAADTAIAAMAAhN4wC4gHfgAAALBbW9vdgAAAGxtdmhkAAAAAAAAAAAAAAAAAAAD6AAAA+gAAQAAAQAAAAAAAAAAAAAAAAEAAAAAAAAAAAAAAAAAAAABAAAAAAAAAAAAAAAAAABAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAgAAAi10cmFrAAAAXHRraGQAAAADAAAAAAAAAAAAAAABAAAAAAAAA+gAAAAAAAAAAAAAAAAAAAAAAAEAAAAAAAAAAAAAAAAAAAABAAAAAAAAAAAAAAAAAABAAAAAABAAAAAQAAAAAAAkZWR0cwAAABxlbHN0AAAAAAAAAAEAAAPoAAAAAAABAAAAAAGlbWRpYQAAACBtZGhkAAAAAAAAAAAAAAAAAABAAAAAQAB//wAAAAAALWhkbHIAAAAAbWhscnZpZGUAAAAAAAAAAAAAAAAMVmlkZW9IYW5kbGVyAAABUG1pbmYAAAAUdm1oZAAAAAEAAAAAAAAAAAAAACxoZGxyAAAAAGRobHJ1cmwgAAAAAAAAAAAAAAAAC0RhdGFIYW5kbGVyAAAAJGRpbmYAAAAcZHJlZgAAAAAAAAABAAAADHVybCAAAAABAAAA5HN0YmwAAACAc3RzZAAAAAAAAAABAAAAcGFwY28AAAAAAAAAAQAAAABGRk1QAAACAAAAAgAAEAAQAEgAAABIAAAAAAAAAAEWTGF2YzYzLjEuMTAyIHByb3Jlc19rcwAAAAAAAAAAAAAY//8AAAAKZmllbAEAAAAAEHBhc3AAAAABAAAAAQAAABhzdHRzAAAAAAAAAAEAAAABAABAAAAAABxzdHNjAAAAAAAAAAEAAAABAAAAAQAAAAEAAAAUc3RzegAAAAAAAACzAAAAAQAAABRzdGNvAAAAAAAAAAEAAAAkAAAAIHVkdGEAAAAYqXN3cgAMVcRMYXZmNjMuMS4xMDI=',
                'base64',
            ),
        },
    ]);

    await expect(uploading(owner, 'stair.mov')).toHaveAttribute('aria-valuetext', 'Uploaded', { timeout: 30_000 });
    await expect(uploading(owner, 'court.mov')).toHaveAttribute('aria-valuetext', 'Browser cannot play court.mov. Remove it and add H.264 MP4 or VP9 WebM export');
    const draft: unknown = await request.get('/api/draft', { headers: headers.owner }).then((response) => response.json());
    expect(Object.values(decodeFiles(draft).assets).filter(({ mime }) => mime.startsWith('video/'))).toStrictEqual([{ name: 'stair.mp4', mime: 'video/mp4' }]);
});

it('deletes a library file no work places, and refuses to delete a file the published page places', async ({ app: { content, headers }, request }) => {
    const { placed, spare } = content.library;
    const deleted = (id: string) => request.delete(`/api/assets/${id}`, { headers: { ...headers.owner, ...headers.sameOrigin } }).then((response) => response.status());
    const read = (id: string) => request.get(`/api/assets/${id}`, { headers: headers.owner }).then((response) => response.status());

    expect({ placed: await deleted(placed.id), spare: await deleted(spare.id), kept: await read(placed.id), gone: await read(spare.id) }).toStrictEqual({ placed: 409, spare: 204, kept: 200, gone: 404 });
});

it('refuses to publish a draft whose file is gone, moves focus to the list of its places with the reason of each, and opens the entry of the line pressed', async ({ app: { content, headers }, owner, problems, request }) => {
    const { spare } = content.library;
    problems.expect(/^PUT .*\/api\/published 409$/v);
    problems.expect(new RegExp(`^GET .*/api/assets/${spare.id} 404$`, 'v'));
    await edit(owner);
    await editing(owner).getByRole('tab', { name: 'Files' }).click();
    await editing(owner).getByRole('option', { name: spare.name }).click();
    await editing(owner).getByRole('button', { name: 'Add to entry' }).click();
    await owner.getByRole('menuitem', { name: 'Timber Joints' }).click();
    await editing(owner).getByRole('button', { name: 'Add 1 composition' }).click();
    await editing(owner).getByRole('button', { name: 'Back to entries' }).click();
    expect(await request.delete(`/api/assets/${spare.id}`, { headers: { ...headers.owner, ...headers.sameOrigin } }).then((response) => response.status())).toBe(204);

    await editing(owner).getByRole('button', { name: 'Publish', exact: true }).click();

    const refusal = editing(owner).getByRole('alert');
    await expect(refusal).toBeFocused();
    await expect(refusal.getByRole('button')).toHaveText([/File missing from library or of another type/v]);
    await Promise.all([owner.waitForResponse((response) => response.url().endsWith(spare.id) && response.status() === 404), refusal.getByRole('button').click()]);
    await expect(editing(owner).getByRole('heading', { name: 'Timber Joints' })).toBeVisible();
});

it('lists an upload that never finished for recovery, and removes it once discarded', async ({ request, app: { content, headers } }) => {
    const abandoned = { id: 'd4e5f6a7-b8c9-4d0e-9f1a-3b4c5d6e7f80', name: 'abandoned.png' } as const;
    const owned = { ...headers.owner, ...headers.sameOrigin };
    const listed = (): Promise<unknown> => request.get('/api/assets/recovery', { headers: headers.owner }).then((response) => response.json());
    const discarded = () => request.post(`/api/assets/${abandoned.id}/discard`, { headers: owned }).then((response) => response.status());

    expect({ begun: await request.post('/api/assets', { headers: owned, data: { ...content.library.placed, ...abandoned } }).then((response) => response.status()), before: await listed(), discarded: await discarded(), after: await listed(), again: await discarded() }).toStrictEqual({
        begun: 200,
        before: [{ ...abandoned, status: 'incomplete' }],
        discarded: 204,
        after: [],
        again: 404,
    });
});

// --- [DRAFTS]

it.describe('first draft', () => {
    it.use({ work: 'blank' });

    it('keeps a saved draft with the owner across a reload while visitors see no work', async ({ page, owner }) => {
        await create(owner, 'Harbour Library');

        await editing(owner).getByRole('button', { name: 'Save draft' }).click();

        await expect(editing(owner).getByText('Draft saved. Published work unchanged')).toBeVisible();
        await page.goto('/');
        await expect(page.getByRole('heading', { name: 'No work published yet' })).toBeVisible();
        await owner.reload();
        await expect(entries(owner).getByRole('button', { name: /^Harbour Library/v })).toBeVisible();
    });

    it('saves an untitled entry as a draft, refuses to publish it, and moves to its title from the issue it names', async ({ page, owner }) => {
        await create(owner, '');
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

    it('previews an unsaved draft on the page, and returns to the published page', async ({ owner }) => {
        await create(owner, 'Harbour Library');

        await editing(owner).getByRole('button', { name: 'Preview draft' }).click();

        await expect(owner.getByText('Private draft preview')).toBeVisible();
        await expect(chapters(owner)).toHaveText(['Harbour Library']);
        await owner.getByRole('button', { name: 'Return to published' }).click();
        await expect(owner.getByRole('heading', { name: 'No work published yet' })).toBeVisible();
        await expect(owner.getByText('Private draft preview')).toBeHidden();
    });

    it('publishes a draft to the page of the owner at once and of a visitor on the next load', ENGINES, async ({ page, owner }) => {
        await create(owner, 'Harbour Library');

        await editing(owner).getByRole('button', { name: 'Publish', exact: true }).click();

        await expect(editing(owner).getByText('Draft saved and published')).toBeVisible();
        await editing(owner).getByRole('button', { name: 'Close', exact: true }).click();
        await expect(chapters(owner)).toHaveText(['Harbour Library']);
        await page.goto('/');
        await expect(chapters(page)).toHaveText(['Harbour Library']);
    });

    it('keeps edits when another tab saved a newer draft, and saves them over it on request', async ({ owner, request, problems, app: { headers } }) => {
        problems.expect(/^PUT .*\/api\/draft 412$/v);
        await create(owner, 'Harbour Library');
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

    it('gives back the edits of a tab that went without saving, over a newer draft as well, until they are saved or discarded', { tag: ['@engines', '@webkit'] }, async ({ owner, request, app: { headers } }) => {
        const reopen = async (tab: Page) => {
            const next = await tab.context().newPage();
            await tab.close();
            await edit(next);
            return next;
        };
        const title = (tab: Page) => entries(tab).getByRole('button', { name: /^Harbour Library/v });
        await create(owner, 'Harbour Library');
        await expect(editing(owner).getByText('Unsaved draft')).toBeVisible();

        const restored = await reopen(owner);
        await expect(title(restored)).toBeVisible();
        await expect(editing(restored).getByText('Unsaved edits restored from this device')).toBeVisible();
        await expect(editing(restored).getByRole('alert')).toBeHidden();

        expect(await request.put('/api/draft', { headers: { ...headers.owner, ...headers.sameOrigin, ...UNREVISED }, data: { name: 'Second tab' } }).then((response) => response.status())).toBe(204);
        const behind = await reopen(restored);
        await expect(title(behind)).toBeVisible();
        await expect(editing(behind).getByRole('alert')).toContainText('Draft revision 1 saved in another tab');
        await editing(behind).getByRole('button', { name: 'Replace newer draft' }).click();
        await behind.getByRole('alertdialog').getByRole('button', { name: 'Replace newer draft' }).click();
        await expect(editing(behind).getByText('Draft saved. Published work unchanged')).toBeVisible();

        const saved = await reopen(behind);
        await expect(editing(saved).getByText('Private draft')).toBeVisible();
        await title(saved).click();
        await editing(saved).getByText('Entry details', { exact: true }).click();
        await editing(saved).getByRole('textbox', { name: 'Title' }).fill('Quay Pavilion');

        const changed = await reopen(saved);
        await expect(entries(changed).getByRole('button', { name: /^Quay Pavilion/v })).toBeVisible();
        await editing(changed).getByRole('button', { name: 'Discard edits' }).click();
        await changed.getByRole('alertdialog').getByRole('button', { name: 'Discard edits' }).click();
        await expect(title(changed)).toBeVisible();

        const discarded = await reopen(changed);
        await expect(title(discarded)).toBeVisible();
        await expect(editing(discarded).getByText('Private draft')).toBeVisible();
    });

    it('asks before signing out over unsaved edits, and stays or leaves as answered', { tag: ['@engines', '@webkit'] }, async ({ owner }) => {
        const signOut = async (answer: string) => {
            await editing(owner).getByRole('link', { name: 'Sign out' }).click();
            await owner.getByRole('alertdialog', { name: 'Sign out without saving' }).getByRole('button', { name: answer }).click();
        };
        await edit(owner);
        await editing(owner).getByRole('tab', { name: 'Profile and hero' }).click();
        await editing(owner).getByRole('textbox', { name: 'Display name' }).fill('Studio Rasm');

        await signOut('Keep');

        await expect(editing(owner).getByRole('textbox', { name: 'Display name' })).toHaveValue('Studio Rasm');
        await signOut('Sign out without saving');
        await owner.waitForURL('/');
    });

    it('returns focus to the row of the entry it comes back from', { tag: ['@engines', '@webkit'] }, async ({ owner }) => {
        await create(owner, 'Harbour Library');

        await editing(owner).getByRole('button', { name: 'Back to entries' }).click();

        await expect(entries(owner).getByRole('button', { name: /^Harbour Library/v })).toBeFocused();
    });

    it('opens, edits and saves in a browser that refuses the site its storage', { tag: ['@engines', '@webkit'] }, async ({ owner }) => {
        await owner.addInitScript(() =>
            Object.defineProperty(globalThis, 'localStorage', {
                get: () => {
                    throw new DOMException('Storage is blocked', 'SecurityError');
                },
            }),
        );
        await create(owner, 'Harbour Library');

        await editing(owner).getByRole('button', { name: 'Save draft' }).click();

        await expect(editing(owner).getByText('Draft saved. Published work unchanged')).toBeVisible();
    });
});
