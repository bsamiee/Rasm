import { Buffer } from 'node:buffer';
import { dirname, join } from 'node:path';
import { pathToFileURL } from 'node:url';
import { layer } from '@effect/platform-node/NodeServices';
import { PreferencesFolder } from '@rasm/adobe-installation/preferences-folder';
import { Workload } from '@rasm/bench/workload';
import { readIllustratorShortcuts } from '@rasm/illustrator/workspace/shortcuts.node';
import { readInDesignShortcuts } from '@rasm/indesign/workspace/shortcuts.node';
import { readPhotoshopShortcuts } from '@rasm/photoshop/workspace/shortcuts.node';
import { Array, Effect, FileSystem, Option, type Path, Record } from 'effect';
import { assert, describe, it } from 'vitest';

// --- [OPERATIONS] ----------------------------------------------------------------------

const measureShortcuts = <E>(
    bench: Parameters<typeof Workload.measure>[0],
    name: string,
    { files, read, expected }: { readonly files: (tools: ReturnType<typeof toolsOf>) => Record.ReadonlyRecord<string, string | Uint8Array>; readonly read: (root: string) => Effect.Effect<unknown, E, FileSystem.FileSystem | Path.Path>; readonly expected: (tools: ReturnType<typeof toolsOf>) => unknown },
) =>
    Effect.gen(function* () {
        const fs = yield* FileSystem.FileSystem;
        const run = Effect.runPromiseWith(yield* Effect.context<FileSystem.FileSystem | Path.Path>());
        const inputs = yield* Effect.forEach([100, 1000], (count) =>
            Effect.gen(function* () {
                const tools = toolsOf(count);
                const root = yield* fs.makeTempDirectoryScoped({ prefix: 'bench-shortcuts-' });
                yield* Effect.forEach(Record.toEntries(files(tools)), ([path, content]) => Effect.andThen(fs.makeDirectory(dirname(join(root, path)), { recursive: true }), fs.writeFile(join(root, path), Buffer.from(content))), { discard: true });
                return [count, { read: read(root), expected: expected(tools) }] as const;
            }),
        );
        yield* Effect.promise(() => Workload.measure(bench, inputs, (workload) => [workload(`${name} tools`, { work: (input) => run(input.read), verify: (shortcuts, input) => assert.deepStrictEqual(shortcuts, input.expected) })]));
    }).pipe(Effect.scoped, Effect.provide(layer), Effect.runPromise);

// --- [FIXTURES] ------------------------------------------------------------------------

const toolsOf = (count: number) => Array.makeBy(count, (index) => ({ id: 1000 + index, tag: `t${index.toString(36).padStart(3, '0')}`, name: `Adobe Tool ${index}`, letter: String.fromCodePoint(97 + (index % 26)), bound: index % 7 !== 0, context: index % 9 === 0 ? 'TextContext' : 'DefaultContext' }));
const ascii = (text: string) => Buffer.from(text, 'ascii');
const u32 = (value: number) => Uint8Array.of(value >>> 24, (value >>> 16) & 0xff, (value >>> 8) & 0xff, value & 0xff);
const charId = (tag: string) => ascii(tag).readUInt32BE();

// --- [BENCHMARKS] ----------------------------------------------------------------------

describe('@rasm/illustrator', () => {
    it('keyboard shortcuts of the preset named in preferences', ({ bench }) => {
        const version = '31.1.0';
        const preset = 'Illustrator Defaults';
        const settings = join('Preferences', `Adobe Illustrator ${version} Beta Settings`, 'en_US');
        const install = join('Applications', 'Adobe Illustrator (Beta)');
        return measureShortcuts(bench, 'readIllustratorShortcuts', {
            files: (tools) => ({
                [join(settings, '.runConfig')]: `{"${version}":true}`,
                [join(settings, 'Adobe Illustrator Prefs')]: `/plugin { /KBSCShortcutFile { /IsPreset 1 /FileName [ ${Buffer.byteLength(preset)} ${Buffer.from(preset).toString('hex')} ] } }`,
                [join(install, 'Presets.localized', 'en_US', 'Keyboard Shortcuts', `${preset}.kys`)]:
                    `/Menus { /cut2 { /Modifiers 0 /Key 15 } } /Tools {\n${tools.map(({ name, letter, bound }) => `/${name.replaceAll(' ', String.raw`\ `)} { /Context 0 /Modifiers 96 /Key ${bound ? letter.toUpperCase().codePointAt(0) : 0} }`).join('\n')}\n}`,
            }),
            read: (root) => readIllustratorShortcuts({ url: pathToFileURL(`${join(root, install, 'Adobe Illustrator.app')}/`), channel: Option.some('beta' as const), version: Option.some(version) }).pipe(Effect.provideService(PreferencesFolder, join(root, 'Preferences'))),
            expected: (tools) => ({ rows: tools.map(({ name, letter, bound }) => [name, bound ? { shortcut: { key: letter, modifiers: ['shift', 'command'] } } : {}]) }),
        });
    });
});

describe('@rasm/indesign', () => {
    it('keyboard shortcuts of the default set', ({ bench }) => {
        const install = join('Applications', 'Adobe InDesign 2027');
        return measureShortcuts(bench, 'readInDesignShortcuts', {
            files: (tools) => ({
                [join(install, 'Presets', 'InDesign Shortcut Sets', 'en_US', 'Default.indk')]:
                    `<?xml version="1.0" encoding="UTF-8"?><shortcut-set>${tools.map(({ id, letter, context }) => `<shortcut><action-id value="${id} + 10"/><context>${context}</context><string>Cmd+Shift+${letter.toUpperCase()}</string></shortcut>`).join('\n')}</shortcut-set>`,
            }),
            read: (root) => readInDesignShortcuts({ url: pathToFileURL(`${join(root, install, 'Adobe InDesign 2027.app')}/`) }),
            expected: (tools) => ({ rows: tools.flatMap(({ id, letter, context }) => (context === 'DefaultContext' ? [[`${id + 10}`, { shortcut: { key: letter, modifiers: ['command', 'shift'] } }]] : [])) }),
        });
    });
});

describe('@rasm/photoshop', () => {
    it('keyboard shortcuts and toolbar groups in preferences', ({ bench }) => {
        const settings = join('Preferences', 'Adobe Photoshop (Beta) Settings');
        const install = join('Applications', 'Adobe Photoshop (Beta)');
        return measureShortcuts(bench, 'readPhotoshopShortcuts', {
            files: (tools) => {
                const groups = Array.chunksOf(tools, 5);
                return {
                    [join(settings, 'Keyboard Shortcuts.psp')]:
                        `<?xml version="1.0" encoding="UTF-8"?><photoshop-keyboard-shortcuts version="4">${tools.map(({ name, tag, letter, bound }) => `<tool name="${name}" type="1" key="${charId(tag)}">${bound ? letter.toUpperCase() : ''}</tool>`).join('\n')}</photoshop-keyboard-shortcuts>`,
                    [join(settings, 'Toolbar Customization.psp')]: Buffer.concat([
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
                        ...groups.flatMap((group) => [ascii('VlLs'), u32(group.length), ...group.flatMap(({ tag }) => [ascii('Objc'), u32(0), u32(0), ascii('null'), u32(1), u32(7), ascii('toolKey'), ascii('long'), u32(charId(tag))])]),
                    ]),
                };
            },
            read: (root) => readPhotoshopShortcuts({ url: pathToFileURL(`${join(root, install, 'Adobe Photoshop (Beta).app')}/`), channel: Option.some('beta' as const) }).pipe(Effect.provideService(PreferencesFolder, join(root, 'Preferences'))),
            expected: (tools) => ({ rows: tools.map(({ tag, letter, bound, name }) => [`$${tag}`, { label: name, ...(bound && { shortcut: { key: letter, modifiers: [] } }) }]), toolbar: Array.chunksOf(tools, 5).map(Array.map(({ tag }) => `$${tag}`)) }),
        });
    });
});
