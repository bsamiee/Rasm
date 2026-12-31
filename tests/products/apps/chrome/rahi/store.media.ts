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
        host: 'weather',
        title: 'Lisbon forecast',
        color: '#108abc',
        css: `
            body { min-height: 100vh; color: white; background: linear-gradient(160deg, light-dark(#00638e, #0c203f), light-dark(#63c1d5, #204170) 56%, light-dark(#f9d09c, #966a82) 86%) }
            main { padding: 64px 80px }
            h1 { font-size: 36px; font-weight: 500; margin: 0 }
            strong { display: block; font-size: 120px; line-height: 1.15; font-weight: 300; letter-spacing: -.065em }
            aside { position: fixed; inset: auto 80px 56px; display: flex; justify-content: space-between; padding-block: 28px; border-top: 1px solid #ffffff70 }
            aside span { display: grid; gap: 8px; font-size: 22px; text-align: center }
            small { font-size: 15px }
            body::before, body::after { content: ''; position: fixed; z-index: -1 }
            body::before { inset: 13% 13% auto auto; width: 140px; aspect-ratio: 1; border-radius: 50%; background: light-dark(#ffe3a2, #dfedff); box-shadow: 0 0 100px 64px light-dark(#ffda8d66, #b9e2ff26) }
            body::after { inset: 45% 0 0; background: radial-gradient(ellipse 95% 103% at 10% 121%, light-dark(#195071, #0b1832) 90%, transparent 90.2%), radial-gradient(ellipse 90% 98% at 98% 100%, light-dark(#2b7590, #152d51) 84%, transparent 84.2%) }
        `,
        body: `<main><h1>Lisbon</h1><strong>21°</strong>Clear skies</main><aside>${[21, 21, 20, 18, 18, 17, 16, 15, 15].map((temperature, index) => `<span><small>${index + 14}:00</small>${temperature}°</span>`).join('')}</aside>`,
    },
    { host: 'journal', title: 'The plectrum, a short history', color: '#d28c48' },
    { host: 'docs', title: 'Streams guide', color: '#8953e4' },
    { host: 'maps', title: 'Tram routes in Lisbon', color: '#16a080' },
    { host: 'studio', title: 'Field recordings', color: '#e35566' },
] as const;

const address = ({ host }: (typeof SITES)[number]) => `https://${host}.example/`;

const markup = (site: (typeof SITES)[number]) => {
    const icon = `<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 32 32"><rect width="32" height="32" rx="8" fill="${site.color}"/><text x="16" y="23" fill="white" text-anchor="middle" font-family="sans-serif" font-weight="bold" font-size="20">${site.host.slice(0, 1).toUpperCase()}</text></svg>`;
    return `<!doctype html><html lang="en"><meta charset="utf-8"><title>${site.title}</title><link rel="icon" href="data:image/svg+xml,${encodeURIComponent(icon)}"><link rel="stylesheet" href="${new URL(FONT).pathname}"><style>:root { color-scheme: light dark; font: 16px / 1.6 'Inter Variable' } body { margin: 0 } ${'css' in site ? site.css : ''}</style>${'body' in site ? site.body : site.title}</html>`;
};

const stage = { url: address(SITES[0]), body: markup(SITES[0]) };

const showBar =
    (surface: 'page' | 'tab', typed = '') =>
    async (page: Page, extension: ChromeExtension) => {
        const context = page.context();
        const others = SITES.slice(1);
        const open = context.pages().filter((one) => one !== page);
        const added = await Promise.all(others.slice(open.length).map(() => context.newPage()));
        await Promise.all(others.map((site) => context.route(address(site), (route) => route.fulfill({ contentType: 'text/html', body: markup(site) }))));
        await Promise.all([...open, ...added].slice(0, others.length).map((tab, index) => tab.goto(address(others[index] ?? SITES[0]))));
        await page.bringToFront();
        await (surface === 'page' ? extension.triggerAction(page) : page.goto('chrome://newtab/'));
        await extension.dispatchCommand('open-new-tab', page);
        const isBar = (frame: Frame) => frame.url().startsWith(`${extension.origin}bar/page.html`);
        const bar = page.frames().find(isBar) ?? (await page.waitForEvent('framenavigated', isBar));
        await expect(bar.getByRole('combobox')).toBeFocused();
        await page.keyboard.type(typed);
        await expect(bar.getByRole('option').first()).toBeVisible();
        await expect.poll(() => bar.evaluate('document.getAnimations().length')).toBe(0);
    };

// --- [TESTS] ---------------------------------------------------------------------------

storeMedia({ folder: outDir, mark: join(root, 'icons/mark.svg'), color: rahi.config.brand, font: FONT }, [
    { ...stage, name: 'over-page', after: showBar('page') },
    { ...stage, name: 'over-page-dark', colorScheme: 'dark', after: showBar('page', 'lisbon') },
    { ...stage, name: 'new-tab', after: showBar('tab', 'docs.example/streams') },
    { ...stage, name: 'new-tab-dark', colorScheme: 'dark', after: showBar('tab') },
]);
