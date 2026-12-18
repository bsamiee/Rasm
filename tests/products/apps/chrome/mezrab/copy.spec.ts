import { readFileSync } from 'node:fs';
import { join } from 'node:path';
import { type BrowserContext, expect, type Page } from '@playwright/test';
import type { ChromeExtension } from '@rasm/testing/playwright/extension/chrome-extension';
import { PageActions } from '@rasm/testing/playwright/extension/page-actions';
import { Schema } from 'effect';
import { it } from '#/fixtures';

// --- [TYPES] ---------------------------------------------------------------------------

interface Reached {
    readonly tab: Page;
    readonly context: BrowserContext;
    readonly extension: ChromeExtension;
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const BEFORE = 'https://page.test/before';
const messages = Schema.decodeSync(Schema.fromJsonString(Schema.Struct({ action: Schema.Struct({ message: Schema.String }), unreadable: Schema.Struct({ message: Schema.String }), uncopied: Schema.Struct({ message: Schema.String }), unconfirmed: Schema.Struct({ message: Schema.String }) })))(
    readFileSync(join(import.meta.dirname, '../../../../../products/apps/chrome/mezrab/_locales/en/messages.json'), 'utf-8'),
);
const CLEARED = { badge: '', title: messages.action.message } as const;

// --- [COMPOSITION] ---------------------------------------------------------------------

it('copies the URL of the tab with its query, fragment, and non-ASCII characters as the URL standard serializes them', async ({ page, open, copied, extension }) => {
    await open('/café/naïve?q=ü&r=a b#ß', '<p>Article</p>');

    await PageActions.act(extension, page);

    await expect.poll(copied).toBe('https://page.test/caf%C3%A9/na%C3%AFve?q=%C3%BC&r=a%20b#%C3%9F');
});

it('copies on the first action after its service worker stopped', async ({ page, open, copied, extension }) => {
    await open('/after-idle', '<p>Idle</p>');
    await extension.stop();

    await PageActions.act(extension, page);

    await expect.poll(copied).toBe('https://page.test/after-idle');
});

(
    [
        { where: 'a chrome:// page, which activeTab never opens', reason: 'unreadable', badge: '✕', clipboard: BEFORE, reach: ({ tab }: Reached) => tab.goto('chrome://version/') },
        {
            where: 'a page whose clipboard refuses the link',
            reason: 'uncopied',
            badge: '✕',
            clipboard: BEFORE,
            reach: ({ tab, extension }: Reached) =>
                tab.goto('https://page.test/refused').then(() =>
                    extension.worker.evaluate(() => {
                        navigator.clipboard.writeText = () => Promise.reject(new DOMException('Write refused', 'NotAllowedError'));
                    }),
                ),
        },
        {
            where: 'an SVG document that is the first page its tab shows, which takes no toast',
            reason: 'unconfirmed',
            badge: '✓',
            clipboard: 'https://image.test/mark.svg',
            reach: ({ tab, context }: Reached) => context.route('https://image.test/mark.svg', (route) => route.fulfill({ contentType: 'image/svg+xml', body: '<svg xmlns="http://www.w3.org/2000/svg" width="96" height="96"><circle cx="48" cy="48" r="40"/></svg>' })).then(() => tab.goto('https://image.test/mark.svg')),
        },
    ] as const
).forEach(({ where, reason, badge, clipboard, reach }) =>
    it(`leaves ${clipboard} on the clipboard and marks the toolbar button with ${badge} and the ${reason} reason until the tab loads another page on ${where}`, async ({ page, context, open, copied, extension }) => {
        await open('/before', '<p>Before</p>');
        await PageActions.act(extension, page);
        await expect.poll(copied).toBe(BEFORE);
        const tab = await context.newPage();
        await reach({ tab, context, extension });

        await PageActions.act(extension, tab);

        await expect.poll(() => PageActions.toolbar(extension, tab)).toStrictEqual({ badge, title: messages[reason].message });
        await expect(tab.locator('mezrab-toast')).toHaveCount(0);
        await tab.goto('https://page.test/after');
        await expect.poll(() => PageActions.toolbar(extension, tab)).toStrictEqual(CLEARED);
        await page.bringToFront();
        expect(await copied()).toBe(clipboard);
    }),
);
