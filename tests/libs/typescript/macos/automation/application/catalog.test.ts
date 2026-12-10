import { assert, describe, it } from '@effect/vitest';
import { ApplicationCatalog } from '@rasm/macos-automation/application/catalog.node';
import { Installation } from '@rasm/macos-automation/application/installation';
import type { Instance } from '@rasm/macos-automation/application/instance';
import { AutomationClient } from '@rasm/macos-automation/client.node';
import { AutomationError } from '@rasm/macos-automation/errors';
import { Array, Cause, Context, Effect, HashSet, Layer, Logger, Option, Queue, Record, References, Result, Schema, Stream, Struct, SubscriptionRef } from 'effect';
import { RpcGroup, RpcTest } from 'effect/rpc';
import { TestClock } from 'effect/testing';

// --- [OPERATIONS] ----------------------------------------------------------------------

const installed = (name: string, identifier: string, options: Partial<Pick<Installation, 'bundleName' | 'activationPolicy' | 'claim'>> & { readonly folder?: string } = {}) =>
    Installation.make({
        url: new URL(`file:///samples/${options.folder ?? 'Applications'}/${name}.app/`),
        identifier,
        name,
        ...Struct.pick(options, ['bundleName', 'activationPolicy', 'claim']),
        activationPolicy: options.activationPolicy ?? 'regular',
    });

const form = (installation: Installation, product = installation.identifier) => ApplicationCatalog.Application.make({ ...Struct.pick(installation, Struct.keys(Installation.fields)), product, channel: Option.none(), drivenBy: Option.none() });

const listing = (installations: readonly Installation[], unreadable: readonly AutomationError[] = []): typeof Installation.Listing.Type => ({ installations, unreadable });

const catalog = Effect.fnUntraced(function* (initial: typeof Installation.Listing.Type, additional: readonly Installation[] = []) {
    const [offered, running, logs] = yield* Effect.all([SubscriptionRef.make(initial), SubscriptionRef.make<readonly Instance[]>([]), Queue.unbounded<Logger.Options<unknown>>()]);
    const lookup = RpcGroup.make(...Array.filter(AutomationClient.Rpcs.requests.values(), (rpc) => rpc._tag === 'installations' || rpc._tag === 'installation'));
    const found = yield* RpcTest.makeClient(lookup).pipe(
        Effect.provide(
            lookup.toLayer({
                installations: ({ name }) => Effect.succeed(listing(additional.filter((row) => row.name === name))),
                installation: ({ url }) =>
                    Effect.fromOption(
                        Array.findFirst(additional, (row) => row.url.href === url.href),
                        () => AutomationError.of({ _tag: 'Absent' }, url.href),
                    ),
            }),
        ),
    );
    const server = Layer.mock(AutomationClient, { installed: offered, running, ...found });
    const context = yield* Layer.build(ApplicationCatalog.layer(ApplicationCatalog.fromInstallations).pipe(Layer.provide(server))).pipe(Effect.provideService(References.MinimumLogLevel, 'Warn'), Effect.provideService(Logger.CurrentLoggers, new Set([Logger.make((log) => Queue.offerUnsafe(logs, log))])));
    return { catalog: Context.get(context, ApplicationCatalog), offered, logs };
});

const warning = (log: Logger.Options<unknown>) => ({
    severity: log.logLevel,
    message: log.message,
    subject: Cause.findErrorOption(log.cause).pipe(Option.filter(Schema.is(AutomationError)), Option.map(Struct.get('subject'))),
});

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('ApplicationCatalog.Location', () => {
    it.each([
        { raw: '/samples/Canvas & Ink.app', expected: 'file:///samples/Canvas%20&%20Ink.app' },
        { raw: 'file:///samples/Canvas%20Editor.app/', expected: 'file:///samples/Canvas%20Editor.app/' },
        { raw: 'https://example.test/catalog', expected: 'https://example.test/catalog' },
    ])('decodes $raw as $expected', ({ raw, expected }) => {
        const location = Schema.decodeSync(ApplicationCatalog.Location)(raw);
        assert.strictEqual(location.href, expected);
        assert.strictEqual(Schema.encodeSync(ApplicationCatalog.Location)(location), expected);
    });

    it.each(['Canvas.app', './Canvas.app', ''])('rejects non-absolute, non-URL location %s', (raw) => {
        const result = Schema.decodeResult(ApplicationCatalog.Location)(raw);
        assert.include(result.pipe(Result.flip, Result.getOrThrow).message, 'expected URL or absolute path');
    });
});

describe(ApplicationCatalog.fromInstallations, () => {
    it.effect(
        'uses a bundle identifier as product without inventing a channel or dropping installation metadata',
        Effect.fnUntraced(function* () {
            const regular = installed('Canvas', 'example.canvas', { bundleName: Option.some('Canvas Editor') });
            const accessory = installed('Palette', 'example.palette', { activationPolicy: 'accessory' });
            assert.deepStrictEqual(yield* ApplicationCatalog.fromInstallations([regular, accessory]), [
                { ...Struct.pick(regular, Struct.keys(Installation.fields)), product: 'example.canvas', channel: Option.none() },
                { ...Struct.pick(accessory, Struct.keys(Installation.fields)), product: 'example.palette', channel: Option.none() },
            ]);
        }),
    );
});

describe(ApplicationCatalog.lookup, () => {
    const canvas = form(installed('Canvas Studio 2027', 'example.canvas'), 'CVS');
    const preview = form(installed('Canvas Studio 2027 (Preview)', 'example.canvas.preview', { bundleName: Option.some('Canvas Studio') }), 'CVS');
    const paint = form(installed('Paint Studio (Preview)', 'example.paint'), 'PNT');
    const reader = form(installed('Leaf Reader', 'example.leaf'), 'LFR');
    const editor = form(installed('Leaf Editor', 'example.leaf.editor'), 'LEF');
    const archive = form(installed('Leaf Reader', 'example.leaf', { folder: 'Archive' }), 'LFR');
    const rows = [reader, editor, preview, canvas, paint];

    it.effect.each([
        { query: 'Canvas', expected: preview },
        { query: 'Canvas Studio', expected: preview },
        { query: 'canvas studio 2027', expected: canvas },
        { query: 'CVS', expected: preview },
        { query: 'Paint', expected: paint },
        { query: 'Canvas Studio 2027', expected: canvas },
        { query: 'example.canvas', expected: canvas },
        { query: 'Canvas Studio 2027 (Preview)', expected: preview },
        { query: canvas.url.href, expected: canvas },
        { query: 'Piant Studio', expected: paint },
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
        'reports $reason for $query and identifies candidate names',
        Effect.fnUntraced(function* ({ query, reason, candidates }) {
            const error = yield* Effect.flip(ApplicationCatalog.lookup({ rows, query, further: Effect.succeed([]) }));
            assert.deepStrictEqual({ tag: error._tag, reason: error.reason._tag, query: error.query, candidates: error.candidates }, { tag: 'SearchError', reason, query: Option.some(query), candidates });
        }),
    );

    it.effect.each([
        { query: 'Leaf Reader', prefer: HashSet.make(archive.url.href), expected: archive, more: [archive] },
        { query: 'example.leaf', prefer: HashSet.make(archive.url.href), expected: archive, more: [archive] },
        { query: 'Canvas', prefer: HashSet.make(canvas.url.href), expected: preview, more: [] },
        { query: 'CVS', prefer: HashSet.make(canvas.url.href), expected: preview, more: [] },
    ])(
        'uses preferred attachments only for exact forms of $query',
        Effect.fnUntraced(function* ({ query, prefer, expected, more }) {
            const found = yield* ApplicationCatalog.lookup({ rows, query, further: Effect.succeed(more), prefer });
            assert.strictEqual(found.url.href, expected.url.href);
        }),
    );

    it.effect(
        'uses the listed preferred form without searching further',
        Effect.fnUntraced(function* () {
            const found = yield* ApplicationCatalog.lookup({ rows: [...rows, archive], query: 'Leaf Reader', prefer: HashSet.make(archive.url.href), further: Effect.die('unneeded search') });
            assert.strictEqual(found.url.href, archive.url.href);
        }),
    );

    it.effect(
        'reports URLs instead of merging two distinct preferred copies of the same form',
        Effect.fnUntraced(function* () {
            const error = yield* Effect.flip(ApplicationCatalog.lookup({ rows: [...rows, archive], query: 'Leaf Reader', further: Effect.die('unneeded search'), prefer: HashSet.make(reader.url.href, archive.url.href) }));
            assert.deepStrictEqual({ reason: error.reason._tag, candidates: error.candidates }, { reason: 'Ambiguous', candidates: [reader.url.href, archive.url.href] });
        }),
    );

    it.effect(
        'disambiguates same display names belonging to different products',
        Effect.fnUntraced(function* () {
            const duplicate = form(installed('Leaf Reader', 'example.other', { folder: 'Other' }));
            const error = yield* Effect.flip(ApplicationCatalog.lookup({ rows: [reader, duplicate], query: 'Leaf Reader', further: Effect.die('unneeded search') }));
            assert.deepStrictEqual({ reason: error.reason._tag, candidates: error.candidates }, { reason: 'Ambiguous', candidates: ['Leaf Reader (file:///samples/Applications/Leaf%20Reader.app/)', 'Leaf Reader (file:///samples/Other/Leaf%20Reader.app/)'] });
        }),
    );

    it.effect(
        'searches further when a query has no listed form',
        Effect.fnUntraced(function* () {
            const found = yield* ApplicationCatalog.lookup({ rows: [canvas], query: 'LFR', further: Effect.succeed([reader]) });
            assert.strictEqual(found.url.href, reader.url.href);
        }),
    );
});

describe(ApplicationCatalog.layer, () => {
    const editor = installed('Canvas', 'example.canvas');
    const palette = installed('Palette', 'example.palette', { activationPolicy: 'accessory' });
    const claim = { prefixes: ['example.canvas.'], server: 'canvas-provider', scope: 'drawing' };
    const helper = installed('Helper', 'example.helper', { activationPolicy: 'prohibited', claim: Option.some(claim) });
    const owned = installed('Shapes', 'example.canvas.shapes');
    const archive = installed('Archived Canvas', 'example.archive', { folder: 'Archive' });

    it.effect(
        'omits prohibited installations while retaining accessories and resolving prefix claims from prohibited owners',
        Effect.fnUntraced(function* () {
            const { catalog: service } = yield* catalog(listing([editor, helper, palette, owned]));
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
        'permits an unclaimed app but refuses a claimed app at resolve',
        Effect.fnUntraced(function* () {
            const { catalog: service } = yield* catalog(listing([editor, helper, owned]));
            assert.strictEqual((yield* service.resolve('Canvas')).url.href, editor.url.href);
            const failure = yield* Effect.flip(service.resolve('Shapes'));
            assert.isTrue(Cause.isIllegalArgumentError(failure));
            assert.include(failure.message, 'canvas-provider (drawing)');
        }),
    );

    it.effect(
        'refuses a directly selected prohibited bundle even when it was not in the listing',
        Effect.fnUntraced(function* () {
            const { catalog: service } = yield* catalog(listing([editor]), [helper]);
            const failure = yield* Effect.flip(service.find(helper.url.href));
            assert.isTrue(Cause.isIllegalArgumentError(failure));
            assert.include(failure.message, 'activation policy prohibited');
            assert.deepStrictEqual((yield* service.entries).map(Struct.get('name')), ['Canvas']);
        }),
    );

    it.effect(
        'remembers an otherwise unlisted bundle after a new listing replaces the listed applications',
        Effect.fnUntraced(function* () {
            const { catalog: service, offered } = yield* catalog(listing([editor]), [archive]);
            assert.strictEqual((yield* service.find('Archived Canvas')).url.href, archive.url.href);
            yield* TestClock.adjust(0);
            yield* SubscriptionRef.set(offered, listing([palette]));
            const changed = yield* service.changes.pipe(
                Stream.filter((entries) => entries.some((row) => row.url.href === palette.url.href)),
                Stream.take(1),
                Stream.runCollect,
            );
            assert.deepStrictEqual(
                changed.map((entries) => entries.map(Struct.get('name'))),
                [['Palette', 'Archived Canvas']],
            );
            assert.deepStrictEqual(Record.keys(yield* service.byBundle), [palette.url.href, archive.url.href]);
            assert.strictEqual((yield* service.find(archive.url.href)).url.href, archive.url.href);
        }),
    );

    it.effect(
        'warns once per unreadable bundle subject across updates and still reports newly unreadable subjects',
        Effect.fnUntraced(function* () {
            const first = AutomationError.of({ _tag: 'Absent' }, 'broken-a');
            const repeated = AutomationError.of({ _tag: 'Undelivered' }, 'broken-a');
            const second = AutomationError.of({ _tag: 'Absent' }, 'broken-b');
            const { offered, logs } = yield* catalog(listing([editor], [first]));
            yield* TestClock.adjust(0);
            assert.deepStrictEqual((yield* Queue.takeAll(logs)).map(warning), [{ severity: 'Warn', message: ['application bundle left out of listing'], subject: Option.some('broken-a') }]);
            yield* SubscriptionRef.set(offered, listing([palette], [repeated, second]));
            yield* TestClock.adjust(0);
            assert.deepStrictEqual((yield* Queue.takeAll(logs)).map(warning), [{ severity: 'Warn', message: ['application bundle left out of listing'], subject: Option.some('broken-b') }]);
        }),
    );
});
