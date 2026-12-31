import { assert, describe, it } from '@effect/vitest';
import { assertInstanceOf, assertUndefined } from '@effect/vitest/utils';
import { ApplicationCatalog } from '@rasm/macos-automation/application/catalog.node';
import { Installation } from '@rasm/macos-automation/application/installation';
import { Instance } from '@rasm/macos-automation/application/instance';
import { AutomationClient } from '@rasm/macos-automation/client';
import { AutomationError } from '@rasm/macos-automation/errors';
import { AutomationRpcs } from '@rasm/macos-automation/rpcs';
import { SearchError } from '@rasm/search/errors';
import { Array, Cause, Context, Effect, Fiber, HashSet, Layer, Logger, Number, Option, Queue, Record, Ref, References, Result, Schema, Stream, Struct } from 'effect';

// --- [OPERATIONS] ----------------------------------------------------------------------

const encodeEvent = Schema.encodeEffect(Schema.toCodecJson(AutomationRpcs.Event));
const location = Schema.decodeSync(ApplicationCatalog.Location);
const readLocation = Schema.decodeUnknownResult(ApplicationCatalog.Location);

const warning = (log: Logger.Options<unknown>) => ({ severity: log.logLevel, message: log.message, failure: Cause.findErrorOption(log.cause).pipe(Option.filter(Schema.is(AutomationError)), Option.map(Struct.get('message'))) });

// --- [FIXTURES] ------------------------------------------------------------------------

const application = (installation: Installation, product = installation.identifier) => ApplicationCatalog.Application.make({ ...Struct.pick(installation, Struct.keys(Installation.fields)), product, channel: Option.none(), drivenBy: Option.none() });

const installed = (name: string, identifier: string, options: Partial<Pick<Installation, 'bundleName' | 'activationPolicy' | 'claim'>> & { readonly folder?: string; readonly bundleFile?: string } = {}) =>
    Installation.make({ url: new URL(`file:///Applications/${options.folder === undefined ? '' : `${options.folder}/`}${options.bundleFile ?? name}.app/`), identifier, name, ...Struct.pick(options, ['bundleName', 'activationPolicy', 'claim']), activationPolicy: options.activationPolicy ?? 'regular' });

const listing = (installations: readonly Installation[], unreadable: readonly AutomationError[] = []): typeof Installation.Listing.Type => ({ installations, unreadable });
const running = ({ identifier, url }: Installation, instance: string) => Instance.make({ instance: Instance.fields.instance.make(instance), identifier, url, state: { _tag: 'running', active: false, status: { _tag: 'responding' }, windows: [] }, listeningPorts: Result.succeed([]) });

const openCatalog = Effect.fnUntraced(function* <E extends Error = never>(
    initial: typeof Installation.Listing.Type | undefined,
    {
        additional = [],
        instances = Result.succeed([]),
        identify,
    }: { readonly additional?: readonly Installation[]; readonly instances?: typeof AutomationRpcs.Event.cases.instances.Type.read; readonly identify?: (offer: (listed: typeof Installation.Listing.Type) => Effect.Effect<unknown>) => NonNullable<Parameters<typeof ApplicationCatalog.make<E>>[0]>['identify'] } = {},
) {
    const [pushes, searchCount, logs] = yield* Effect.all([Queue.unbounded<typeof AutomationRpcs.Event.Type>(), Ref.make(0), Queue.unbounded<Logger.Options<unknown>>()]);
    const offer = ({ installations, unreadable }: typeof Installation.Listing.Type) => Queue.offer(pushes, AutomationRpcs.Event.cases.installations.make({ installations, unreadable }));
    yield* initial === undefined ? Effect.void : offer(initial);
    yield* Queue.offer(pushes, AutomationRpcs.Event.cases.instances.make({ read: instances }));
    const handlers = AutomationRpcs.toLayer({
        ...Struct.Record(['installationsOpening', 'dictionary', 'pasteboard', 'watch', 'release', 'activate', 'quit', 'interface', 'query', 'intern', 'act', 'execute', 'capture', 'screen', 'scale', 'diagnostics'], () => Effect.die(new Error('unexpected host call'))),
        launch: () => Stream.die(new Error('unexpected launch')),
        subscribe: () => Stream.fromQueue(pushes).pipe(Stream.mapEffect((event) => Effect.orDie(encodeEvent(event)))),
        installations: ({ name }) => Effect.as(Ref.update(searchCount, Number.increment), listing(additional.filter((row) => row.name === name || row.identifier === name))),
        installation: ({ url }) =>
            Effect.andThen(
                Ref.update(searchCount, Number.increment),
                Effect.fromOption(
                    Array.findFirst(additional, (row) => row.url.href === url.href),
                    () => AutomationError.of({ _tag: 'absent' }, url.href),
                ),
            ),
    });
    const context = yield* ApplicationCatalog.layer({ identify: identify?.(offer) }).pipe(
        Layer.provideMerge(AutomationClient.layerHandlers.pipe(Layer.provide(handlers))),
        Layer.build,
        Effect.provideService(References.MinimumLogLevel, 'Warn'),
        Effect.provideService(Logger.CurrentLoggers, new Set([Logger.make((log) => Queue.offerUnsafe(logs, log))])),
    );
    const client = Context.get(context, AutomationClient);
    const list = Effect.fnUntraced(function* (rows: readonly Instance[]) {
        const applied = yield* client.instances.changes.pipe(Stream.drop(1), Stream.runHead, Effect.forkChild({ startImmediately: true }));
        yield* Queue.offer(pushes, AutomationRpcs.Event.cases.instances.make({ read: Result.succeed(rows) }));
        yield* Fiber.join(applied);
    });
    return { service: Context.get(context, ApplicationCatalog), instancesRead: client.instances.get, offer, list, logs, searches: Ref.get(searchCount) };
});

// --- [TESTS] ---------------------------------------------------------------------------

describe('ApplicationCatalog.Location', () => {
    it.each([
        { raw: '/Applications/Canvas & Ink.app', href: 'file:///Applications/Canvas%20&%20Ink.app' },
        { raw: '/Applications/Canvas #1 50%.app', href: 'file:///Applications/Canvas%20%231%2050%25.app' },
        { raw: 'file:///Applications/Canvas.app/', href: 'file:///Applications/Canvas.app/' },
        { raw: 'https://example.org/art%20file?view=1#tools', href: 'https://example.org/art%20file?view=1#tools' },
    ])('decodes $raw to $href', ({ raw, href }) => {
        const url = location(raw);
        assert.strictEqual(url.href, href);
        assert.strictEqual(Schema.encodeSync(ApplicationCatalog.Location)(url), href);
    });

    it.each(['Canvas.app', ''])('rejects non-URL relative location %j', (raw) => {
        assert.strictEqual(readLocation(raw).pipe(Result.flip, Result.getOrThrow).message, `${raw}: expected URL or absolute path`);
    });
});

describe('ApplicationCatalog.find', () => {
    const canvas = installed('Canvas Studio 2027', 'example.canvas', { bundleFile: 'CanvasApp' });
    const preview = installed('Canvas Studio 2027 (Preview)', 'example.canvas.preview', { bundleName: Option.some('Canvas Studio') });
    const paint = installed('Paint Studio (Preview)', 'example.paint');
    const reader = installed('Leaf Reader', 'example.leaf');
    const editor = installed('Leaf Editor', 'example.leaf.editor');
    const archive = installed('Leaf Reader', 'example.leaf', { folder: 'Archive' });
    const other = installed('Leaf Reader', 'example.other', { folder: 'Other' });
    const products = new Map([
        [canvas.identifier, 'CVS'],
        [preview.identifier, 'CVS'],
        [paint.identifier, 'PNT'],
        [reader.identifier, 'LFR'],
    ]);
    const rows = [reader, editor, preview, canvas, paint];
    const search = (listed: readonly Installation[], additional: readonly Installation[] = []) => openCatalog(listing(listed), { additional, identify: () => (offered) => Effect.succeed(offered.map((row) => application(row, products.get(row.identifier)))) });

    it.effect.each([
        { query: 'Canvas', expected: preview },
        { query: 'Canvas Studio', expected: preview },
        { query: 'canvas studio 2027', expected: canvas },
        { query: 'CanvasApp', expected: canvas },
        { query: 'CVS', expected: preview },
        { query: 'Paint', expected: paint },
        { query: 'example.canvas', expected: canvas },
        { query: canvas.url.href, expected: canvas },
    ])(
        'resolves $query to $expected.name',
        Effect.fnUntraced(function* ({ query, expected }) {
            const { service } = yield* search(rows);
            assert.strictEqual((yield* service.find(query)).url.href, expected.url.href);
        }),
    );

    it.effect.each([
        { query: 'Leaf', reason: 'Ambiguous', candidates: ['Leaf Reader', 'Leaf Editor'] },
        { query: 'Zygote', reason: 'Missing', candidates: ['Leaf Reader', 'Leaf Editor', 'Canvas Studio 2027 (Preview)', 'Canvas Studio 2027', 'Paint Studio (Preview)'] },
    ])(
        'reports $query as $reason, naming the candidates',
        Effect.fnUntraced(function* ({ query, reason, candidates }) {
            const { service } = yield* search(rows);
            const error = yield* Effect.flip(service.find(query));
            assertInstanceOf(error, SearchError);
            assert.deepStrictEqual({ reason: error.reason._tag, query: error.query, candidates: error.candidates }, { reason, query, candidates });
        }),
    );

    it.effect.each([
        { name: 'finds a preferred attachment through further search', listed: rows, query: 'Leaf Reader', prefer: [archive], expected: archive, searches: 1 },
        { name: 'does not prefer an attachment by prefix', listed: rows, query: 'Canvas', prefer: [canvas], expected: preview, searches: 1 },
        { name: 'returns a listed preferred attachment without searching further', listed: [...rows, archive], query: 'Leaf Reader', prefer: [archive], expected: archive, searches: 0 },
        { name: 'searches further when no listed application matches', listed: [canvas], query: 'example.leaf', prefer: [], expected: reader, searches: 1 },
    ])(
        '$name',
        Effect.fnUntraced(function* ({ listed, query, prefer, expected, searches }) {
            const catalog = yield* search(listed, listed.includes(reader) ? [archive] : [reader]);
            assert.strictEqual((yield* catalog.service.find(query, HashSet.fromIterable(prefer.map(({ url }) => url.href)))).url.href, expected.url.href);
            assert.strictEqual(yield* catalog.searches, searches);
        }),
    );

    it.effect.each([
        { copies: 'two preferred copies of one product', listed: [...rows, archive], prefer: [reader, archive] },
        { copies: 'two products sharing a display name', listed: [reader, other], prefer: [] },
    ])(
        'names the URLs of $copies',
        Effect.fnUntraced(function* ({ listed, prefer }) {
            const { service } = yield* search(listed);
            const error = yield* Effect.flip(service.find('Leaf Reader', HashSet.fromIterable(prefer.map(({ url }) => url.href))));
            assertInstanceOf(error, SearchError);
            assert.deepStrictEqual({ reason: error.reason._tag, candidates: error.candidates }, { reason: 'Ambiguous', candidates: listed.filter(({ name }) => name === 'Leaf Reader').map(({ name, url }) => `${name} (${url.href})`) });
        }),
    );
});

describe(ApplicationCatalog, () => {
    const editor = installed('Canvas', 'example.canvas');
    const palette = installed('Palette', 'example.palette', { activationPolicy: 'accessory' });
    const claim = { prefixes: ['example.canvas.'], server: 'canvas-provider', scope: 'drawing' };
    const agent = installed('Background Agent', 'example.agent', { activationPolicy: 'prohibited', claim: Option.some(claim) });
    const owned = installed('Shapes', 'example.canvas.shapes');
    const archive = installed('Archived Canvas', 'example.canvas.archive', { folder: 'Archive' });

    it.effect(
        'admits process reads before applications arrive and preserves claims from hidden agents',
        Effect.fnUntraced(function* () {
            const identified = yield* Ref.make(0);
            const { service, instancesRead, offer } = yield* openCatalog(undefined, {
                instances: Result.succeed([running(editor, '42@100')]),
                identify: () => (rows) =>
                    Effect.as(
                        Ref.update(identified, Number.increment),
                        rows.map((row) => application(row)),
                    ),
            });
            const entries = yield* Effect.forkChild(service.entries, { startImmediately: true });
            const bundles = yield* Effect.forkChild(service.byBundle, { startImmediately: true });
            const driver = yield* Effect.forkChild(service.drivenBy(owned.identifier), { startImmediately: true });
            assert.deepStrictEqual((yield* instancesRead).running.map(Struct.get('instance')), ['42@100']);
            assertUndefined(entries.pollUnsafe());
            assertUndefined(bundles.pollUnsafe());
            assertUndefined(driver.pollUnsafe());
            yield* offer(listing([editor, agent, palette, owned]));
            assert.deepStrictEqual(yield* Fiber.join(driver), Option.some(claim));
            assert.deepStrictEqual(Record.keys(yield* Fiber.join(bundles)), [editor.url.href, palette.url.href, owned.url.href]);
            assert.deepStrictEqual(
                (yield* Fiber.join(entries)).map(({ name, drivenBy }) => ({ name, drivenBy })),
                [
                    { name: 'Canvas', drivenBy: Option.none() },
                    { name: 'Palette', drivenBy: Option.none() },
                    { name: 'Shapes', drivenBy: Option.some(claim) },
                ],
            );
            assert.strictEqual(yield* Ref.get(identified), 1);
        }),
    );

    it.effect(
        'lists again when a newer listing arrives during the first',
        Effect.fnUntraced(function* () {
            const { service } = yield* openCatalog(listing([editor]), { identify: (offer) => (rows) => (rows.some(({ url }) => url.href === editor.url.href) ? offer(listing([palette])) : Effect.void).pipe(Effect.as(rows.map((row) => application(row)))) });
            yield* service.changes.pipe(
                Stream.filter((entries) => entries.some(({ url }) => url.href === palette.url.href)),
                Stream.runHead,
            );
            assert.deepStrictEqual((yield* service.entries).map(Struct.get('name')), ['Palette']);
            assert.deepStrictEqual(Record.keys(yield* service.byBundle), [palette.url.href]);
        }),
    );

    it.effect(
        'retries an unread first listing and keeps the previous one when a refresh fails',
        Effect.fnUntraced(function* () {
            const failed = new Cause.UnknownError('boom', 'lister failed');
            const ready = yield* Ref.make(false);
            const { service, offer, logs } = yield* openCatalog(listing([editor]), { identify: () => (rows) => Effect.flatMap(Ref.get(ready), (available) => (available && rows.every(({ url }) => url.href !== palette.url.href) ? Effect.succeed(rows.map((row) => application(row))) : Effect.fail(failed))) });
            assert.strictEqual(yield* Effect.flip(service.entries), failed);
            yield* Ref.set(ready, true);
            assert.deepStrictEqual((yield* service.entries).map(Struct.get('name')), ['Canvas']);
            yield* offer(listing([palette]));
            const logged = yield* Queue.take(logs);
            assert.strictEqual(logged.logLevel, 'Error');
            assert.deepStrictEqual((yield* service.entries).map(Struct.get('name')), ['Canvas']);
        }),
    );

    it.effect(
        'resolves an application only when no server drives it',
        Effect.fnUntraced(function* () {
            const { service } = yield* openCatalog(listing([editor, agent, owned]));
            assert.strictEqual((yield* service.findUnclaimed('Canvas')).url.href, editor.url.href);
            const failure = yield* Effect.flip(service.findUnclaimed('Shapes'));
            assert.isTrue(Cause.isIllegalArgumentError(failure));
            assert.include(failure.message, 'canvas-provider (drawing)');
        }),
    );

    it.effect(
        'refuses a background agent requested by its bundle',
        Effect.fnUntraced(function* () {
            const { service } = yield* openCatalog(listing([editor]), { additional: [agent] });
            const failure = yield* Effect.flip(service.find(agent.url.href));
            assert.isTrue(Cause.isIllegalArgumentError(failure));
            assert.include(failure.message, 'activation policy prohibited');
            assert.deepStrictEqual((yield* service.entries).map(Struct.get('name')), ['Canvas']);
        }),
    );

    it.effect.each(['/Applications/Canvas.app', 'file:///Applications/Canvas.app'])(
        'finds a listed bundle from %s, written without its closing slash',
        Effect.fnUntraced(function* (address) {
            const { service } = yield* openCatalog(listing([editor]));
            assert.strictEqual((yield* service.find(address)).url.href, editor.url.href);
        }),
    );

    it.effect(
        'keeps the original installation when a PID is reused for another bundle',
        Effect.fnUntraced(function* () {
            const { service, list, searches } = yield* openCatalog(listing([editor, archive]), { instances: Result.succeed([running(editor, '42@100')]) });
            assert.strictEqual((yield* service.find('42@100')).url.href, editor.url.href);
            yield* list([running(archive, '42@200')]);
            assert.strictEqual((yield* service.find('42@200')).url.href, archive.url.href);
            assert.strictEqual((yield* service.find('42@100')).url.href, editor.url.href);
            const missing = yield* Effect.flip(service.find('42@300'));
            assertInstanceOf(missing, SearchError);
            assert.deepStrictEqual({ reason: missing.reason, query: missing.query }, { reason: { _tag: 'Missing' }, query: '42@300' });
            assert.strictEqual(yield* searches, 0);
        }),
    );

    it.effect(
        'recognizes a URL-like name and distinguishes unread processes from a missing application',
        Effect.fnUntraced(function* () {
            const studio = installed('Canvas: Studio', 'example.studio');
            const unread = AutomationError.of({ _tag: 'unanswered' }, 'processes');
            const { service } = yield* openCatalog(listing([editor, studio]), { instances: Result.fail(unread), additional: [archive] });
            assert.strictEqual((yield* service.find('Canvas: Studio')).url.href, studio.url.href);
            assert.strictEqual((yield* service.find(archive.identifier)).url.href, archive.url.href);
            const failure = yield* Effect.flip(service.find('Zygote'));
            assertInstanceOf(failure, AutomationError);
            assert.deepStrictEqual(failure.reason, unread.reason);
            assert.strictEqual(failure.message, unread.message);
        }),
    );

    it.effect(
        'refreshes claims for a remembered bundle without reading its details twice',
        Effect.fnUntraced(function* () {
            const { service, offer, searches } = yield* openCatalog(listing([editor]), { additional: [archive], instances: Result.succeed([running(archive, '42@100')]) });
            const found = yield* service.find('Archived Canvas');
            assert.strictEqual(found.url.href, archive.url.href);
            assert.deepStrictEqual(found.drivenBy, Option.none());
            yield* offer(listing([palette, agent]));
            yield* service.changes.pipe(
                Stream.filter((entries) => entries.some(({ url }) => url.href === palette.url.href)),
                Stream.runHead,
            );
            assert.deepStrictEqual((yield* service.entries).map(Struct.get('name')), ['Palette', 'Archived Canvas']);
            assert.deepStrictEqual(Record.keys(yield* service.byBundle), [palette.url.href, archive.url.href]);
            assert.deepStrictEqual((yield* service.find(archive.url.href)).drivenBy, Option.some(claim));
            assert.strictEqual(yield* searches, 1);
        }),
    );

    it.effect(
        'logs each unreadable bundle once across listings',
        Effect.fnUntraced(function* () {
            const first = AutomationError.of({ _tag: 'absent' }, 'broken-a');
            const repeated = AutomationError.of({ _tag: 'absent' }, 'broken-a');
            const second = AutomationError.of({ _tag: 'absent' }, 'broken-b');
            const { offer, logs } = yield* openCatalog(listing([editor], [first]));
            assert.deepStrictEqual(warning(yield* Queue.take(logs)), { severity: 'Warn', message: ['application bundle left out of listing'], failure: Option.some('broken-a absent') });
            yield* offer(listing([palette], [repeated, second]));
            assert.deepStrictEqual(warning(yield* Queue.take(logs)), { severity: 'Warn', message: ['application bundle left out of listing'], failure: Option.some('broken-b absent') });
        }),
    );
});
