import { assert, it } from '@effect/vitest';
import { UxpHostFixture } from '@rasm/testing/adobe/uxp-host';
import { UxpHost } from '@rasm/uxp/host';
import { Effect, Option, Result, Schema } from 'effect';
import { vi } from 'vitest';
import { Host } from '#/host';

// --- [OPERATIONS] ----------------------------------------------------------------------

const { collection, dom, hosted, object, requested } = Host;
const { default: fs } = await import('adobe:fs');
const { default: uxp } = await import('adobe:uxp');
const { preflight } = await import('@rasm/indesign/preflight');
const { render } = await import('@rasm/indesign/render');
const { Handlers } = await import('@rasm/indesign/requests/handlers');
const { RequestPayloads } = await import('@rasm/indesign/requests/payloads');
const { Controls } = await import('@rasm/indesign/workspace/controls');
const { InDesign } = await import('@rasm/indesign/scripting/application');

const profile = dom('PreflightProfile', '/preflightProfile[0]', { name: 'Press' });
const preflightHost = (rows: unknown, wait: () => void = () => undefined) => {
    const target = dom('Document', '/document[@id=7]', {
        createTOC: () => undefined,
        preflightOptions: { preflightOff: false, preflightWorkingProfile: profile },
        preflightProfiles: collection([]),
    });
    const remove = vi.fn<() => void>();
    const add = vi.fn<(...args: readonly unknown[]) => unknown>(() => ({
        aggregatedResults: rows,
        waitForProcess: wait,
        remove,
    }));
    const app = { documents: collection([target]), preflightProfiles: collection([profile]), preflightProcesses: { add } };
    return { target, app, remove, add };
};

const withReadFile =
    (readFileSync: (file: string) => Uint8Array) =>
    <A, E, R>(effect: Effect.Effect<A, E, R>) =>
        effect.pipe(Effect.provideService(UxpHost, { uxp, fs }), UxpHostFixture.withHostRequire({ fs: { readFileSync } }));

// --- [COMPOSITION] ---------------------------------------------------------------------

it.effect('nests preflight errors by sibling boundaries and always removes the temporary process', () => {
    const { app, remove, add, target } = preflightHost([
        'Draft',
        'Press',
        [
            [0, 'Text', '', '', []],
            [1, 'Overset', '4', 'Story', [['Characters', '12']]],
            [2, 'Frame', '4', '', [['Name', 'Lead']]],
            [1, 'Missing font', '9', '', []],
            [0, 'Images', '', '', []],
            [3, 'Low resolution', '11', 'Image', [['DPI', '72']]],
        ],
    ]);
    return hosted(
        Effect.gen(function* () {
            const result = yield* preflight({ document: Option.none(), profile: Option.some('Press') });
            assert.deepStrictEqual(result, [
                {
                    targetObject: { type: 'Document', specifier: '/document[@id=7]', valid: true, name: Option.none() },
                    appliedProfile: { type: 'PreflightProfile', specifier: '/preflightProfile[0]', valid: true, name: Option.some('Press') },
                    aggregatedResults: [
                        {
                            label: 'Text',
                            details: {},
                            rows: [
                                { label: 'Overset', page: '4', info: 'Story', details: { Characters: '12' }, rows: [{ label: 'Frame', page: '4', details: { Name: 'Lead' }, rows: [] }] },
                                { label: 'Missing font', page: '9', details: {}, rows: [] },
                            ],
                        },
                        { label: 'Images', details: {}, rows: [{ label: 'Low resolution', page: '11', info: 'Image', details: { DPI: '72' }, rows: [] }] },
                    ],
                },
            ]);
            assert.deepStrictEqual(add.mock.calls, [[target, profile]]);
            assert.strictEqual(remove.mock.calls.length, 1);
        }),
        app,
    );
});

it.effect('removes a temporary preflight process even when the host wait fails', () => {
    const { app, remove } = preflightHost([], () => {
        throw new Error('preflight process failed');
    });
    return hosted(
        Effect.gen(function* () {
            const failure = yield* Effect.flip(preflight({ document: Option.none(), profile: Option.some('Press') }));
            assert.include(failure, { _tag: 'ObjectModelError', subject: 'preflight of /document[@id=7] under Press' });
            assert.strictEqual(remove.mock.calls.length, 1);
        }),
        app,
    );
});

it.effect.each([
    { name: 'success', search: () => [dom('Text', '/story[0]/text[2]', { contents: 'needle', parentTextFrames: [] })], expected: Result.succeed({ count: { matches: 1, changes: Option.none() }, matches: [{ specifier: '/story[0]/text[2]', text: Option.some('needle'), page: Option.none() }] }) },
    {
        name: 'host failure',
        search: () => {
            throw new Error('host search failed');
        },
        expected: Result.fail({ tag: 'ObjectModelError', subject: 'Text search of /story[0]' }),
    },
])('resets and restores all text find/change preferences after $name', ({ search, expected }) => {
    const find = dom('FindTextPreference', '/findTextPreferences', { findWhat: 'old query' });
    const change = dom('ChangeTextPreference', '/changeTextPreferences', { changeTo: 'old replacement' });
    const options = dom('FindChangeTextOption', '/findChangeTextOptions', { caseSensitive: false });
    const resets: string[] = [];
    const app = {
        get findTextPreferences() {
            return find;
        },
        set findTextPreferences(_: unknown) {
            resets.push('find');
            find.findWhat = '';
        },
        get changeTextPreferences() {
            return change;
        },
        set changeTextPreferences(_: unknown) {
            resets.push('change');
            change.changeTo = '';
        },
        get findChangeTextOptions() {
            return options;
        },
        set findChangeTextOptions(_: unknown) {
            resets.push('options');
            options.caseSensitive = false;
        },
    };
    const findText = vi.fn<() => unknown>(() => {
        assert.deepStrictEqual([find.findWhat, change.changeTo, options.caseSensitive], ['needle', '', true]);
        return search();
    });
    const scope = object('Story', '/story[0]', {
        findText,
        changeText: () => {
            throw new Error('unexpected change');
        },
    });
    const query = Schema.decodeSync(RequestPayloads.FindChange)({ mode: 'Text', scope: '/story[0]', find: { findWhat: 'needle' }, options: { caseSensitive: true } });
    return hosted(
        Effect.gen(function* () {
            const result = yield* Effect.result(Handlers.findChange(query));
            assert.deepStrictEqual<Result.Result<unknown, unknown>>(
                Result.mapError(result, (error) => ({ tag: error._tag, subject: error.subject })),
                expected,
            );
            assert.strictEqual(findText.mock.calls.length, 1);
            assert.deepStrictEqual([find.findWhat, change.changeTo, options.caseSensitive], ['old query', 'old replacement', false]);
            assert.deepStrictEqual(resets, ['find', 'options', 'change', 'change', 'options', 'find']);
        }),
        Object.defineProperty(app, 'doScript', { value: () => scope }),
    );
});

it.effect('rejects a master-spread page before exporting', () => {
    const exportFile = vi.fn<(...args: readonly unknown[]) => void>();
    const readFileSync = vi.fn<(filename: string) => Uint8Array>(() => new Uint8Array([1]));
    const page = dom('Page', '/masterSpread[0]/page[0]', { documentOffset: 0, parent: dom('MasterSpread', '/masterSpread[0]', { namePrefix: 'A', exportFile }), exportFile });
    return hosted(
        Effect.gen(function* () {
            const failure = yield* Effect.flip(render(requested('/masterSpread[0]/page[0]'), '/tmp/page.png'));
            assert.include(failure, { _tag: 'SearchError', subject: 'document, document page, spread, or page item' });
            assert.strictEqual(exportFile.mock.calls.length, 0);
            assert.strictEqual(readFileSync.mock.calls.length, 0);
        }).pipe(withReadFile(readFileSync)),
        { doScript: () => page },
    );
});

it.effect.each([
    { length: 0, expected: { tag: 'ObjectModelError', reason: 'Refused', subject: 'PNG export of /document[0]/page[4]' } },
    { length: 13, expected: { tag: 'Success' } },
])('exports a page using its document offset, verifies $length bytes, and restores preferences', ({ length, expected }) => {
    const pngExportPreferences = {
        pngColorSpace: 'CMYK',
        pngQuality: 'LOW',
        transparentBackground: true,
        antiAlias: false,
        useDocumentBleeds: true,
        simulateOverprint: true,
        pngExportRange: 'ALL',
        pngSuffix: 'old',
        exportingHiddenSpread: false,
        exportResolution: 300,
        pageString: '10',
        exportingSpread: true,
    };
    const prior = { ...pngExportPreferences };
    const path = '/tmp/page.png';
    const exportFile = vi.fn<(format: unknown, destination: unknown) => void>(() => {
        assert.include(pngExportPreferences, { pageString: '+5', exportingSpread: false, exportResolution: 72, transparentBackground: false, pngSuffix: '' });
    });
    const parent = dom('Document', '/document[0]', { createTOC: () => undefined, exportFile });
    const page = dom('Page', '/document[0]/page[4]', { documentOffset: 4, parent: { toSpecifier: () => '/document[0]/spread[2]', spreadHidden: false, parent } });
    const readFileSync = vi.fn<(filename: string) => Uint8Array>(() => new Uint8Array(length));
    return hosted(
        Effect.gen(function* () {
            const result = yield* Effect.result(render(requested('/document[0]/page[4]'), path));
            assert.deepStrictEqual(Result.match(result, { onFailure: (error) => ({ tag: error._tag, reason: error.reason._tag, subject: error.subject }), onSuccess: () => ({ tag: 'Success' }) }), expected);
            const { ExportFormat } = yield* InDesign;
            assert.deepStrictEqual(exportFile.mock.calls, [[ExportFormat.PNG_FORMAT, path]]);
            assert.deepStrictEqual(readFileSync.mock.calls, [[path]]);
            assert.deepStrictEqual(pngExportPreferences, prior);
        }).pipe(withReadFile(readFileSync)),
        { doScript: () => page, pngExportPreferences },
    );
});

it.effect('strips markup, decodes entities, compresses whitespace and preserves toolbar hint line breaks', () =>
    hosted(
        Effect.gen(function* () {
            assert.deepStrictEqual(yield* Controls.toolbar.current, { id: 'SELECTION_TOOL', label: 'Selection Tool', help: 'Move & scale\nHold Shift' });
        }),
        { toolBoxTools: { currentTool: 'SELECTION_TOOL', currentToolName: 'Selection Tool', currentToolHint: '<b> Move&nbsp; &amp; scale </b><br> Hold <em> Shift </em>' } },
    ),
);

it.effect('does not touch enabled or checked fields of stylistic-set menu actions', () => {
    const crash = vi.fn<() => never>(() => {
        throw new Error('would crash');
    });
    const action = dom('MenuAction', '/menuAction[@id=26996]', {
        id: 26_996,
        invoke: () => undefined,
        name: 'Stylistic Set 1',
        get enabled() {
            return crash();
        },
        get checked() {
            return crash();
        },
    });
    const menuActions = { constructorName: 'MenuActions', everyItem: () => ({ area: ['Type'], id: [26_996] }), itemByID: () => action };
    return hosted(
        Effect.gen(function* () {
            const located = yield* Controls.workspace.describe({
                within: [
                    ['MenuActions', 'Application'],
                    ['MenuActions', 'Type'],
                ],
            });
            assert.deepStrictEqual(located.containers[0]?.controls, [
                {
                    locator: [
                        ['MenuActions', 'Application'],
                        ['MenuActions', 'Type'],
                        ['MenuAction', '/menuAction[@id=26996]'],
                    ],
                    kind: 'item',
                    label: { text: 'Stylistic Set 1' },
                },
            ]);
            assert.strictEqual(crash.mock.calls.length, 0);
        }),
        { constructorName: 'Application', menuActions, panels: { constructorName: 'Panels' } },
    );
});

it('honors Inspect offset, limit and default all-slice through its public decoded request', () => {
    const items = ['A', 'B', 'C', 'D', 'E'];
    assert.deepStrictEqual(Schema.decodeSync(RequestPayloads.Inspect)({ target: '/', slice: { offset: 1, limit: 2 } }).slice.of(items), ['B', 'C']);
    assert.deepStrictEqual(Schema.decodeSync(RequestPayloads.Inspect)({ target: '/' }).slice.of(items), items);
    assert.throws(() => {
        Schema.decodeSync(RequestPayloads.Inspect)({ target: '/', slice: { offset: 0, limit: 0 } });
    });
});

it('publishes nested text-setting descriptions in the inspection result schema', () => {
    const schema = Schema.toJsonSchemaDocument(RequestPayloads.Inspect.Result);
    assert.nestedPropertyVal(schema.definitions, 'SettingsEncoded.properties.character.properties.marks.properties.x.description', 'Em right of GDEF mark placement');
    assert.nestedPropertyVal(schema.definitions, 'SettingsEncoded.properties.character.properties.marks.properties.y.description', 'Em away from base, down for marks below base');
});
