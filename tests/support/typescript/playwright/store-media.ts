import { readFileSync } from 'node:fs';
import { join } from 'node:path';
import { fileURLToPath, pathToFileURL } from 'node:url';
import { type BrowserContext, expect, type Frame, type Page } from '@playwright/test';
import { Array, Effect, Function, Option, Record, Schema, Struct, UndefinedOr } from 'effect';
import { Extension } from '#/playwright/extension';

// --- [CONSTANTS] -----------------------------------------------------------------------

const FILES = 'https://files.test';
const MESSAGE_KEY = /^__MSG_(?<key>\w+)__$/u;
const SCREENSHOT = { width: 1280, height: 800 } as const;
const TILES = [
    { name: 'small-promo-tile', width: 440, height: 280, axis: 'column', gap: 24, mark: 120, type: 72 },
    { name: 'marquee-promo-tile', width: 1400, height: 560, axis: 'row', gap: 56, mark: 280, type: 168 },
] as const;

// --- [MODELS] --------------------------------------------------------------------------

const decodeMessages = Schema.decodeEffect(Schema.fromJsonString(Schema.Record(Schema.String, Schema.Struct({ message: Schema.String }))));

// --- [OPERATIONS] ----------------------------------------------------------------------

const hosted = (file: string) => `${FILES}${new URL(file).pathname}`;

const files = (context: BrowserContext) => context.route(`${FILES}/**`, (route) => route.fulfill({ path: fileURLToPath(new URL(new URL(route.request().url()).pathname, 'file:///')), headers: { 'access-control-allow-origin': '*' } }));

const waitPaint = (target: Page | Frame) =>
    Effect.promise(() =>
        target.evaluate(() =>
            document.fonts.ready
                .then(() =>
                    Promise.all(
                        Iterator.from(document.images)
                            .filter((image) => image.currentSrc !== '')
                            .map((image) => image.decode()),
                    ),
                )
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

// --- [COMPOSITION] ---------------------------------------------------------------------

const StoreMedia = {
    hosted,
    ready: (target: Page | Frame, { canvases }: { readonly canvases?: number } = {}) =>
        Effect.gen(function* () {
            yield* Effect.forEach(Array.fromNullishOr(canvases), (count) => Effect.promise(() => expect(target.locator('canvas[data-bitmap-canvas][data-status="loaded"]')).toHaveCount(count)), { discard: true });
            yield* waitPaint(target);
        }).pipe(Effect.runPromise),
    define: (
        { color, font, fontFamily = 'Inter Variable' }: { readonly color: string; readonly font: string; readonly fontFamily?: string },
        scenes: Array.NonEmptyReadonlyArray<{
            readonly name: string;
            readonly url: string;
            readonly body?: string;
            readonly colorScheme?: 'light' | 'dark';
            readonly shows?: Parameters<Page['getByRole']>[0];
            readonly after?: (stage: { readonly page: Page; readonly extension: Extension; readonly open: (url: string, body: string) => Promise<void> }) => Promise<void>;
        }> & { readonly length: 1 | 2 | 3 | 4 | 5 },
    ) => {
        scenes.forEach(({ name, url, body, colorScheme, shows, after = () => Promise.resolve() }, index) =>
            Extension.test(`captures screenshot ${index + 1}, ${name}, at ${url}`, ({ page, context, extension, deviceScaleFactor }, { project: { outputDir } }) =>
                Effect.gen(function* () {
                    const scale = deviceScaleFactor ?? 1;
                    const open = (at: string, html: string) =>
                        context
                            .route(at, (route) => route.fulfill({ contentType: 'text/html', body: html }))
                            .then(() => page.goto(at))
                            .then(Function.constVoid);
                    yield* Effect.promise(() => files(context));
                    yield* Effect.promise(() => page.setViewportSize({ width: SCREENSHOT.width / scale, height: SCREENSHOT.height / scale }));
                    yield* Effect.promise(() => page.emulateMedia(UndefinedOr.match(colorScheme, { onUndefined: () => ({}), onDefined: (scheme) => ({ colorScheme: scheme }) })));
                    yield* UndefinedOr.match(body, {
                        onUndefined: () => Effect.promise(() => page.goto(url)),
                        onDefined: (markup) => Effect.promise(() => open(url, markup)),
                    });
                    yield* Effect.forEach(Array.fromNullishOr(shows), (role) => Effect.promise(() => extension.act(page).then(() => expect(page.getByRole(role)).toBeVisible())), { discard: true });
                    yield* Effect.promise(() => after({ page, extension, open }));
                    yield* waitPaint(page);
                    yield* Effect.promise(() => page.screenshot({ path: join(outputDir, `screenshot-${index + 1}-${name}.png`), scale: 'device', animations: 'disabled' }));
                }).pipe(Effect.runPromise),
            ),
        );
        TILES.forEach(({ name, width, height, axis, gap, mark, type }) =>
            Extension.test(`draws the ${width}x${height} ${name} from the icon and name of the built manifest`, ({ context, built: { folder, root, manifest }, deviceScaleFactor }, { project: { outputDir } }) =>
                Effect.gen(function* () {
                    const scale = deviceScaleFactor ?? 1;
                    const messages = yield* Option.fromUndefinedOr(manifest.default_locale).pipe(
                        Option.map((locale) => decodeMessages(readFileSync(join(folder, '_locales', locale, 'messages.json'), 'utf-8'))),
                        Effect.transposeOption,
                    );
                    const title = Option.fromNullishOr(MESSAGE_KEY.exec(manifest.name)?.groups?.['key']).pipe(
                        Option.flatMap((key) => Option.flatMap(messages, Record.get(key))),
                        Option.map(Struct.get('message')),
                        Option.getOrElse(() => manifest.name),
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
                            const image = new Image();
                            image.src = source;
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
