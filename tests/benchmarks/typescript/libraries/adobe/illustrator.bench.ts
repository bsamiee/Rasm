import { Buffer } from 'node:buffer';
import { join } from 'node:path';
import { pathToFileURL } from 'node:url';
import { layer } from '@effect/platform-node/NodeServices';
import { PreferencesFolder } from '@rasm/adobe-installation/preferences-folder';
import { readIllustratorShortcuts } from '@rasm/illustrator/workspace/shortcuts.node';
import { BenchmarkCase } from '@rasm/testing/bench/case';
import { Oracle } from '@rasm/testing/bench/oracle';
import { Array, Effect, type FileSystem, Option, type Path } from 'effect';
import { assert, describe, it } from 'vitest';
import { Workspace } from '#/workspace';

// --- [CONSTANTS] -----------------------------------------------------------------------

const SIZES = Array.make(10, 1000);
const VERSION = '31.1.0';
const PRESET = 'Illustrator Defaults';
const SETTINGS = join('Preferences', `Adobe Illustrator ${VERSION} Beta Settings`, 'en_US');
const INSTALL = join('Applications', 'Adobe Illustrator (Beta)');

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('@rasm/illustrator', () => {
    it('preferences and keyboard shortcut dictionary decode', ({ bench }) =>
        Effect.gen(function* () {
            const run = Effect.runPromiseWith(yield* Effect.context<FileSystem.FileSystem | Path.Path>());
            const rows = yield* Effect.forEach(SIZES, (count) =>
                Effect.gen(function* () {
                    const entries = Workspace.entries(count);
                    const root = yield* Workspace.write([
                        { path: join(SETTINGS, '.runConfig'), value: `{"${VERSION}":true}` },
                        { path: join(SETTINGS, 'Adobe Illustrator Prefs'), value: `/plugin { /KBSCShortcutFile { /IsPreset 1 /FileName [ ${Buffer.byteLength(PRESET)} ${Buffer.from(PRESET).toString('hex')} ] } }` },
                        {
                            path: join(INSTALL, 'Presets.localized', 'en_US', 'Keyboard Shortcuts', `${PRESET}.kys`),
                            value: `/Menus { /cut2 { /Modifiers 0 /Key 15 } } /Tools {\n${Array.map(entries, ({ name, letter, unbound }) => `/${name.replaceAll(' ', String.raw`\ `)} { /Context 0 /Modifiers 96 /Key ${unbound ? 0 : letter.toUpperCase().codePointAt(0)} }`).join('\n')}\n}`,
                        },
                    ]);
                    const read = readIllustratorShortcuts({ url: pathToFileURL(`${join(root, INSTALL, 'Adobe Illustrator.app')}/`), channel: Option.some<'beta'>('beta'), version: Option.some(VERSION) }).pipe(Effect.provideService(PreferencesFolder, join(root, 'Preferences')));
                    return [
                        BenchmarkCase.async(bench, `readIllustratorShortcuts ${count} tools`, {
                            work: () => run(read),
                            validate: (shortcuts) => assert.deepStrictEqual<unknown>(shortcuts, { rows: Array.map(entries, ({ name, letter, unbound }) => [name, unbound ? {} : { shortcut: { key: letter, modifiers: ['shift', 'command'] } }]) }),
                        }),
                    ];
                }),
            );
            yield* Effect.promise(() => Oracle.scale(bench, rows));
        }).pipe(Effect.scoped, Effect.provide(layer), Effect.runPromise));
});
