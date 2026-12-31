import { join } from 'node:path';
import { expect, type Frame, type Page } from '@playwright/test';
import rahi from '@rasm/rahi/package.json' with { type: 'json' };
import { builtApp } from '@rasm/testing/built-app';
import type { ChromeExtension } from '@rasm/testing/playwright/chrome-extension';
import { storeMedia } from '@rasm/testing/playwright/store-media';

// --- [FIXTURES] ------------------------------------------------------------------------

const FONT = import.meta.resolve('@fontsource-variable/inter');
const { root, outDir } = builtApp(import.meta.resolve('@rasm/rahi/package.json'));

const SITES = [
    {
        host: 'journal',
        title: 'The plectrum, a short history',
        css: 'body { background: #fbfaf7; color: #3b372e } article { max-width: 620px; margin: 0 auto; padding: 72px 32px } h1 { font-size: 46px; line-height: 1.1; color: #1d1b16 } p { font-size: 20px }',
        body: '<article><h1>The plectrum, a short history</h1><p>From the eagle quill of the medieval oud to the tortoiseshell picks of the baroque guitar, players have struck strings with whatever sounded one clean note.</p></article>',
    },
    {
        host: 'docs',
        title: 'Streams guide',
        css: 'body { display: grid; grid-template-columns: 230px 1fr; min-height: 100vh; background: white } aside { padding: 48px 32px; line-height: 2.2; color: #6b7280; background: #f3f6fb } main { max-width: 620px; padding: 48px } h1 { font-size: 40px }',
        body: '<aside>Overview<br>Install<br>Streams<br>Sinks<br>Schedules</aside><main><h1>Streams</h1><p>A stream describes values that arrive over time, with one failure channel and the services it reads.</p></main>',
    },
    { host: 'weather', title: 'Week ahead in Lisbon', css: 'body { color: white; background: linear-gradient(160deg, #0b7285, #66d9e8 70%, #fff3bf) } main { padding: 64px } h1 { margin: 0; font-size: 120px; font-weight: 300 }', body: '<main><p>Lisbon</p><h1>21°</h1></main>' },
] as const;

const address = ({ host }: (typeof SITES)[number]) => `https://${host}.example/`;

const markup = ({ title, css, body }: (typeof SITES)[number]) => `<!doctype html><html lang="en"><meta charset="utf-8"><title>${title}</title><link rel="stylesheet" href="${new URL(FONT).pathname}"><style>:root { color-scheme: light; font: 16px / 1.6 'Inter Variable' } body { margin: 0 } ${css}</style>${body}</html>`;

const stage = { url: address(SITES[0]), body: markup(SITES[0]) };

const showBar = (typed: string) => async (page: Page, extension: ChromeExtension) => {
    const context = page.context();
    const others = SITES.slice(1);
    const open = context.pages().filter((one) => one !== page);
    const added = await Promise.all(others.slice(open.length).map(() => context.newPage()));
    await Promise.all(SITES.map((site) => context.route(address(site), (route) => route.fulfill({ contentType: 'text/html', body: markup(site) }))));
    await Promise.all([...open, ...added].slice(0, others.length).map((tab, index) => tab.goto(address(others[index] ?? SITES[0]))));
    await page.bringToFront();
    await extension.triggerAction(page);
    const isBar = (frame: Frame) => frame.url().startsWith(`${extension.origin}bar/page.html`);
    const bar = page.frames().find(isBar) ?? (await page.waitForEvent('framenavigated', isBar));
    await expect(bar.getByRole('combobox')).toBeFocused();
    await page.keyboard.type(typed);
    await expect(bar.getByRole('option').first()).toBeVisible();
    await expect.poll(() => bar.evaluate('document.getAnimations().length')).toBe(0);
};

// --- [TESTS] ---------------------------------------------------------------------------

storeMedia({ folder: outDir, mark: join(root, 'icons/mark.svg'), color: rahi.config.brand, font: FONT }, [
    { ...stage, name: 'open', after: showBar('') },
    { ...stage, name: 'search-dark', colorScheme: 'dark', after: showBar('stream') },
    { ...stage, name: 'address', after: showBar('docs.example/install') },
]);
