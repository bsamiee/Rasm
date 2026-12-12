import { readFileSync } from 'node:fs';
import { join } from 'node:path';
import { fileURLToPath, pathToFileURL } from 'node:url';
import { type BrowserContext, expect, type Frame, type Page } from '@playwright/test';
import { type Array, Effect, Function, Option, Record, Schema } from 'effect';
import { Extension } from '#/playwright/extension';

// --- [TYPES] ---------------------------------------------------------------------------

interface StoreScene {
    readonly name: string;
    readonly url: string;
    readonly body?: string;
    readonly colorScheme?: 'light' | 'dark';
    readonly shows?: Parameters<Page['getByRole']>[0];
    readonly after?: (stage: { readonly page: Page; readonly extension: Extension; readonly open: (url: string, body: string) => Promise<void> }) => Promise<void>;
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const FILES = 'https://files.test';
const SCREENSHOT = { width: 1280, height: 800 } as const;
const TILES = [
    { name: 'small-promo-tile', width: 440, height: 280, axis: 'column', gap: 24, mark: 120, type: 72 },
    { name: 'marquee-promo-tile', width: 1400, height: 560, axis: 'row', gap: 56, mark: 280, type: 168 },
] as const;

// --- [MODELS] --------------------------------------------------------------------------

const Messages = Schema.fromJsonString(Schema.Record(Schema.String, Schema.Struct({ message: Schema.String })));

// --- [OPERATIONS] ----------------------------------------------------------------------

const hosted = (file: string) => `${FILES}${new URL(file).pathname}`;

const files = (context: BrowserContext) => context.route(`${FILES}/**`, (route) => route.fulfill({ path: fileURLToPath(new URL(new URL(route.request().url()).pathname, 'file:///')), headers: { 'access-control-allow-origin': '*' } }));

const waitPaint = (target: Page | Frame) =>
    Effect.promise(() =>
        target.evaluate(() =>
            document.fonts.ready
                .then(() => Promise.all([...document.images].filter((image) => image.currentSrc !== '').map((image) => image.decode())))
                .then(() => {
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

const captureScene = Effect.fnUntraced(function* (
    { name, url, body, colorScheme, shows, after, index }: StoreScene & { readonly index: number },
    { page, context, extension, scale, outputDir }: { readonly page: Page; readonly context: BrowserContext; readonly extension: Extension; readonly scale: number; readonly outputDir: string },
) {
    const open = (at: string, html: string) =>
        context
            .route(at, (route) => route.fulfill({ contentType: 'text/html', body: html }))
            .then(() => page.goto(at))
            .then(Function.constVoid);
    yield* Effect.promise(() => files(context));
    yield* Effect.promise(() => page.setViewportSize({ width: SCREENSHOT.width / scale, height: SCREENSHOT.height / scale }));
    yield* Effect.promise(() => page.emulateMedia(colorScheme === undefined ? {} : { colorScheme }));
    yield* body === undefined ? Effect.promise(() => page.goto(url)) : Effect.promise(() => open(url, body));
    if (shows !== undefined) {
        yield* Effect.promise(() => extension.act(page).then(() => expect(page.getByRole(shows)).toBeVisible()));
    }
    if (after !== undefined) {
        yield* Effect.promise(() => after({ page, extension, open }));
    }
    yield* waitPaint(page);
    yield* Effect.promise(() => page.screenshot({ path: join(outputDir, `screenshot-${index + 1}-${name}.png`), scale: 'device', animations: 'disabled' }));
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const StoreMedia = {
    hosted,
    ready: (target: Page | Frame, options?: { readonly canvases?: number }) =>
        Effect.gen(function* () {
            const canvases = options?.canvases;
            if (canvases !== undefined) {
                yield* Effect.promise(() => expect(target.locator('canvas[data-bitmap-canvas][data-status="loaded"]')).toHaveCount(canvases));
            }
            yield* waitPaint(target);
        }).pipe(Effect.runPromise),
    define: ({ color, font, fontFamily = 'Inter Variable' }: { readonly color: string; readonly font: string; readonly fontFamily?: string }, scenes: Array.NonEmptyReadonlyArray<StoreScene> & { readonly length: 1 | 2 | 3 | 4 | 5 }) => {
        scenes.forEach((row, index) =>
            Extension.test(`captures screenshot ${index + 1}, ${row.name}, at ${row.url}`, ({ page, context, extension, deviceScaleFactor }, { project: { outputDir } }) => Effect.runPromise(captureScene({ ...row, index }, { page, context, extension, scale: deviceScaleFactor ?? 1, outputDir }))),
        );
        TILES.forEach(({ name, width, height, axis, gap, mark, type }) =>
            Extension.test(`draws the ${width}x${height} ${name} from the icon and name of the built manifest`, ({ context, built: { folder, root, manifest }, deviceScaleFactor }, { project: { outputDir } }) =>
                Effect.gen(function* () {
                    const scale = deviceScaleFactor ?? 1;
                    const messages = yield* Option.fromUndefinedOr(manifest.default_locale).pipe(
                        Option.map((locale) => Schema.decodeEffect(Messages)(readFileSync(join(folder, '_locales', locale, 'messages.json'), 'utf-8'))),
                        Effect.transposeOption,
                    );
                    const title = Option.fromNullishOr(/^__MSG_(?<key>\w+)__$/u.exec(manifest.name)?.groups?.['key']).pipe(
                        Option.flatMap((key) => Option.flatMap(messages, Record.get(key))),
                        Option.match({ onNone: () => manifest.name, onSome: ({ message }) => message }),
                    );
                    const icon = hosted(pathToFileURL(join(root, 'icons', 'mark.svg')).href);
                    yield* Effect.promise(() => files(context));
                    const page = yield* Effect.acquireDisposable(Effect.promise(() => context.newPage()));
                    yield* Effect.promise(() => page.setViewportSize({ width: width / scale, height: height / scale }));
                    yield* Effect.promise(() =>
                        page.setContent(
                            `<!doctype html><html lang="en"><link rel="stylesheet" href="${hosted(font)}"><style>:root { color-scheme: light; background: ${color}; color: white; font: 650 ${type / scale}px / 1.1 '${fontFamily}' } body { display: flex; flex-direction: ${axis}; gap: ${gap / scale}px; align-items: center; justify-content: center; block-size: 100vh; margin: 0 } svg { display: block; block-size: ${mark / scale}px; aspect-ratio: var(--ratio); background: white; mask: url("${icon}") center / contain no-repeat } h1 { margin: 0; font: inherit; letter-spacing: -0.02em }</style><svg aria-hidden="true"></svg><h1></h1>`,
                        ),
                    );
                    yield* Effect.promise(() =>
                        page.evaluate((source) => {
                            const image = Object.assign(new Image(), { src: source });
                            return image.decode().then(() => document.documentElement.style.setProperty('--ratio', `${image.naturalWidth} / ${image.naturalHeight}`));
                        }, icon),
                    );
                    yield* Effect.promise(() => page.locator('h1').evaluate((heading, text) => heading.replaceChildren(text), title));
                    yield* waitPaint(page);
                    yield* Effect.promise(() =>
                        page.locator('h1').evaluate((heading) => {
                            const { x, y } = heading.getBoundingClientRect();
                            const [across, down] = [x, y].map((at) => (Math.round(at * devicePixelRatio) - at * devicePixelRatio) / devicePixelRatio);
                            heading.style.setProperty('translate', `${String(across)}px ${String(down)}px`);
                        }),
                    );
                    yield* Effect.promise(() => page.screenshot({ path: join(outputDir, `${name}.png`), scale: 'device' }));
                }).pipe(Effect.scoped, Effect.runPromise),
            ),
        );
    },
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { StoreMedia };
