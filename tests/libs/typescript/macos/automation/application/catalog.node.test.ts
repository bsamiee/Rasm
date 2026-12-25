import { assert, describe, it } from '@effect/vitest';
import { ApplicationCatalog } from '@rasm/macos-automation/application/catalog.node';
import { Installation } from '@rasm/macos-automation/application/installation';
import { Instance } from '@rasm/macos-automation/application/instance';
import { AutomationClient } from '@rasm/macos-automation/client';
import { AutomationError } from '@rasm/macos-automation/errors';
import { AutomationRpcs } from '@rasm/macos-automation/rpcs';
import { Array, Cause, Effect, HashSet, Layer, Logger, Option, Queue, Record, References, Result, Schema, Stream, Struct, SubscriptionRef } from 'effect';
import { RpcGroup, RpcTest } from 'effect/rpc';

// --- [TYPES] ---------------------------------------------------------------------------

const lookupRpcs = RpcGroup.make(...Array.filter(AutomationRpcs.requests.values(), (rpc) => rpc._tag === 'installations' || rpc._tag === 'installation'));

// --- [OPERATIONS] ----------------------------------------------------------------------

const location = Schema.decodeSync(ApplicationCatalog.Location);
const readLocation = Schema.decodeUnknownResult(ApplicationCatalog.Location);
const warning = (log: Logger.Options<unknown>) => ({ severity: log.logLevel, message: log.message, failure: Cause.findErrorOption(log.cause).pipe(Option.filter(Schema.is(AutomationError)), Option.map(Struct.get('message'))) });

// --- [FIXTURES] ------------------------------------------------------------------------

const installed = (name: string, identifier: string, options: Partial<Pick<Installation, 'bundleName' | 'activationPolicy' | 'claim'>> & { readonly folder?: string; readonly bundleFile?: string } = {}) =>
    Installation.make({ url: new URL(`file:///Applications/${options.folder === undefined ? '' : `${options.folder}/`}${options.bundleFile ?? name}.app/`), identifier, name, ...Struct.pick(options, ['bundleName', 'activationPolicy', 'claim']), activationPolicy: options.activationPolicy ?? 'regular' });

const application = (installation: Installation, product = installation.identifier) => ApplicationCatalog.Application.make({ ...Struct.pick(installation, Struct.keys(Installation.fields)), product, channel: Option.none(), drivenBy: Option.none() });

const listing = (installations: readonly Installation[], unreadable: readonly AutomationError[] = []): typeof Installation.Listing.Type => ({ installations, unreadable });
const catalogService = Effect.fnUntraced(function* <E extends Error = never>(
    initial: typeof Installation.Listing.Type,
    options: { readonly additional?: readonly Installation[]; readonly instances?: readonly Instance[]; readonly lister?: (offered: SubscriptionRef.SubscriptionRef<typeof Installation.Listing.Type>) => Parameters<typeof ApplicationCatalog.make<E, never>>[0] } = {},
) {
    const additional = options.additional ?? [];
    const [offered, running, logs] = yield* Effect.all([SubscriptionRef.make(initial), SubscriptionRef.make<readonly Instance[]>(options.instances ?? []), Queue.unbounded<Logger.Options<unknown>>()]);
    const client = yield* RpcTest.makeClient(lookupRpcs).pipe(
        Effect.provide(
            lookupRpcs.toLayer({
                installations: ({ name }) => Effect.succeed(listing(additional.filter((row) => row.name === name))),
                installation: ({ url }) =>
                    Effect.fromOption(
                        Array.findFirst(additional, (row) => row.url.href === url.href),
                        () => AutomationError.of({ _tag: 'absent' }, url.href),
                    ),
            }),
        ),
    );
    const server = Layer.mock(AutomationClient, { installed: offered, running, ...client });
    const service = yield* ApplicationCatalog.make(options.lister?.(offered)).pipe(Effect.provide(server), Effect.provideService(References.MinimumLogLevel, 'Warn'), Effect.provideService(Logger.CurrentLoggers, new Set([Logger.make((log) => Queue.offerUnsafe(logs, log))])));
    return { service, offered, running, logs };
});

// --- [TESTS] ---------------------------------------------------------------------------

describe('ApplicationCatalog.Location', () => {
    it.each([
        { raw: '/Applications/Canvas & Ink.app', href: 'file:///Applications/Canvas%20&%20Ink.app' },
        { raw: 'file:///Applications/Canvas.app/', href: 'file:///Applications/Canvas.app/' },
    ])('decodes $raw to $href', ({ raw, href }) => {
        assert.strictEqual(location(raw).href, href);
    });

    it.each(['Canvas.app', ''])('rejects non-URL relative location %j', (raw) => {
        assert.include(readLocation(raw).pipe(Result.flip, Result.getOrThrow).message, 'expected URL or absolute path');
    });
});

describe('ApplicationCatalog.lookup', () => {
    const canvas = application(installed('Canvas Studio 2027', 'example.canvas', { bundleFile: 'CanvasApp' }), 'CVS');
    const preview = application(installed('Canvas Studio 2027 (Preview)', 'example.canvas.preview', { bundleName: Option.some('Canvas Studio') }), 'CVS');
    const paint = application(installed('Paint Studio (Preview)', 'example.paint'), 'PNT');
    const reader = application(installed('Leaf Reader', 'example.leaf'), 'LFR');
    const editor = application(installed('Leaf Editor', 'example.leaf.editor'), 'LEF');
    const archive = application(installed('Leaf Reader', 'example.leaf', { folder: 'Archive' }), 'LFR');
    const rows = [reader, editor, preview, canvas, paint];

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
            const found = yield* ApplicationCatalog.lookup({ rows, query, further: Effect.succeed([]) });
            assert.strictEqual(found.url.href, expected.url.href);
        }),
    );

    it.effect.each([
        { query: 'Leaf', reason: 'Ambiguous', candidates: ['Leaf Reader', 'Leaf Editor'] },
        { query: 'Zygote', reason: 'Missing', candidates: ['Leaf Reader', 'Leaf Editor', 'Canvas Studio 2027 (Preview)', 'Canvas Studio 2027', 'Paint Studio (Preview)'] },
    ])(
        'reports $query as $reason, naming the candidates',
        Effect.fnUntraced(function* ({ query, reason, candidates }) {
            const error = yield* Effect.flip(ApplicationCatalog.lookup({ rows, query, further: Effect.succeed([]) }));
            assert.deepStrictEqual({ tag: error._tag, reason: error.reason._tag, query: error.query, candidates: error.candidates }, { tag: 'SearchError', reason, query: Option.some(query), candidates });
        }),
    );

    const needNoSearch = Effect.die('unneeded application search');

    it.effect.each([
        { name: 'finds a preferred attachment through further search', listed: rows, query: 'Leaf Reader', prefer: HashSet.make(archive.url.href), expected: archive, further: Effect.succeed([archive]) },
        { name: 'does not prefer an attachment by prefix', listed: rows, query: 'Canvas', prefer: HashSet.make(canvas.url.href), expected: preview, further: Effect.succeed([]) },
        { name: 'returns a listed preferred attachment immediately', listed: [...rows, archive], query: 'Leaf Reader', prefer: HashSet.make(archive.url.href), expected: archive, further: needNoSearch },
        { name: 'searches further when no listed application matches', listed: [canvas], query: 'LFR', prefer: HashSet.empty<string>(), expected: reader, further: Effect.succeed([reader]) },
    ])(
        '$name',
        Effect.fnUntraced(function* ({ listed, query, prefer, expected, further }) {
            assert.deepStrictEqual(yield* ApplicationCatalog.lookup({ rows: listed, query, further, prefer }), expected);
        }),
    );

    it.effect(
        'names the URLs of two preferred copies matching one form',
        Effect.fnUntraced(function* () {
            const error = yield* Effect.flip(ApplicationCatalog.lookup({ rows: [...rows, archive], query: 'Leaf Reader', further: needNoSearch, prefer: HashSet.make(reader.url.href, archive.url.href) }));
            assert.deepStrictEqual({ reason: error.reason._tag, candidates: error.candidates }, { reason: 'Ambiguous', candidates: [`Leaf Reader (${reader.url.href})`, `Leaf Reader (${archive.url.href})`] });
        }),
    );

    it.effect(
        'names the URLs of two products sharing a display name',
        Effect.fnUntraced(function* () {
            const duplicate = application(installed('Leaf Reader', 'example.other', { folder: 'Other' }));
            const error = yield* Effect.flip(ApplicationCatalog.lookup({ rows: [reader, duplicate], query: 'Leaf Reader', further: needNoSearch }));
            assert.deepStrictEqual({ reason: error.reason._tag, candidates: error.candidates }, { reason: 'Ambiguous', candidates: ['Leaf Reader (file:///Applications/Leaf%20Reader.app/)', 'Leaf Reader (file:///Applications/Other/Leaf%20Reader.app/)'] });
        }),
    );
});

describe(ApplicationCatalog, () => {
    const editor = installed('Canvas', 'example.canvas');
    const palette = installed('Palette', 'example.palette', { activationPolicy: 'accessory' });
    const claim = { prefixes: ['example.canvas.'], server: 'canvas-provider', scope: 'drawing' };
    const agent = installed('Background Agent', 'example.agent', { activationPolicy: 'prohibited', claim: Option.some(claim) });
    const owned = installed('Shapes', 'example.canvas.shapes');
    const archive = installed('Archived Canvas', 'example.archive', { folder: 'Archive' });

    it.effect(
        'leaves out background agents, whose claims still name the server driving an application',
        Effect.fnUntraced(function* () {
            const { service } = yield* catalogService(listing([editor, agent, palette, owned]));
            assert.deepStrictEqual(
                (yield* service.entries).map(({ name, drivenBy }) => ({ name, drivenBy })),
                [
                    { name: 'Canvas', drivenBy: Option.none() },
                    { name: 'Palette', drivenBy: Option.none() },
                    { name: 'Shapes', drivenBy: Option.some(claim) },
                ],
            );
        }),
    );

    it.effect(
        'lists again when a newer listing arrives during the first',
        Effect.fnUntraced(function* () {
            const { service } = yield* catalogService(listing([editor]), { lister: (offered) => (rows) => (rows.some(({ url }) => url.href === editor.url.href) ? SubscriptionRef.set(offered, listing([palette])) : Effect.void).pipe(Effect.as(rows.map((row) => application(row)))) });
            yield* service.changes.pipe(
                Stream.filter((entries) => entries.some(({ url }) => url.href === palette.url.href)),
                Stream.runHead,
            );
            assert.deepStrictEqual((yield* service.entries).map(Struct.get('name')), ['Palette']);
            assert.deepStrictEqual(Record.keys(yield* service.byBundle), [palette.url.href]);
        }),
    );

    it.effect(
        'keeps the previous listing when a newer one fails',
        Effect.fnUntraced(function* () {
            const { service, offered, logs } = yield* catalogService(listing([editor]), { lister: () => (rows) => (rows.some(({ url }) => url.href === palette.url.href) ? Effect.fail(new Cause.UnknownError('boom', 'lister failed')) : Effect.succeed(rows.map((row) => application(row)))) });
            yield* SubscriptionRef.set(offered, listing([palette]));
            const logged = yield* Queue.take(logs);
            assert.strictEqual(logged.logLevel, 'Error');
            assert.deepStrictEqual((yield* service.entries).map(Struct.get('name')), ['Canvas']);
        }),
    );

    it.effect(
        'resolves an application only when no server drives it',
        Effect.fnUntraced(function* () {
            const { service } = yield* catalogService(listing([editor, agent, owned]));
            assert.strictEqual((yield* service.resolve('Canvas')).url.href, editor.url.href);
            const failure = yield* Effect.flip(service.resolve('Shapes'));
            assert.isTrue(Cause.isIllegalArgumentError(failure));
            assert.include(failure.message, 'canvas-provider (drawing)');
        }),
    );

    it.effect(
        'refuses a background agent requested by its bundle',
        Effect.fnUntraced(function* () {
            const { service } = yield* catalogService(listing([editor]), { additional: [agent] });
            const failure = yield* Effect.flip(service.find(agent.url.href));
            assert.isTrue(Cause.isIllegalArgumentError(failure));
            assert.include(failure.message, 'activation policy prohibited');
            assert.deepStrictEqual((yield* service.entries).map(Struct.get('name')), ['Canvas']);
        }),
    );

    it.effect.each(['/Applications/Canvas.app', 'file:///Applications/Canvas.app'])(
        'finds a listed bundle from %s, written without its closing slash',
        Effect.fnUntraced(function* (given) {
            const { service } = yield* catalogService(listing([editor]));
            assert.strictEqual((yield* service.find(given)).url.href, editor.url.href);
        }),
    );

    it.effect(
        'finds the application of a running instance, and of one that has left the running list',
        Effect.fnUntraced(function* () {
            const instance = yield* Schema.decodeEffect(Instance.fields.instance)('42@100');
            const { service, running } = yield* catalogService(listing([editor]), { instances: [Instance.make({ instance, identifier: editor.identifier, url: editor.url, state: { _tag: 'running', active: false, status: { _tag: 'responding' }, windows: [] }, listeningPorts: Result.succeed([]) })] });
            assert.strictEqual((yield* service.find('42@100')).url.href, editor.url.href);
            yield* SubscriptionRef.set(running, []);
            assert.strictEqual((yield* service.find('42@100')).url.href, editor.url.href);
        }),
    );

    it.effect(
        'looks a name up that reads as a URL of its own scheme',
        Effect.fnUntraced(function* () {
            const studio = installed('Canvas: Studio', 'example.studio');
            const { service } = yield* catalogService(listing([editor, studio]));
            assert.strictEqual((yield* service.find('Canvas: Studio')).url.href, studio.url.href);
        }),
    );

    it.effect(
        'remembers an unlisted bundle it found after a newer listing',
        Effect.fnUntraced(function* () {
            const { service, offered } = yield* catalogService(listing([editor]), { additional: [archive] });
            assert.strictEqual((yield* service.find('Archived Canvas')).url.href, archive.url.href);
            yield* SubscriptionRef.set(offered, listing([palette]));
            yield* service.changes.pipe(
                Stream.filter((entries) => entries.some(({ url }) => url.href === palette.url.href)),
                Stream.runHead,
            );
            assert.deepStrictEqual((yield* service.entries).map(Struct.get('name')), ['Palette', 'Archived Canvas']);
            assert.deepStrictEqual(Record.keys(yield* service.byBundle), [palette.url.href, archive.url.href]);
            assert.strictEqual((yield* service.find(archive.url.href)).url.href, archive.url.href);
        }),
    );

    it.effect(
        'logs each unreadable bundle once across listings',
        Effect.fnUntraced(function* () {
            const first = AutomationError.of({ _tag: 'absent' }, 'broken-a');
            const repeated = AutomationError.of({ _tag: 'absent' }, 'broken-a');
            const second = AutomationError.of({ _tag: 'absent' }, 'broken-b');
            const { offered, logs } = yield* catalogService(listing([editor], [first]));

            assert.deepStrictEqual(warning(yield* Queue.take(logs)), { severity: 'Warn', message: ['application bundle left out of listing'], failure: Option.some('broken-a absent') });

            yield* SubscriptionRef.set(offered, listing([palette], [repeated, second]));
            assert.deepStrictEqual(warning(yield* Queue.take(logs)), { severity: 'Warn', message: ['application bundle left out of listing'], failure: Option.some('broken-b absent') });
        }),
    );
});
