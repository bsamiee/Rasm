import { expect, type Frame, type Page } from '@playwright/test';
import type { Extension } from '@rasm/testing/playwright/extension';
import { StoreMedia } from '@rasm/testing/playwright/store-media';
import varaq from '@rasm/varaq/package.json' with { type: 'json' };
import { Array, Effect } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const FONT = import.meta.resolve('@fontsource-variable/inter');

const SITES = [
    {
        host: 'journal',
        title: 'The plectrum, a short history',
        color: '#8a5a2b',
        css: 'body { background: #fbfaf7; color: #3b372e } article { max-width: 620px; margin: 0 auto; padding: 72px 32px } h1 { font-size: 46px; line-height: 1.1; color: #1d1b16 } p { font-size: 20px }',
        body: '<article><h1>The plectrum, a short history</h1><p>From the eagle quill of the medieval oud to the tortoiseshell picks of the baroque guitar, players have struck strings with whatever sounded one clean note.</p><p>The Persian mezrab still names that small striking tool, held between thumb and finger and drawn across the course in one motion.</p></article>',
    },
    {
        host: 'board',
        title: 'Spring release board',
        color: '#d6336c',
        css: 'body { background: #fff0f6 } main { display: grid; grid-template-columns: repeat(4, 1fr); gap: 20px; padding: 40px } section { display: grid; gap: 14px; align-content: start; padding: 18px; background: #fcdfea; border-radius: 16px } h2 { margin: 0; font-size: 18px } i { height: 84px; background: white; border-radius: 12px }',
        body: '<main><section><h2>Ideas</h2><i></i><i></i><i></i><i></i></section><section><h2>Doing</h2><i></i><i></i></section><section><h2>Review</h2><i></i><i></i><i></i></section><section><h2>Done</h2><i></i></section></main>',
    },
    {
        host: 'docs',
        title: 'Streams guide',
        color: '#2f6fdb',
        css: 'body { display: grid; grid-template-columns: 230px 1fr; min-height: 100vh; background: white } aside { padding: 48px 32px; line-height: 2.2; color: #6b7280; background: #f3f6fb } main { max-width: 620px; padding: 48px } h1 { font-size: 40px } pre { padding: 22px; color: #dbe7ff; background: #16203a; border-radius: 12px }',
        body: '<aside>Overview<br>Install<br>Streams<br>Sinks<br>Schedules</aside><main><h1>Streams</h1><p>A stream describes values that arrive over time, with one failure channel and the services it reads.</p><pre>numbers.pipe(\n    Stream.map(double),\n    Stream.runCollect,\n)</pre></main>',
    },
    {
        host: 'weather',
        title: 'Week ahead in Lisbon',
        color: '#0c8599',
        css: 'body { color: white; background: linear-gradient(160deg, #0b7285, #66d9e8 70%, #fff3bf) } main { padding: 64px } h1 { margin: 0; font-size: 120px; font-weight: 300 } ol { display: flex; gap: 18px; padding: 0; list-style: none } li { flex: 1; padding: 22px; text-align: center; background: rgb(255 255 255 / 0.2); border-radius: 18px }',
        body: '<main><p>Lisbon</p><h1>21°</h1><ol><li>Mon<br>20°</li><li>Tue<br>22°</li><li>Wed<br>23°</li><li>Thu<br>19°</li><li>Fri<br>18°</li><li>Sat<br>21°</li></ol></main>',
    },
    {
        host: 'mail',
        title: 'Inbox, 3 unread',
        color: '#e8590c',
        css: 'body { background: white } ul { padding: 0; margin: 0; list-style: none } li { display: grid; grid-template-columns: 180px 1fr 80px; gap: 24px; padding: 20px 40px; border-bottom: 1px solid #f1f3f5 } li:nth-child(-n + 3) { font-weight: 700; background: #fff4e6 }',
        body: '<ul><li><span>Noor</span><span>Reading group on Thursday</span><span>9:41</span></li><li><span>Ilse</span><span>Proofs for the spring issue</span><span>9:12</span></li><li><span>Tomas</span><span>Venue confirmed</span><span>8:55</span></li><li><span>Aiko</span><span>Notes from the workshop</span><span>Mon</span></li><li><span>Library</span><span>Your hold is ready</span><span>Mon</span></li><li><span>Press</span><span>Paper samples arrive Friday</span><span>Sun</span></li><li><span>Ren</span><span>Photos from the studio</span><span>Sun</span></li></ul>',
    },
    {
        host: 'records',
        title: 'New records this week',
        color: '#5f3dc4',
        css: 'body { color: #f8f9fa; background: #171321 } main { padding: 40px } div { display: grid; grid-template-columns: repeat(5, 1fr); gap: 22px } i { aspect-ratio: 1; border-radius: 14px; background: conic-gradient(from calc(sibling-index() * 70deg), oklch(62% 0.2 calc(sibling-index() * 47deg)), oklch(38% 0.14 calc(sibling-index() * 47deg + 80deg)), oklch(62% 0.2 calc(sibling-index() * 47deg))) }',
        body: '<main><h1>New this week</h1><div><i></i><i></i><i></i><i></i><i></i><i></i><i></i><i></i><i></i><i></i></div></main>',
    },
    {
        host: 'garden',
        title: 'Planting calendar',
        color: '#2b8a3e',
        css: 'body { background: #ebfbee } main { padding: 40px } div { display: grid; grid-template-columns: repeat(7, 1fr); gap: 10px } i { height: 88px; background: white; border-radius: 12px } i:nth-child(5n + 2) { background: #8ce99a } i:nth-child(7n + 4) { background: #ffe066 }',
        body: `<main><h1>April</h1><div>${'<i></i>'.repeat(28)}</div></main>`,
    },
    {
        host: 'ledger',
        title: 'Quarter in numbers',
        color: '#1864ab',
        css: 'body { background: #f8f9fa } main { padding: 40px } div { display: flex; gap: 18px; align-items: end; height: 360px; padding: 32px; background: white; border-radius: 18px } i { flex: 1; height: calc(30% + 7% * mod(sibling-index() * 5, 9)); background: #4dabf7; border-radius: 8px 8px 0 0 }',
        body: `<main><h1>Quarter in numbers</h1><div>${'<i></i>'.repeat(14)}</div></main>`,
    },
] as const;

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [SITES]

const address = ({ host }: (typeof SITES)[number]) => `https://${host}.example/`;

const markup = ({ title, color, css, body }: (typeof SITES)[number]) =>
    `<!doctype html><html lang="en"><meta charset="utf-8"><title>${title}</title><link rel="icon" href="data:image/svg+xml,${encodeURIComponent(`<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 32 32"><rect width="32" height="32" rx="9" fill="${color}"/><circle cx="16" cy="16" r="7" fill="white"/></svg>`)}"><link rel="stylesheet" href="${StoreMedia.hosted(FONT)}"><style>:root { color-scheme: light; font: 17px / 1.6 'Inter Variable' } body { margin: 0; min-height: 100vh } ${css}</style>${body}`;

// --- [PANEL]

const staged = (drive: (stage: { readonly page: Page; readonly extension: Extension }, panel: Frame) => Effect.Effect<unknown>) => (stage: { readonly page: Page; readonly extension: Extension }) =>
    Effect.gen(function* () {
        const { page, extension } = stage;
        const context = page.context();
        const others = SITES.slice(1).toReversed();
        const open = context.pages().filter((one) => one !== page);
        const added = yield* Effect.forEach(others.slice(open.length), () => Effect.promise(() => context.newPage()));
        yield* Effect.forEach(SITES, (site) => Effect.promise(() => context.route(address(site), (route) => route.fulfill({ contentType: 'text/html', body: markup(site) }))), { discard: true });
        yield* Effect.forEach(
            Array.zip([...open, ...added, page], [...others, SITES[0]]),
            ([tab, site]) =>
                Effect.gen(function* () {
                    const url = address(site);
                    yield* Effect.promise(() => tab.goto(url));
                    yield* Effect.promise(() => tab.evaluate("document.fonts.load('1em Inter Variable')"));
                    yield* Effect.promise(() => tab.bringToFront());
                    yield* Effect.promise(() =>
                        expect
                            .poll(
                                async () => {
                                    const worker = await extension.liveWorker();
                                    return worker.evaluate((targetUrl) => {
                                        const opened = Promise.withResolvers<IDBDatabase>();
                                        const openDb = indexedDB.open('keyval-store');
                                        openDb.addEventListener('upgradeneeded', () => openDb.transaction?.abort(), { once: true });
                                        openDb.addEventListener('error', () => opened.reject(openDb.error), { once: true });
                                        openDb.addEventListener('success', () => opened.resolve(openDb.result), { once: true });
                                        return opened.promise
                                            .then((db) => Promise.try(() => db.transaction('keyval', 'readonly').objectStore('keyval').getKey(targetUrl)).finally(() => db.close()))
                                            .then((req) => {
                                                const found = Promise.withResolvers<boolean>();
                                                req.addEventListener('error', () => found.resolve(false), { once: true });
                                                req.addEventListener('success', () => found.resolve(req.result === targetUrl), { once: true });
                                                return found.promise;
                                            })
                                            .catch(() => false);
                                    }, url);
                                },
                                { timeout: 0 },
                            )
                            .toBe(true),
                    );
                }),
            { discard: true },
        );
        const [panel] = yield* Effect.all([Effect.promise(() => page.waitForEvent('framenavigated', (frame) => frame.url().startsWith(`chrome-extension://${extension.id}/`))), Effect.promise(() => extension.command('cycle-forward', page))], { concurrency: 'unbounded' });
        yield* Effect.promise(() => expect(panel.locator('.query-input')).toBeFocused());
        yield* Effect.promise(() => expect(panel.locator('.telemetry-count')).toContainText(`/${SITES.length}`));
        yield* drive(stage, panel);
        yield* Effect.all([Effect.promise(() => expect.poll(() => panel.evaluate('document.getAnimations().length')).toBe(0)), Effect.promise(() => expect.poll(() => extension.evaluate(page, "browser.dom.openOrClosedShadowRoot(document.querySelector('varaq-switcher')).getAnimations().length")).toBe(0))]);
        yield* Effect.promise(() => expect(panel.locator('.card[aria-selected="true"] canvas[data-status="loaded"]')).toBeVisible());
        yield* Effect.promise(() => expect(panel.locator('.card:not(:has(canvas[data-status="loaded"]))')).toHaveCount(0));
        yield* Effect.promise(() => StoreMedia.ready(panel));
    }).pipe(Effect.runPromise);

// --- [COMPOSITION] ---------------------------------------------------------------------

const stage = { url: address(SITES[0]), body: markup(SITES[0]) };

StoreMedia.define({ color: varaq.config.brand, font: FONT }, [
    { ...stage, name: 'switch', after: staged(() => Effect.void) },
    {
        ...stage,
        name: 'cycle-dark',
        colorScheme: 'dark',
        after: staged((_, panel) =>
            Effect.repeat(
                Effect.promise(() => panel.locator('.query-input').press('ArrowRight')),
                { times: 2 },
            ),
        ),
    },
    { ...stage, name: 'filter', after: staged(({ page }, panel) => Effect.promise(() => page.keyboard.type('re')).pipe(Effect.andThen(Effect.promise(() => expect(panel.locator('.telemetry-count')).not.toContainText(`/${SITES.length}`))))) },
]);
