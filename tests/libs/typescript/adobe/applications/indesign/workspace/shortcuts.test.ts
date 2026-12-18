import { layer } from '@effect/platform-node/NodeServices';
import { assert, it } from '@effect/vitest';
import { readInDesignShortcuts } from '@rasm/indesign/workspace/shortcuts.node';
import { temporaryFolder } from '@rasm/testing/temporary-folder';
import { Effect, Path } from 'effect';

// --- [OPERATIONS] ----------------------------------------------------------------------

const readInstalled = Effect.fnUntraced(function* (sets: Parameters<typeof temporaryFolder>[0]) {
    const path = yield* Path.Path;
    const root = yield* temporaryFolder(sets);
    return yield* readInDesignShortcuts({ url: yield* path.toFileUrl(path.join(root, 'Adobe InDesign 2027 (Beta).app/')) });
});

// --- [COMPOSITION] ---------------------------------------------------------------------

it.layer(layer)('readInDesignShortcuts', (suite) => {
    suite.effect(
        'reads default context bindings in file order under their summed action id, each alternate binding of an action kept',
        Effect.fnUntraced(function* () {
            const { rows } = yield* readInstalled({
                'Presets/InDesign Shortcut Sets/en_AE/Default.indk': `<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<shortcut-set platform="mac" file-version="4" application-version="4.0" build-number="50">
	<shortcut><action-id value="0x5F00 + 30" name="kPageToolActionID"></action-id><context>DefaultContext</context><string>Shift+P</string></shortcut>
	<shortcut><action-id value="0xa500 + 8" name="kTrackChangesNextMenuMAID"></action-id><context>TextContext</context><string>Cmd+#Keyboard_Page Down</string></shortcut>
	<shortcut><action-id value="0x2b00 + 16" name="kClearFillStrokeToolActionID"></action-id><context>DefaultContext</context><string>/</string></shortcut>
	<shortcut><action-id value="0x2b00 + 16" name="kClearFillStrokeToolActionID"></action-id><context>DefaultContext</context><string>#Keyboard_Num /</string></shortcut>
	<shortcut><action-id value="0x100 + 16" name="kClearActionID"></action-id><context>DefaultContext</context><string>Cmd+#Keyboard_Del_Mac</string></shortcut>
	<shortcut><action-id value="0x5f00 + 11" name="kShowFrameEdgeActionID"></action-id><context>DefaultContext</context><string>Ctrl+Cmd+H</string></shortcut>
</shortcut-set>`,
            });
            assert.deepStrictEqual(rows, [
                ['24350', { shortcut: { key: 'p', modifiers: ['shift'] } }],
                ['11024', { shortcut: { key: '/', modifiers: [] } }],
                ['11024', { shortcut: { key: 0x4b, modifiers: [] } }],
                ['272', { shortcut: { key: 'forwardDelete', modifiers: ['command'] } }],
                ['24331', { shortcut: { key: 'h', modifiers: ['control', 'command'] } }],
            ]);
        }),
    );

    suite.effect(
        'refuses a default shortcut set whose action id is no sum',
        Effect.fnUntraced(function* () {
            const failed = yield* Effect.flip(readInstalled({ 'Presets/InDesign Shortcut Sets/en_US/Default.indk': '<shortcut-set><shortcut><action-id value="not an id"/><context>DefaultContext</context><string>Cmd+A</string></shortcut></shortcut-set>' }));
            assert.strictEqual(failed._tag, 'SchemaError');
        }),
    );

    suite.effect(
        'reads no bindings where the application has no preset folder',
        Effect.fnUntraced(function* () {
            assert.deepStrictEqual(yield* readInstalled({}), { rows: [] });
        }),
    );
});
