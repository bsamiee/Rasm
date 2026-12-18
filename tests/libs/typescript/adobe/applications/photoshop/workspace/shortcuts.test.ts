import { fileURLToPath, pathToFileURL } from 'node:url';
import { layer } from '@effect/platform-node/NodeServices';
import { assert, describe, it } from '@effect/vitest';
import { PreferencesFolder } from '@rasm/adobe-installation/preferences-folder';
import { readPhotoshopShortcuts } from '@rasm/photoshop/workspace/shortcuts.node';
import { Effect, FileSystem, Option, Path, Schema } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const FIXTURES = fileURLToPath(new URL('../fixtures/', import.meta.url));
const PHOTOSHOP = { url: pathToFileURL(`${FIXTURES}Applications/Adobe Photoshop (Beta)/Adobe Photoshop (Beta).app/`), channel: Option.some('beta' as const) } as const;
const SETTINGS = 'Adobe Photoshop (Beta) Settings';
const TOOLBAR = 'Toolbar Customization.psp';

// --- [COMPOSITION] ---------------------------------------------------------------------

describe(readPhotoshopShortcuts, () => {
    it.effect('decodes keyed tools, preserves tools without a shortcut, excludes keyless tools and taskspace commands', () =>
        Effect.gen(function* () {
            const { rows } = yield* readPhotoshopShortcuts(PHOTOSHOP).pipe(Effect.provideService(PreferencesFolder, `${FIXTURES}Preferences`));
            assert.sameDeepMembers(rows, [
                ['$lmvr', { label: 'Move Tool', shortcut: { key: 'v', modifiers: [] } }],
                ['$srmt', { label: 'Single Row Marquee Tool' }],
                ['$slbr', { label: 'Selection Brush Tool', shortcut: { key: 'l', modifiers: [] } }],
                ['$pntb', { label: 'Brush Tool', shortcut: { key: 'b', modifiers: [] } }],
                ['$zoom', { label: 'Zoom Tool', shortcut: { key: 'z', modifiers: ['shift'] } }],
            ]);
        }).pipe(Effect.provide(layer)),
    );

    it.effect('preserves the first three grouped toolbar slots and total count from its binary preference file', () =>
        Effect.gen(function* () {
            const { toolbar } = yield* readPhotoshopShortcuts(PHOTOSHOP).pipe(Effect.provideService(PreferencesFolder, `${FIXTURES}Preferences`));
            assert.strictEqual(toolbar.length, 22);
            assert.deepStrictEqual(toolbar.slice(0, 3), [
                ['$arwT', '$ArtT'],
                ['$rgmt', '$elmt', '$srmt', '$scmt'],
                ['$slbr', '$laso', '$pgon', '$mlas'],
            ]);
        }).pipe(Effect.provide(layer)),
    );

    it.effect.each([
        { partition: 'foreign file signature', damage: (original: Uint8Array) => Uint8Array.of(0x38, 0x42, 0x50, 0x58, ...original.slice(4)), message: /8BPF/v },
        { partition: 'truncated settings descriptor', damage: (original: Uint8Array) => original.slice(0, 6), message: /Photoshop settings descriptor/v },
    ])('rejects $partition with a schema error', ({ damage, message }) =>
        Effect.gen(function* () {
            const [fs, path] = yield* Effect.all([FileSystem.FileSystem, Path.Path]);
            const root = yield* fs.makeTempDirectoryScoped();
            yield* fs.makeDirectory(path.join(root, SETTINGS));
            const original = yield* fs.readFile(path.join(FIXTURES, 'Preferences', SETTINGS, TOOLBAR));
            yield* fs.writeFile(path.join(root, SETTINGS, TOOLBAR), damage(original));
            const error = yield* Effect.flip(readPhotoshopShortcuts(PHOTOSHOP).pipe(Effect.provideService(PreferencesFolder, root)));
            assert.instanceOf(error, Schema.SchemaError);
            assert.match(error.message, message);
        }).pipe(Effect.provide(layer)),
    );
});
