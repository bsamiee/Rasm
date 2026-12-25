import { layer } from '@effect/platform-node/NodeServices';
import { assert, it } from '@effect/vitest';
import { AdobeInstallation } from '@rasm/adobe-installation/installation';
import { ObjectModelError } from '@rasm/object-model/errors';
import { PhotoshopProduct } from '@rasm/photoshop/product.node';
import { runEcmaScript } from '@rasm/testing-adobe/run-ecmascript';
import { temporaryFolder } from '@rasm/testing/temporary-folder';
import { writeVersionAndDescriptor } from 'ag-psd/dist/descriptor.js';
import { createWriter, getWriterBufferNoCopy, writeSignature, writeUint16 } from 'ag-psd/dist/psdWriter.js';
import { Effect, HashMap, Option, Path, Record, Schema } from 'effect';

// --- [OPERATIONS] ----------------------------------------------------------------------

const readShortcuts = Effect.fnUntraced(function* (settings: Parameters<typeof temporaryFolder>[0], shipped: Parameters<typeof temporaryFolder>[0] = {}) {
    const path = yield* Path.Path;
    const library = yield* temporaryFolder({ ...Record.mapKeys(settings, (file) => `Preferences/${file}`), ...Record.mapKeys(shipped, (file) => `Adobe Photoshop (Beta).app/${file}`) });
    const url = yield* path.toFileUrl(path.join(library, 'Adobe Photoshop (Beta).app/'));
    return yield* PhotoshopProduct.tools({ url, urlSchemes: Option.some(['adobe+phxs']), version: Option.none(), build: Option.none(), channel: Option.some('beta') }).pipe(Effect.provide(AdobeInstallation.layer({ library })));
});

// --- [FIXTURES] ------------------------------------------------------------------------

const toolbarFile = (signature: string, groups: readonly (readonly number[])[]) => {
    const writer = createWriter();
    writeSignature(writer, signature);
    writeUint16(writer, 1);
    writeVersionAndDescriptor(writer, '', 'null', { tlst: groups.map((group) => group.map((toolKey) => ({ _classID: 'tool', toolKey }))) });
    return getWriterBufferNoCopy(writer);
};

// --- [TESTS] ---------------------------------------------------------------------------

it.layer(layer)('PhotoshopProduct', (suite) => {
    suite.effect(
        'reads each keyed tool with its shortcut, keeps a tool without one or with one no Mac key matches, and leaves out commands, keyless tools, and taskspace tools',
        Effect.fnUntraced(function* () {
            const { tools } = yield* readShortcuts({
                'Adobe Photoshop (Beta) Settings/Keyboard Shortcuts.psp': `<?xml version="1.0" encoding="UTF-8"?>
<photoshop-keyboard-shortcuts version="4" filename="macOS Minimize" modified="0" multi-undo="1">
	<command kind="dynamic" name="Liquify"><shortcut>Shift+Cmd+X</shortcut></command>
	<tool name="Move Tool" type="1" key="1819113074">V</tool>
	<tool name="Single Row Marquee Tool" type="1" key="1936878964"></tool>
	<tool name="Hand Tool" type="1" key="1751215716">F21</tool>
	<tool name="Zoom Tool" type="1" key="2054123373">Shift+Z</tool>
	<tool name="Default Foreground/Background Colors" type="2">D</tool>
	<taskspace name="Select and Mask"><taskspace-tool name="Refine Edge Brush Tool" type="1" key="1397518949">R</taskspace-tool></taskspace>
</photoshop-keyboard-shortcuts>`,
            });
            assert.sameDeepMembers<unknown>(
                [...tools],
                [
                    ['$lmvr', { label: 'Move Tool', shortcut: { key: 'v', modifiers: [] } }],
                    ['$srmt', { label: 'Single Row Marquee Tool' }],
                    ['$hand', { label: 'Hand Tool' }],
                    ['$zoom', { label: 'Zoom Tool', shortcut: { key: 'z', modifiers: ['shift'] } }],
                ],
            );
        }),
    );

    suite.effect(
        'gives a tool the page of the catalog that names it alike, though the catalog lists it under another id',
        Effect.fnUntraced(function* () {
            const catalog = '{"meta":{"host":"phxs"},"items":[{"name":"Brush Tool","itemId":"paintbrushTool","context":{"trigger":"tool_technique"},"cmHelpXDetail":[{"id":"photoshop/using/tool-techniques/brush-tool"}]}]}';
            const { tools } = yield* readShortcuts(
                { 'Adobe Photoshop (Beta) Settings/Keyboard Shortcuts.psp': '<photoshop-keyboard-shortcuts version="4"><tool name="Brush Tool" type="1" key="1349676404">B</tool><tool name="Move Tool" type="1" key="1819113074">V</tool></photoshop-keyboard-shortcuts>' },
                { 'Contents/Required/UXP/com.adobe.unifiedpanel/locale/en/0/curatedContent.json': catalog },
            );
            assert.deepStrictEqual(
                ['$Prmt', '$lmvr'].map((id) => Option.getOrUndefined(HashMap.get(tools, id))),
                [
                    { label: 'Brush Tool', shortcut: { key: 'b', modifiers: [] }, help: 'https://helpx.adobe.com/photoshop/using/tool-techniques/brush-tool.html' },
                    { label: 'Move Tool', shortcut: { key: 'v', modifiers: [] } },
                ],
            );
        }),
    );

    suite.effect(
        'shows no dialog while a script runs through the script command, and shows them again after it throws',
        Effect.fnUntraced(function* () {
            const app = { displayDialogs: 'all' };
            const script = yield* PhotoshopProduct.script.compiler.compile('throw { message: app.displayDialogs };');
            const failed = yield* Effect.flip(script.decode(Schema.Json)(runEcmaScript(script.source.text, 3, { app, DialogModes: { NO: 'none' } })));
            assert.instanceOf(failed, ObjectModelError);
            assert.deepStrictEqual([failed.subject, app.displayDialogs], ['Run throw { message: app.displayDialogs };: none', 'all']);
        }),
    );

    suite.effect(
        'lists the tools of each slot of the toolbar in order, by their character ids',
        Effect.fnUntraced(function* () {
            const { toolbar } = yield* readShortcuts({ 'Adobe Photoshop (Beta) Settings/Toolbar Customization.psp': toolbarFile('8BPF', [[0x61_72_77_54, 0x41_72_74_54], [0x72_67_6d_74]]) });
            assert.deepStrictEqual(toolbar, [['$arwT', '$ArtT'], ['$rgmt']]);
        }),
    );

    suite.effect.each([
        { damage: 'a foreign file signature', file: toolbarFile('8BPS', [[0x61_72_77_54]]) },
        { damage: 'a truncated settings descriptor', file: toolbarFile('8BPF', [[0x61_72_77_54]]).slice(0, 6) },
    ])(
        'refuses a toolbar file with $damage',
        Effect.fnUntraced(function* ({ file }) {
            const failed = yield* Effect.flip(readShortcuts({ 'Adobe Photoshop (Beta) Settings/Toolbar Customization.psp': file }));
            assert.instanceOf(failed, Schema.SchemaError);
        }),
    );
});
