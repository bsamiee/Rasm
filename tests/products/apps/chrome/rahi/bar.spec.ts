import { once } from 'node:events';
import { createServer } from 'node:http';
import { BoundSocket } from 'node:net';
import { expect, type Page, type Worker } from '@playwright/test';
import { builtApp } from '@rasm/testing/built-app';
import { ChromeExtension } from '@rasm/testing/playwright/chrome-extension';

// --- [FIXTURES] ------------------------------------------------------------------------

const it = ChromeExtension.test(builtApp(import.meta.resolve('@rasm/rahi/package.json')).outDir).extend<{ readonly address: URL }>({
    page: async ({ page, extension }, use) => {
        await expect
            .poll(() =>
                page
                    .context()
                    .pages()
                    .map((tab) => tab.url()),
            )
            .toContain(`${extension.origin}options/page.html`);
        await use(page);
    },
    address: async ({}, use) => {
        const socket = new BoundSocket({ host: '127.0.0.1' });
        const { address, port } = socket.address();
        await using server = createServer((_, response) => {
            response.writeHead(200, { 'Content-Type': 'text/html' }).end('<!doctype html><title>Streams</title>');
        });
        await once(server.listen(socket), 'listening');
        await use(new URL(`http://${address}:${port}/streams`));
    },
});
const origin = 'https://origin.test/';
const tabs = (worker: Worker) => worker.evaluate(() => browser.tabs.query({}).then((all) => all.map(({ id, windowId, url, active }) => ({ id, windowId, url, active }))));

const open = async (page: Page, extension: ChromeExtension) => {
    await page.context().route('https://**', (route) => route.fulfill({ contentType: 'text/html', body: '<!doctype html><title>Reading</title><input autofocus>' }));
    await page.goto(origin);
    await extension.triggerAction(page);
    const [bar] = await Promise.all([page.waitForEvent('framenavigated', (frame) => frame.url().startsWith(extension.origin)), extension.dispatchCommand('open-new-tab', page)]);
    await expect(bar.getByRole('combobox')).toBeFocused();
    return bar;
};

// --- [TESTS] ---------------------------------------------------------------------------

it('keeps the field in place when the list shrinks and expands, then returns focus on Escape', async ({ page, extension, context }) => {
    const other = await context.newPage();
    await other.goto('chrome://version/');
    const bar = await open(page, extension);
    const field = bar.getByRole('combobox');
    const list = bar.getByRole('listbox');
    const tabsGroup = bar.getByRole('group', { name: 'Open tabs' });
    await expect(tabsGroup).toBeVisible();
    const initial = await field.boundingBox();
    const height = await list.evaluate((node) => node.clientHeight);
    await field.fill('unmatched query');
    await expect(bar.getByRole('option')).toHaveCount(1);
    await expect(list).not.toHaveAttribute('aria-busy', 'true');
    await expect.poll(() => list.evaluate((node) => node.clientHeight)).toBeLessThan(height);
    expect(await field.boundingBox()).toStrictEqual(initial);
    await page.addStyleTag({ content: 'html { font-size: 62.5% }' });
    await field.clear();
    await expect(tabsGroup).toBeVisible();
    expect(await field.boundingBox()).toStrictEqual(initial);
    await field.press('Escape');
    await expect(page.getByRole('textbox')).toBeFocused();
});

it('opens one address in the originating window on Enter and leaves the source intact', async ({ page, extension, context, address }) => {
    const bar = await open(page, extension);
    const worker = await extension.startWorker();
    const before = await tabs(worker);
    const field = bar.getByRole('combobox');
    await expect(field).toHaveAttribute('type', 'url');
    await field.pressSequentially(`${address.host}${address.pathname}`);
    await expect(bar.getByRole('option').first()).toHaveAccessibleName(`${address.host}${address.pathname}`);
    expect(await tabs(worker)).toStrictEqual(before);
    const [result] = await Promise.all([context.waitForEvent('page'), field.press('Enter')]);
    await expect(result).toHaveURL(address.href);
    await expect(result).toHaveTitle('Streams');
    await expect(page).toHaveURL(origin);
    const after = await tabs(worker);
    expect(after).toHaveLength(before.length + 1);
    expect(after.find((tab) => tab.url === address.href)).toMatchObject({ active: true, windowId: before.find((tab) => tab.url === origin)?.windowId });
});

it('sends a multi-word query to the default provider in one new tab', async ({ page, extension, context }) => {
    const bar = await open(page, extension);
    const worker = await extension.startWorker();
    const before = await tabs(worker);
    const query = 'frosted glass';
    const field = bar.getByRole('combobox');
    await field.pressSequentially(query);
    await expect(field).toHaveValue(query);
    await expect(bar.getByRole('option').first()).toHaveAccessibleName('Search for “frosted glass”');
    const [result] = await Promise.all([context.waitForEvent('page'), field.press('Enter')]);
    await expect(result).toHaveURL((url) => [...url.searchParams.values()].includes(query));
    const after = await tabs(worker);
    expect(after).toHaveLength(before.length + 1);
    expect(after.find((tab) => tab.url === result.url())).toMatchObject({ active: true, windowId: before.find((tab) => tab.url === origin)?.windowId });
    await expect(page).toHaveURL(origin);
});

it('keeps a background result beside its opener in the same group', async ({ page, extension, context, address }) => {
    const bar = await open(page, extension);
    const worker = await extension.startWorker();
    const groupId = await worker.evaluate(async (url) => {
        await browser.storage.sync.set({ placement: 'beside' });
        const [tab] = await browser.tabs.query({ url });
        return browser.tabs.group({ tabIds: tab?.id ?? browser.tabs.TAB_ID_NONE });
    }, origin);
    const field = bar.getByRole('combobox');
    await field.fill(address.href);
    await expect(bar.getByRole('option').first()).toHaveAccessibleName(`${address.host}${address.pathname}`);
    const [result] = await Promise.all([context.waitForEvent('page'), field.press('ControlOrMeta+Enter')]);
    await expect(result).toHaveURL(address.href);
    await expect(result).toHaveTitle('Streams');
    const group = await worker.evaluate((id) => browser.tabs.query({ groupId: id }), groupId);
    expect(group.map(({ url, active }) => ({ url, active }))).toStrictEqual([
        { url: origin, active: true },
        { url: address.href, active: false },
    ]);
});

['chrome://version/', 'chrome://newtab/'].forEach((url) =>
    it(`leaves ${url} in place and opens only over the next eligible page`, async ({ page, extension, context }) => {
        const worker = await extension.startWorker();
        await page.goto(url);
        await page.bringToFront();
        const before = await tabs(worker);
        await extension.dispatchCommand('open-new-tab', page);
        const web = await context.newPage();
        const bar = await open(web, extension);
        await expect(bar.getByRole('combobox')).toHaveValue('');
        const after = await tabs(worker);
        expect(after).toHaveLength(before.length + 1);
        expect(after.filter((tab) => tab.url !== origin)).toStrictEqual(before.map((tab) => ({ ...tab, active: false })));
        expect(await worker.evaluate(() => browser.runtime.getContexts({ contextTypes: [browser.runtime.ContextType.POPUP] }))).toStrictEqual([]);
    }),
);
