import { readFileSync, statSync } from 'node:fs';
import { join } from 'node:path';
import { fileURLToPath } from 'node:url';
import type { Page } from '@playwright/test';
import { type Array, Option, Record, Schema } from 'effect';
import { ChromeExtension } from '#/playwright/chrome-extension';

// --- [VALUES] --------------------------------------------------------------------------

const MESSAGE_KEY = /^__MSG_(?<key>\w+)__$/v;
const TILES = [
    { name: 'small-promo-tile', width: 440, height: 280, axis: 'column', markScale: 3 / 7 },
    { name: 'marquee-promo-tile', width: 1400, height: 560, axis: 'row', markScale: 1 / 2 },
] as const;

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeManifest = Schema.decodeSync(Schema.fromJsonString(Schema.Struct({ name: Schema.NonEmptyString, default_locale: Schema.optionalKey(Schema.NonEmptyString) })));
const decodeMessages = Schema.decodeSync(Schema.fromJsonString(Schema.Record(Schema.String, Schema.Struct({ message: Schema.String }))));

const filePath = ({ pathname }: URL) => fileURLToPath(new URL(pathname, 'file:///'));

const openPage = async (page: Page, url: string, body: string, { width, height, scale }: { readonly width: number; readonly height: number; readonly scale: number }) => {
    const context = page.context();
    await context.route(
        (requested) => statSync(filePath(requested), { throwIfNoEntry: false })?.isFile() === true,
        (route) => route.fulfill({ path: filePath(new URL(route.request().url())) }),
    );
    await context.route(url, (route) => route.fulfill({ contentType: 'text/html', body }));
    await page.setViewportSize({ width: width / scale, height: height / scale });
    await page.goto(url);
};

const waitForPaint = (page: Page) =>
    Promise.all(
        page.frames().map((frame) =>
            frame.evaluate(async () => {
                await document.fonts.ready;
                await Promise.all([...document.images].filter((image) => image.currentSrc !== '').map((image) => image.decode()));
                const { promise, resolve } = Promise.withResolvers<void>();
                requestAnimationFrame(() => {
                    requestAnimationFrame(() => {
                        resolve();
                    });
                });
                return promise;
            }),
        ),
    );

const storeMedia = (
    { folder, mark: icon, color, font }: { readonly folder: string; readonly mark: string; readonly color: string; readonly font: string },
    scenes: Array.NonEmptyReadonlyArray<{ readonly name: string; readonly url: string; readonly body: string; readonly colorScheme?: 'light' | 'dark'; readonly after: (page: Page, extension: ChromeExtension) => Promise<unknown> }> & { readonly length: 1 | 2 | 3 | 4 | 5 },
) => {
    const extensionTest = ChromeExtension.test(folder);
    scenes.forEach(({ name, url, body, colorScheme = 'light', after }, index) =>
        extensionTest(`captures screenshot ${index + 1}, ${name}, at ${url}`, async ({ page, extension, deviceScaleFactor }, { project: { outputDir } }) => {
            await page.emulateMedia({ colorScheme });
            await openPage(page, url, body, { width: 1280, height: 800, scale: deviceScaleFactor ?? 1 });
            await after(page, extension);
            await waitForPaint(page);
            await page.screenshot({ path: join(outputDir, `screenshot-${index + 1}-${name}.png`), scale: 'device', animations: 'disabled' });
        }),
    );
    TILES.forEach(({ name, width, height, axis, markScale }) =>
        extensionTest(`draws the ${width}x${height} ${name} from the icon and name of the built manifest`, async ({ page, deviceScaleFactor }, { project: { outputDir } }) => {
            const manifest = decodeManifest(readFileSync(join(folder, 'manifest.json'), 'utf-8'));
            const scale = deviceScaleFactor ?? 1;
            const mark = Math.round(height * markScale);
            const title = Option.all([Option.fromNullishOr(MESSAGE_KEY.exec(manifest.name)?.groups?.['key']), Option.fromUndefinedOr(manifest.default_locale)]).pipe(
                Option.flatMap(([key, locale]) => Record.get(decodeMessages(readFileSync(join(folder, '_locales', locale, 'messages.json'), 'utf-8')), key)),
                Option.match({ onNone: () => manifest.name, onSome: ({ message }) => message }),
            );
            await openPage(
                page,
                'https://tile.test/',
                `<!doctype html><html lang="en"><link rel="stylesheet" href="${new URL(font).pathname}"><style>:root { color-scheme: light; background: ${color}; color: white; font: 650 ${Math.round(mark * 0.6) / scale}px / 1.1 var(--font-family, sans-serif) } body { display: flex; flex-direction: ${axis}; gap: ${Math.round(mark * 0.2) / scale}px; align-items: center; justify-content: center; block-size: 100vh; margin: 0 } svg { display: block; block-size: ${mark / scale}px; aspect-ratio: var(--ratio); background: white; mask: url("${icon}") center / contain no-repeat } h1 { margin: 0; font: inherit; letter-spacing: -0.02em }</style><svg aria-hidden="true"></svg><h1></h1>`,
                { width, height, scale },
            );
            await page.evaluate(
                async ([source, text]) => {
                    const { style } = document.documentElement;
                    const family = Iterator.from(document.fonts)
                        .map((face) => face.family.replaceAll(/["']/gv, ''))
                        .find((entry) => entry !== '');
                    style.setProperty('--font-family', family === undefined ? 'sans-serif' : `'${family}'`);
                    document.querySelector('h1')?.replaceChildren(text);
                    const image = new Image();
                    image.src = source;
                    await image.decode();
                    style.setProperty('--ratio', `${image.naturalWidth} / ${image.naturalHeight}`);
                },
                [icon, title] as const,
            );
            await waitForPaint(page);
            await page.locator('h1').evaluate((heading) => {
                const { x, y } = heading.getBoundingClientRect();
                const [across, down] = [x, y].map((at) => (Math.round(at * devicePixelRatio) - at * devicePixelRatio) / devicePixelRatio);
                heading.style.setProperty('translate', `${String(across)}px ${String(down)}px`);
            });
            await page.screenshot({ path: join(outputDir, `${name}.png`), scale: 'device' });
        }),
    );
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { storeMedia };
