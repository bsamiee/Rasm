import { Buffer } from 'node:buffer';
import { join } from 'node:path';
import { pathToFileURL } from 'node:url';
import { layer } from '@effect/platform-node/NodeServices';
import { PreferencesFolder } from '@rasm/adobe-installation/preferences-folder';
import { readPhotoshopShortcuts } from '@rasm/photoshop/workspace/shortcuts.node';
import { BenchmarkCase } from '@rasm/testing/bench/case';
import { Oracle } from '@rasm/testing/bench/oracle';
import { Array, Effect, type FileSystem, Option, type Path, Struct } from 'effect';
import { assert, describe, it } from 'vitest';
import { Workspace } from '#/workspace';

// --- [CONSTANTS] -----------------------------------------------------------------------

const SIZES = Array.make(10, 1000);
const SETTINGS = join('Preferences', 'Adobe Photoshop (Beta) Settings');

// --- [OPERATIONS] ----------------------------------------------------------------------

const ascii = (text: string) => Buffer.from(text, 'ascii');
const u32 = (value: number) => Uint8Array.of(value >>> 24, (value >>> 16) & 0xff, (value >>> 8) & 0xff, value & 0xff);
const charId = (tag: string) => ascii(tag).readUInt32BE();

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('@rasm/photoshop', () => {
    it('keyboard shortcut XML and 8BPF toolbar descriptor decode', ({ bench }) =>
        Effect.gen(function* () {
            const run = Effect.runPromiseWith(yield* Effect.context<FileSystem.FileSystem | Path.Path>());
            const rows = yield* Effect.forEach(SIZES, (count) =>
                Effect.gen(function* () {
                    const entries = Workspace.entries(count);
                    const groups = Array.chunksOf(Array.map(entries, Struct.get('tag')), 5);
                    const root = yield* Workspace.write([
                        {
                            path: join(SETTINGS, 'Keyboard Shortcuts.psp'),
                            value: `<?xml version="1.0" encoding="UTF-8"?><photoshop-keyboard-shortcuts version="4">${Array.map(entries, ({ name, tag, letter, unbound }) => `<tool name="${name}" type="1" key="${charId(tag)}">${unbound ? '' : letter.toUpperCase()}</tool>`).join('\n')}</photoshop-keyboard-shortcuts>`,
                        },
                        {
                            path: join(SETTINGS, 'Toolbar Customization.psp'),
                            value: Buffer.concat([
                                ascii('8BPF'),
                                Uint8Array.of(0, 1),
                                u32(16),
                                u32(0),
                                u32(0),
                                ascii('null'),
                                u32(1),
                                u32(0),
                                ascii('tlst'),
                                ascii('VlLs'),
                                u32(groups.length),
                                ...Array.flatMap(groups, (group) => [ascii('VlLs'), u32(group.length), ...Array.flatMap(group, (tag) => [ascii('Objc'), u32(0), u32(0), ascii('null'), u32(1), u32(7), ascii('toolKey'), ascii('long'), u32(charId(tag))])]),
                            ]),
                        },
                    ]);
                    const read = readPhotoshopShortcuts({ url: pathToFileURL(`${join(root, 'Applications', 'Adobe Photoshop (Beta)', 'Adobe Photoshop (Beta).app')}/`), channel: Option.some<'beta'>('beta') }).pipe(Effect.provideService(PreferencesFolder, join(root, 'Preferences')));
                    return [
                        BenchmarkCase.async(bench, `readPhotoshopShortcuts ${count} tools`, {
                            work: () => run(read),
                            validate: (shortcuts) =>
                                assert.deepStrictEqual<unknown>(shortcuts, {
                                    rows: Array.map(entries, ({ tag, letter, unbound, name }) => [`$${tag}`, { label: name, ...(unbound ? {} : { shortcut: { key: letter, modifiers: [] } }) }]),
                                    toolbar: Array.map(
                                        groups,
                                        Array.map((tag) => `$${tag}`),
                                    ),
                                }),
                        }),
                    ];
                }),
            );
            yield* Effect.promise(() => Oracle.scale(bench, rows));
        }).pipe(Effect.scoped, Effect.provide(layer), Effect.runPromise));
});
