import { layer } from '@effect/platform-node/NodeServices';
import { assert, it } from '@effect/vitest';
import { AdobeInstallation } from '@rasm/adobe-installation/installation';
import { IllustratorProduct } from '@rasm/illustrator/product.node';
import { runEcmaScript } from '@rasm/testing-adobe/run-ecmascript';
import { Effect, Schema } from 'effect';
import { fakeInstallation } from '#/fake-installation';

// --- [OPERATIONS] ----------------------------------------------------------------------

const readTools = Effect.fnUntraced(function* (...files: Parameters<typeof fakeInstallation>) {
    const { application, library } = yield* fakeInstallation(...files);
    const { tools } = yield* IllustratorProduct.tools(application).pipe(Effect.provide(AdobeInstallation.layer({ library })));
    return [...tools];
});
const readHeaders = Effect.fnUntraced(function* (plugin: string) {
    const { application, library } = yield* fakeInstallation({ 'Adobe Illustrator Prefs': `/plugin { ${plugin} }` });
    return yield* IllustratorProduct.server.headers(application).pipe(Effect.provide(AdobeInstallation.layer({ library })));
});

// --- [FIXTURES] ------------------------------------------------------------------------

const PRESET_CHOSEN = { 'Adobe Illustrator Prefs': '/plugin { /KBSCShortcutFile { /IsPreset 1 /FileName [ 6 4d7953657473 ] } }' };
const CUSTOM_CHOSEN = { 'Adobe Illustrator Prefs': '/plugin { /KBSCShortcutFile { /IsPreset 0 /FileName [ 6 4d7953657473 ] } }' };

// --- [TESTS] ---------------------------------------------------------------------------

it.layer(layer)('IllustratorProduct', (suite) => {
    suite.effect.each([
        { chosen: 'installed preset', settings: { ...PRESET_CHOSEN, 'MySets.kys': '/Tools { /Custom { /Modifiers 0 /Key 90 } }' }, tool: 'Installed' },
        { chosen: 'custom set beside the preferences', settings: { ...CUSTOM_CHOSEN, 'MySets.kys': '/Tools { /Custom { /Modifiers 0 /Key 90 } }' }, tool: 'Custom' },
    ])('reads the tools, and no menus, of the $chosen', ({ settings, tool }) => Effect.map(readTools(settings, { 'MySets.kys': '/Menus { /cut2 { /Modifiers 64 /Key 88 } } /Tools { /Installed { /Modifiers 0 /Key 90 } }' }), (tools) => assert.deepStrictEqual(tools, [[tool, { shortcut: { key: 'z', modifiers: [] } }]])));

    suite.effect.each([
        { modifiers: 0, code: 126, held: { shortcut: { key: '~', modifiers: [] } } },
        { modifiers: 0, code: 32, held: { shortcut: { key: ' ', modifiers: [] } } },
        { modifiers: 32, code: 68, held: { shortcut: { key: 'd', modifiers: ['shift'] } } },
        { modifiers: 64, code: 67, held: { shortcut: { key: 'c', modifiers: ['command'] } } },
        { modifiers: 128, code: 120, held: { shortcut: { key: 'x', modifiers: ['option'] } } },
        { modifiers: 224, code: 9, held: { shortcut: { key: 'tab', modifiers: ['shift', 'command', 'option'] } } },
        { modifiers: 0, code: 14, held: { shortcut: { key: 'f1', modifiers: [] } } },
        { modifiers: 0, code: 25, held: { shortcut: { key: 'f12', modifiers: [] } } },
        { modifiers: 0, code: 0, held: {} },
    ] as const)('reads modifiers $modifiers and key $code as $held', ({ modifiers, code, held }) =>
        Effect.map(readTools({ ...CUSTOM_CHOSEN, 'MySets.kys': `/Tools { /Adobe\\ Brush\\ Tool { /Modifiers ${modifiers} /Key ${code} } }` }), (tools) => assert.deepStrictEqual<readonly unknown[]>(tools, [['Adobe Brush Tool', held]])),
    );

    suite.effect('reads no tools from a chosen set whose file is missing', () => Effect.map(readTools(CUSTOM_CHOSEN), (tools) => assert.isEmpty(tools)));

    suite.effect.each([
        { form: 'an unknown modifier bit', modifiers: 225, code: 67 },
        { form: 'a control character', modifiers: 0, code: 1 },
        { form: 'the delete character', modifiers: 0, code: 127 },
    ])('refuses $form', ({ modifiers, code }) =>
        readTools({ ...CUSTOM_CHOSEN, 'MySets.kys': `/Tools { /Invalid { /Modifiers ${modifiers} /Key ${code} } }` }).pipe(
            Effect.flip,
            Effect.map((failed) => assert.instanceOf(failed, Schema.SchemaError)),
        ),
    );

    // --- [SCRIPT]

    suite.effect(
        'hides alerts while a script runs and shows them again after it throws',
        Effect.fnUntraced(function* () {
            const app = { userInteractionLevel: 'interactive' };
            const script = yield* IllustratorProduct.script.engine.compile('throw { message: app.userInteractionLevel };');
            const failed = yield* Effect.flip(script.decode(Schema.Json)(runEcmaScript(script.source.text, 3, { app, UserInteractionLevel: { DONTDISPLAYALERTS: 'silent' } })));
            assert.deepStrictEqual([failed.message, app.userInteractionLevel], ['Run throw { message: app.userInteractionLevel };: silent: thrown', 'interactive']);
        }),
    );

    // --- [SERVER]

    suite.effect('signs calls to its MCP server with the token in its preferences', () => Effect.map(readHeaders('/AIMCPServer { /AuthToken [ 9 696c73745f74657374 ] }'), (headers) => assert.deepStrictEqual(headers, { authorization: 'Bearer ilst_test' })));

    suite.effect('names the application whose preferences hold no token', () =>
        readHeaders('').pipe(
            Effect.flip,
            Effect.map((failed) => assert.include(failed, { _tag: 'SearchError', subject: 'MCP server token in the preferences of Adobe Illustrator' })),
        ),
    );
});
