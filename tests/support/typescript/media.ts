import { join } from 'node:path';
import { fileURLToPath, pathToFileURL } from 'node:url';
import { layer } from '@effect/platform-node/NodeServices';
import { type BrowserContext, expect, type Page } from '@playwright/test';
import { type Array, Effect, FileSystem, Function, Option, Record, Schema } from 'effect';
import { Extension } from '#/extension';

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

const rendered = () => document.fonts.ready.then(() => Promise.all([...document.images].map((image) => image.decode())));

const still = (element: Element): Promise<void> => {
    const settled = (): Promise<void> => {
        const running = element.getAnimations({ subtree: true }).filter((animation) => animation instanceof CSSTransition && animation.playState === 'running');
        return running.length > 0
            ? Promise.allSettled(running.map(({ finished }) => finished)).then(settled)
            : Promise.resolve().then(() =>
                  element.getAnimations({ subtree: true }).forEach((animation) => {
                      animation.pause();
                  }),
              );
    };
    return settled();
};

const scene = Effect.fnUntraced(function* (
    {
        name,
        url,
        body,
        colorScheme,
        shows,
        after,
        index,
    }: {
        readonly name: string;
        readonly url: string;
        readonly body?: string;
        readonly colorScheme?: 'light' | 'dark';
        readonly shows?: Parameters<Page['getByRole']>[0];
        readonly after?: (stage: { readonly page: Page; readonly extension: Extension; readonly open: (url: string, body: string) => Promise<void> }) => Promise<void>;
        readonly index: number;
    },
    { page, context, extension, scale, outputDir }: { readonly page: Page; readonly context: BrowserContext; readonly extension: Extension; readonly scale: number; readonly outputDir: string },
) {
    const shown = Option.map(Option.fromUndefinedOr(shows), (role) => page.getByRole(role));
    const open = (at: string, html: string) =>
        context
            .route(at, (route) => route.fulfill({ contentType: 'text/html', body: html }))
            .then(() => page.goto(at))
            .then(Function.constVoid);
    yield* Effect.promise(() => files(context));
    yield* Effect.promise(() => page.setViewportSize({ width: SCREENSHOT.width / scale, height: SCREENSHOT.height / scale }));
    yield* Effect.promise(() => page.emulateMedia(colorScheme === undefined ? {} : { colorScheme }));
    yield* body === undefined ? Effect.promise(() => page.goto(url)) : Effect.promise(() => open(url, body));
    yield* shown.pipe(
        Option.map((locator) => Effect.promise(() => extension.act(page).then(() => expect(locator).toBeVisible()))),
        Effect.transposeOption,
    );
    yield* Option.fromUndefinedOr(after).pipe(
        Option.map((step) => Effect.promise(() => step({ page, extension, open }))),
        Effect.transposeOption,
    );
    yield* shown.pipe(
        Option.map((locator) => Effect.promise(() => locator.evaluate(still))),
        Effect.transposeOption,
    );
    yield* Effect.promise(() => page.evaluate(rendered));
    yield* Effect.promise(() => page.screenshot({ path: join(outputDir, `screenshot-${index + 1}-${name}.png`), scale: 'device' }));
});

const tile = Effect.fnUntraced(
    function* (
        { name, width, height, axis, gap, mark, type, color }: (typeof TILES)[number] & { readonly color: string },
        { context, built: { folder, root, manifest }, scale, outputDir }: { readonly context: BrowserContext; readonly built: { readonly folder: string; readonly root: string; readonly manifest: chrome.runtime.ManifestV3 }; readonly scale: number; readonly outputDir: string },
    ) {
        const fs = yield* FileSystem.FileSystem;
        const messages = yield* Option.fromUndefinedOr(manifest.default_locale).pipe(
            Option.map((locale) => Effect.flatMap(fs.readFileString(join(folder, '_locales', locale, 'messages.json')), Schema.decodeUnknownEffect(Messages))),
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
                `<!doctype html><html lang="en"><link rel="stylesheet" href="${hosted(import.meta.resolve('@fontsource-variable/google-sans-flex'))}"><style>:root { color-scheme: light; background: ${color}; color: white; font: 650 ${type / scale}px / 1.1 'Google Sans Flex Variable' } body { display: flex; flex-direction: ${axis}; gap: ${gap / scale}px; align-items: center; justify-content: center; block-size: 100vh; margin: 0 } svg { display: block; block-size: ${mark / scale}px; aspect-ratio: var(--ratio); background: white; mask: url("${icon}") center / contain no-repeat } h1 { margin: 0; font: inherit; letter-spacing: -0.02em }</style><svg aria-hidden="true"></svg><h1></h1>`,
            ),
        );
        yield* Effect.promise(() =>
            page.evaluate((source) => {
                const image = Object.assign(new Image(), { src: source });
                return image.decode().then(() => document.documentElement.style.setProperty('--ratio', `${image.naturalWidth} / ${image.naturalHeight}`));
            }, icon),
        );
        yield* Effect.promise(() => page.locator('h1').evaluate((heading, text) => heading.replaceChildren(text), title));
        yield* Effect.promise(() => page.evaluate(rendered));
        yield* Effect.promise(() =>
            page.locator('h1').evaluate((heading) => {
                const { x, y } = heading.getBoundingClientRect();
                const [across, down] = [x, y].map((at) => (Math.round(at * devicePixelRatio) - at * devicePixelRatio) / devicePixelRatio);
                heading.style.setProperty('translate', `${String(across)}px ${String(down)}px`);
            }),
        );
        yield* Effect.promise(() => page.screenshot({ path: join(outputDir, `${name}.png`), scale: 'device' }));
    },
    Effect.scoped,
    Effect.provide(layer),
);

// --- [COMPOSITION] ---------------------------------------------------------------------

const media = Object.assign(
    (color: string, scenes: Array.NonEmptyReadonlyArray<Omit<Parameters<typeof scene>[0], 'index'>> & { readonly length: 1 | 2 | 3 | 4 | 5 }) => {
        scenes.forEach((row, index) => Extension.test(`captures screenshot ${index + 1}, ${row.name}, at ${row.url}`, ({ page, context, extension, deviceScaleFactor }, { project: { outputDir } }) => Effect.runPromise(scene({ ...row, index }, { page, context, extension, scale: deviceScaleFactor ?? 1, outputDir }))));
        TILES.forEach((row) =>
            Extension.test(`draws the ${row.width}x${row.height} ${row.name} from the icon and name of the built manifest`, ({ context, built, deviceScaleFactor }, { project: { outputDir } }) => Effect.runPromise(tile({ ...row, color }, { context, built, scale: deviceScaleFactor ?? 1, outputDir }))),
        );
    },
    { hosted },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { media };
