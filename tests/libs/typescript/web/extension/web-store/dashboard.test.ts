import { createSecureServer } from 'node:http2';
import { basename, join } from 'node:path';
import { make } from '@effect/platform-node/NodeHttpServer';
import { layer } from '@effect/platform-node/NodeServices';
import { assert, it } from '@effect/vitest';
import { runProcess } from '@rasm/process/run';
import { DevTools } from '@rasm/web-extension/devtools.node';
import { WebStoreDashboard } from '@rasm/web-extension/web-store/dashboard.node';
import { WebStoreItem } from '@rasm/web-extension/web-store/item';
import { Array, Duration, Effect, FileSystem, Option, Ref, Schema, Stream } from 'effect';
import { HttpClient, HttpClientResponse, HttpRouter, HttpServer, HttpServerResponse } from 'effect/http';
import sharp from 'sharp';
import { prepareChrome } from '#/prepare-chrome';

// --- [TYPES] ---------------------------------------------------------------------------

const Tab = Schema.Struct({
    fields: Schema.Record(Schema.String, Schema.String),
    choices: Schema.optionalKey(Schema.Record(Schema.String, Schema.Struct({ value: Schema.String, options: Schema.Array(Schema.String) }))),
    checks: Schema.optionalKey(Schema.Record(Schema.String, Schema.Boolean)),
    images: Schema.optionalKey(Schema.Record(Schema.String, Schema.Struct({ drop: Schema.String, many: Schema.Boolean, urls: Schema.Array(Schema.String) }))),
});

const DashboardItem = Schema.Struct({ status: Schema.String, blocked: Schema.optionalKey(Schema.String), listing: Tab, privacy: Tab });

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeItem = Schema.decodeUnknownEffect(DashboardItem);

// --- [FIXTURES] ------------------------------------------------------------------------

const DASHBOARD = '/webstore/devconsole';
const ID = 'jpignaibiiemhngfjkcpokkamffknabf';
const IMAGES = 'https://chrome.google.com/images';
const ITEM = WebStoreItem.make({ category: 'Developer Tools', description: 'Measures a drawing', purpose: 'Measure drawings', justifications: { storage: 'Keeps the last scale' }, dataUsage: ['Web history'] });
const URLS = { homepage: 'https://drawings.test/tools', support: 'https://drawings.test/issues', privacy: 'https://drawings.test/PRIVACY.md' };

const SHOWN: typeof DashboardItem.Type = {
    status: 'Draft',
    listing: {
        fields: { 'Description*': 'Measures', 'Homepage URL': URLS.homepage, 'Support URL': URLS.support },
        choices: { Category: { value: 'Tools', options: ['Tools', 'Developer Tools'] } },
        images: { 'Store icon': { drop: 'Store icon', many: false, urls: [`${IMAGES}/icon`] }, Screenshot: { drop: 'Global screenshots', many: true, urls: [`${IMAGES}/old`] } },
    },
    privacy: { fields: { 'Single purpose description*': 'Measure drawings', 'storage justification*': 'Keeps the last scale', 'Privacy policy URL*': '' }, checks: { Location: true, 'Web history': false, 'I certify that these disclosures are true': false } },
};

const drawPng = (background: string, compressionLevel = 9) =>
    Effect.promise(() =>
        sharp({ create: { width: 128, height: 128, channels: 4, background } })
            .png({ compressionLevel })
            .toBuffer()
            .then((bytes) => Uint8Array.from(bytes)),
    );

const imageClient = (images: ReadonlyMap<string, Uint8Array<ArrayBuffer>>) => HttpClient.make((request, { href }) => Effect.succeed(HttpClientResponse.fromWeb(request, new Response(images.get(href.slice(IMAGES.length + 1).replace('=s0', '')) ?? null))));

const openDashboard = Effect.fnUntraced(function* (item: typeof DashboardItem.Type = SHOWN) {
    const fs = yield* FileSystem.FileSystem;
    const folder = yield* fs.makeTempDirectoryScoped();
    const key = join(folder, 'key.pem');
    const cert = join(folder, 'cert.pem');
    yield* runProcess(['openssl', 'req', '-x509', '-newkey', 'ec', '-pkeyopt', 'ec_paramgen_curve:P-256', '-nodes', '-subj', '/CN=chrome.google.com', '-keyout', key, '-out', cert]);
    const tls = yield* Effect.all({ key: fs.readFileString(key), cert: fs.readFileString(cert) });
    const page = HttpServerResponse.html(yield* fs.readFileString(join(import.meta.dirname, 'developer-dashboard.html')));
    const items = new Map([[ID, item]]);
    const images = new Map([
        ['icon', yield* drawPng('#2458a4', 0)],
        ['old', yield* drawPng('#888888')],
    ]);
    const archives = yield* Ref.make(Array.empty<string>());
    const routes = HttpRouter.addAll([
        HttpRouter.route('GET', DASHBOARD, Effect.succeed(HttpServerResponse.redirect(`${DASHBOARD}/publisher-7`))),
        HttpRouter.route('GET', `${DASHBOARD}/*`, Effect.succeed(page)),
        HttpRouter.route('GET', '/items/:id', ({ url }) => Effect.succeed(HttpServerResponse.jsonUnsafe(items.get(basename(url))))),
        HttpRouter.route('POST', '/items/:id', ({ url, json }) =>
            json.pipe(
                Effect.flatMap(decodeItem),
                Effect.orDie,
                Effect.map((saved) => HttpServerResponse.jsonUnsafe({ saved: items.set(basename(url), saved).size })),
            ),
        ),
        HttpRouter.route('POST', '/items', ({ text }) =>
            text.pipe(
                Effect.orDie,
                Effect.flatMap((archive) => Ref.update(archives, Array.append(archive))),
                Effect.as(HttpServerResponse.jsonUnsafe({ id: ID })),
            ),
        ),
        HttpRouter.route('GET', '/images/:name', ({ url }) => Effect.succeed(HttpServerResponse.uint8Array(images.get(basename(url, '=w200')) ?? new Uint8Array(), { contentType: 'image/png' }))),
        HttpRouter.route('POST', '/images', ({ arrayBuffer }) =>
            arrayBuffer.pipe(
                Effect.orDie,
                Effect.map((bytes) => {
                    const name = `upload-${images.size}`;
                    images.set(name, new Uint8Array(bytes));
                    return HttpServerResponse.jsonUnsafe({ url: `${IMAGES}/${name}` });
                }),
            ),
        ),
    ]);
    const server = yield* make(() => createSecureServer({ ...tls, allowHTTP1: true }), { port: 0, host: '127.0.0.1' });
    yield* server.serve(yield* HttpRouter.toHttpEffect(routes));
    const { host } = new URL(HttpServer.formatAddress(server.address));
    const start = yield* prepareChrome;
    yield* start(`--host-resolver-rules=MAP chrome.google.com:443 ${host}`, '--ignore-certificate-errors');
    const dashboard = yield* WebStoreDashboard.open;
    yield* DevTools.invoke('select_page', `${dashboard.page.id}`, '--bringToFront');
    return { folder, items, images, archives, dashboard };
});

// --- [TESTS] ---------------------------------------------------------------------------

it.layer(layer, { excludeTestServices: true })('WebStoreDashboard', (suite) => {
    suite.effect(
        'brings an item to what its files state, after which nothing differs',
        Effect.fnUntraced(function* () {
            const fs = yield* FileSystem.FileSystem;
            const { folder, items, images, dashboard } = yield* openDashboard();
            const imageFiles = { icon: join(folder, 'store-icon.png'), first: join(folder, 'screenshot-1-ruler.png'), second: join(folder, 'screenshot-2-grid.png') };
            const pixels = { icon: yield* drawPng('#2458a4'), first: yield* drawPng('#aa3322'), second: yield* drawPng('#22aa33') };
            yield* Effect.all([fs.writeFile(imageFiles.icon, pixels.icon), fs.writeFile(imageFiles.first, pixels.first), fs.writeFile(imageFiles.second, pixels.second)]);
            const compare = dashboard.compare(ID, { item: ITEM, ...URLS, images: [imageFiles.first, imageFiles.second, imageFiles.icon] }).pipe(Effect.provideService(HttpClient.HttpClient, imageClient(images)));
            const { status, changes } = yield* compare;
            const descriptions = yield* Stream.runCollect(dashboard.save(ID, changes));
            assert.deepStrictEqual(status, Option.some('Draft'));
            assert.deepStrictEqual(descriptions, [
                'set textbox "Description*" to "Measures a drawing"',
                'set combobox "Category" to "Developer Tools"',
                'remove image Screenshot 1',
                `upload ${imageFiles.first} as image Screenshot 1`,
                `upload ${imageFiles.second} as image Screenshot 2`,
                `set textbox "Privacy policy URL*" to "${URLS.privacy}"`,
                'clear "Location"',
                'check "Web history"',
                'check "I certify that these disclosures are true"',
            ]);
            const saved = yield* Effect.fromNullishOr(items.get(ID));
            const screenshots = saved.listing.images?.['Screenshot']?.urls ?? [];
            assert.deepStrictEqual(
                screenshots.map((url) => images.get(url.slice(IMAGES.length + 1))),
                [pixels.first, pixels.second],
            );
            assert.deepStrictEqual(saved, {
                status: 'Draft',
                listing: {
                    ...SHOWN.listing,
                    fields: { ...SHOWN.listing.fields, 'Description*': 'Measures a drawing' },
                    choices: { Category: { value: 'Developer Tools', options: ['Tools', 'Developer Tools'] } },
                    images: { ...SHOWN.listing.images, Screenshot: { drop: 'Global screenshots', many: true, urls: screenshots } },
                },
                privacy: { fields: { ...SHOWN.privacy.fields, 'Privacy policy URL*': URLS.privacy }, checks: { Location: false, 'Web history': true, 'I certify that these disclosures are true': true } },
            });
            assert.deepStrictEqual((yield* compare).changes, []);
        }, Effect.scoped),
        { timeout: Duration.toMillis('5 minutes') },
    );

    suite.effect(
        'names each field its files leave out and each one the item lacks, changing nothing',
        Effect.fnUntraced(function* () {
            const { 'Support URL': _support, ...fields } = SHOWN.listing.fields;
            const item = { ...SHOWN, listing: { ...SHOWN.listing, fields, images: {} }, privacy: { ...SHOWN.privacy, fields: { ...SHOWN.privacy.fields, 'tabs justification*': '' } } };
            const { items, images, dashboard } = yield* openDashboard(item);
            const refused = yield* dashboard.compare(ID, { item: ITEM, ...URLS, images: [] }).pipe(Effect.provideService(HttpClient.HttpClient, imageClient(images)), Effect.flip);
            assert.deepInclude(refused, { _tag: 'ExtensionError', reason: { _tag: 'Refused', detail: 'requires tabs justification*, which nothing states, and shows no field Support URL' } });
            assert.deepStrictEqual(items.get(ID), item);
        }, Effect.scoped),
    );

    suite.effect(
        'creates an item from an archive and submits it for review',
        Effect.fnUntraced(function* () {
            const fs = yield* FileSystem.FileSystem;
            const { folder, items, archives, dashboard } = yield* openDashboard();
            const archive = join(folder, 'drawing tools.zip');
            yield* fs.writeFileString(archive, 'packed drawing tools');
            assert.strictEqual(yield* dashboard.create(archive), ID);
            assert.deepStrictEqual(yield* Ref.get(archives), ['packed drawing tools']);
            assert.deepStrictEqual(yield* dashboard.submit(), Option.some('Pending review'));
            assert.strictEqual(items.get(ID)?.status, 'Pending review');
        }, Effect.scoped),
    );

    suite.effect(
        'fails with what the dashboard says when an item cannot be submitted',
        Effect.fnUntraced(function* () {
            const { folder, items, dashboard } = yield* openDashboard({ ...SHOWN, blocked: 'Verify your contact email first' });
            const archive = join(folder, 'drawing tools.zip');
            yield* Effect.flatMap(FileSystem.FileSystem, (fs) => fs.writeFileString(archive, 'packed drawing tools'));
            yield* dashboard.create(archive);
            const refused = yield* Effect.flip(dashboard.submit());
            assert.include(refused.message, 'Submit for review: refused (Verify your contact email first');
            assert.strictEqual(items.get(ID)?.status, 'Draft');
        }, Effect.scoped),
    );
});
