import { fileURLToPath, pathToFileURL } from 'node:url';
import { layer } from '@effect/platform-node/NodeServices';
import { assert, it } from '@effect/vitest';
import { readInDesignShortcuts } from '@rasm/indesign/workspace/shortcuts.node';
import { Effect, FileSystem, Path } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const FIXTURES = fileURLToPath(new URL('../fixtures/', import.meta.url));
const INDESIGN = { url: pathToFileURL(`${FIXTURES}Applications/Adobe InDesign 2027 (Beta)/Adobe InDesign 2027 (Beta).app/`) };

// --- [COMPOSITION] ---------------------------------------------------------------------

it.effect('reads default-context bindings in file order, preserving alternate keyboard bindings for the same action', () =>
    Effect.gen(function* () {
        const { rows } = yield* readInDesignShortcuts(INDESIGN);
        assert.deepStrictEqual(rows, [
            ['24350', { shortcut: { key: 'p', modifiers: ['shift'] } }],
            ['22786', { shortcut: { key: 'pageUp', modifiers: ['command'] } }],
            ['11024', { shortcut: { key: '/', modifiers: [] } }],
            ['11024', { shortcut: { key: 0x4b, modifiers: [] } }],
            ['272', { shortcut: { key: 'forwardDelete', modifiers: [] } }],
            ['272', { shortcut: { key: 'forwardDelete', modifiers: ['command'] } }],
            ['24331', { shortcut: { key: 'h', modifiers: ['control', 'command'] } }],
            ['118822', { shortcut: { key: 'v', modifiers: [] } }],
        ]);
    }).pipe(Effect.provide(layer)),
);

it.effect('rejects malformed action identifiers in a discovered default shortcut set', () =>
    Effect.gen(function* () {
        const [files, path] = yield* Effect.all([FileSystem.FileSystem, Path.Path]);
        const root = yield* files.makeTempDirectoryScoped();
        const preset = path.join(root, 'Presets', 'InDesign Shortcut Sets', 'en_US');
        yield* files.makeDirectory(preset, { recursive: true });
        yield* files.writeFileString(path.join(preset, 'Default.indk'), '<shortcut-set><shortcut><action-id value="not an id"/><context>DefaultContext</context><string>Cmd+A</string></shortcut></shortcut-set>');
        const url = yield* path.toFileUrl(path.join(root, 'InDesign.app'));
        assert.strictEqual((yield* Effect.flip(readInDesignShortcuts({ url })))._tag, 'SchemaError');
    }).pipe(Effect.provide(layer)),
);

it.effect('reports an absent preset folder instead of inventing bindings', () =>
    Effect.gen(function* () {
        const [files, path] = yield* Effect.all([FileSystem.FileSystem, Path.Path]);
        const root = yield* files.makeTempDirectoryScoped();
        const url = yield* path.toFileUrl(path.join(root, 'Missing.app'));
        assert.deepStrictEqual(yield* readInDesignShortcuts({ url }), { rows: [] });
    }).pipe(Effect.provide(layer)),
);
