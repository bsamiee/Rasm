import { Buffer } from 'node:buffer';
import { dirname, join } from 'node:path';
import { pathToFileURL } from 'node:url';
import { isDeepStrictEqual } from 'node:util';
import { layer } from '@effect/platform-node/NodeServices';
import { PreferencesFolder } from '@rasm/adobe-installation/preferences-folder';
import { Palette } from '@rasm/color/theme/palette';
import { readIllustratorShortcuts } from '@rasm/illustrator/workspace/shortcuts.node';
import { readInDesignShortcuts } from '@rasm/indesign/workspace/shortcuts.node';
import { readPhotoshopShortcuts } from '@rasm/photoshop/workspace/shortcuts.node';
import { BenchmarkCase } from '@rasm/testing/bench/case';
import { Oracle } from '@rasm/testing/bench/oracle';
import { Array, Effect, Equivalence, FileSystem, Option, type Path, Result, Schema, Struct } from 'effect';
import { describe, it } from 'vitest';

// --- [MODELS] --------------------------------------------------------------------------

const isSameSwatches = Schema.toEquivalence(Schema.Array(Palette.Swatch));

// --- [OPERATIONS] ----------------------------------------------------------------------

const ascii = (text: string) => Buffer.from(text, 'ascii');
const u32 = (value: number) => {
    const bytes = Buffer.alloc(4);
    bytes.writeUInt32BE(value);
    return bytes;
};
const charId = (tag: string) => ascii(tag).readUInt32BE();

const exchange = {
    ase: (palette: Palette) =>
        Result.gen(function* () {
            const bytes = yield* palette.toAse();
            return yield* Palette.fromAse(bytes);
        }),
    aco: (palette: Palette) =>
        Result.gen(function* () {
            const bytes = yield* palette.toAco(2);
            return yield* Palette.fromAco(bytes);
        }),
};

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('Adobe headless host settings parsers (.psp, 8BPF, .indk, .kys)', () => {
    it('reads generated binary action descriptors, shortcut sets, and escaped Illustrator dictionaries across scales', async ({ bench }) => {
        await Effect.runPromise(
            Effect.gen(function* () {
                const fs = yield* FileSystem.FileSystem;
                const temp = yield* fs.makeTempDirectoryScoped({ prefix: 'rasm-bench-adobe-' });
                const fixtures = yield* Effect.forEach(Array.make(25, 400), (count) =>
                    Effect.gen(function* () {
                        const root = join(temp, String(count));
                        const prefsRoot = join(root, 'Preferences');
                        const psPrefs = join(prefsRoot, 'Adobe Photoshop (Beta) Settings');
                        const aiPrefs = join(prefsRoot, 'Adobe Illustrator 31.1.0 Beta Settings', 'en_US');
                        const psApp = join(root, 'Applications', 'Adobe Photoshop (Beta)', 'Adobe Photoshop (Beta).app');
                        const idDir = join(root, 'Applications', 'Adobe InDesign 2027');
                        const idApp = join(idDir, 'Adobe InDesign 2027.app');
                        const idSets = join(idDir, 'Presets', 'InDesign Shortcut Sets', 'en_US');
                        const aiDir = join(root, 'Applications', 'Adobe Illustrator (Beta)');
                        const aiApp = join(aiDir, 'Adobe Illustrator.app');
                        const aiPresets = join(aiDir, 'Presets.localized', 'en_US', 'Keyboard Shortcuts');
                        const entries = Array.makeBy(count, (index) => ({
                            tag: `t${index.toString(36).padStart(3, '0')}`,
                            name: `Adobe Tool ${index}`,
                            letter: String.fromCharCode(97 + (index % 26)),
                            unbound: index % 7 === 0,
                            context: index % 9 === 0 ? 'TextContext' : 'DefaultContext',
                            id: 1000 + index,
                        }));
                        const groups = Array.chunksOf(
                            entries.map(({ tag }) => tag),
                            5,
                        );
                        const psTools = entries.map(({ name, tag, letter, unbound }) => `<tool name="${name}" type="1" key="${charId(tag)}">${unbound ? '' : letter.toUpperCase()}</tool>`).join('\n');
                        const idShortcuts = entries.map(({ id, letter, context }) => `<shortcut><action-id value="${id} + 10"/><context>${context}</context><string>Cmd+Shift+${letter.toUpperCase()}</string></shortcut>`).join('\n');
                        const aiTools = entries.map(({ name, letter, unbound }) => `/${name.replaceAll(' ', String.raw`\ `)} { /Context 0 /Modifiers 96 /Key ${unbound ? 0 : letter.toUpperCase().charCodeAt(0)} }`).join('\n');
                        const preset = 'Illustrator Defaults';
                        const documents = [
                            { path: join(psPrefs, 'Keyboard Shortcuts.psp'), value: `<?xml version="1.0" encoding="UTF-8"?><photoshop-keyboard-shortcuts version="4">${psTools}</photoshop-keyboard-shortcuts>` },
                            {
                                path: join(psPrefs, 'Toolbar Customization.psp'),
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
                                    ...groups.flatMap((group) => [ascii('VlLs'), u32(group.length), ...group.flatMap((tag) => [ascii('Objc'), u32(0), u32(0), ascii('null'), u32(1), u32(7), ascii('toolKey'), ascii('long'), u32(charId(tag))])]),
                                ]),
                            },
                            { path: join(idSets, 'Default.indk'), value: `<?xml version="1.0" encoding="UTF-8"?><shortcut-set>${idShortcuts}</shortcut-set>` },
                            { path: join(aiPrefs, '.runConfig'), value: '{"31.1.0":true}' },
                            { path: join(aiPrefs, 'Adobe Illustrator Prefs'), value: `/plugin { /KBSCShortcutFile { /IsPreset 1 /FileName [ ${Buffer.byteLength(preset)} ${Buffer.from(preset).toString('hex')} ] } }` },
                            { path: join(aiPresets, `${preset}.kys`), value: `/Menus { /cut2 { /Modifiers 0 /Key 15 } } /Tools {\n${aiTools}\n}` },
                        ];
                        yield* Effect.forEach(documents, ({ path, value }) => fs.makeDirectory(dirname(path), { recursive: true }).pipe(Effect.andThen(typeof value === 'string' ? fs.writeFileString(path, value) : fs.writeFile(path, value))), { discard: true });
                        const channel = Option.some<'beta'>('beta');
                        const photoshop = { url: pathToFileURL(`${psApp}/`), channel };
                        const indesign = { url: pathToFileURL(`${idApp}/`) };
                        const illustrator = { url: pathToFileURL(`${aiApp}/`), channel, version: Option.some('31.1.0') };
                        const providePreferences = Effect.provideService(PreferencesFolder, prefsRoot);
                        return {
                            count,
                            photoshop: readPhotoshopShortcuts(photoshop).pipe(providePreferences),
                            indesign: readInDesignShortcuts(indesign),
                            illustrator: readIllustratorShortcuts(illustrator).pipe(providePreferences),
                            expectedPhotoshop: {
                                rows: entries.map(({ tag, letter, unbound, name }) => [`$${tag}`, { label: name, ...(unbound ? {} : { shortcut: { key: letter, modifiers: [] } }) }]),
                                toolbar: groups.map((group) => group.map((tag) => `$${tag}`)),
                            },
                            expectedInDesign: { rows: entries.filter(({ context }) => context === 'DefaultContext').map(({ id, letter }) => [String(id + 10), { shortcut: { key: letter, modifiers: ['command', 'shift'] } }]) },
                            expectedIllustrator: { rows: entries.map(({ name, letter, unbound }) => [name, unbound ? {} : { shortcut: { key: letter, modifiers: ['shift', 'command'] } }]) },
                        };
                    }),
                );
                const run = Effect.runPromiseWith(yield* Effect.context<FileSystem.FileSystem | Path.Path>());
                const rows = Array.map(fixtures, ({ count, photoshop, indesign, illustrator, expectedPhotoshop, expectedInDesign, expectedIllustrator }) => [
                    BenchmarkCase.async(bench, `photoshop.psp+xml+8BPF ${count} tools`, { work: () => run(photoshop), validate: (shortcuts) => isDeepStrictEqual(shortcuts, expectedPhotoshop) }),
                    BenchmarkCase.async(bench, `indesign.indk XML ${count} shortcuts`, { work: () => run(indesign), validate: (shortcuts) => isDeepStrictEqual(shortcuts, expectedInDesign) }),
                    BenchmarkCase.async(bench, `illustrator.prefs+kys dictionaries ${count} tools`, { work: () => run(illustrator), validate: (shortcuts) => isDeepStrictEqual(shortcuts, expectedIllustrator) }),
                ]);
                const results = yield* Effect.promise(() => bench.compare(...rows.flat()));
                Oracle.scale(results, rows);
            }).pipe(Effect.scoped, Effect.provide(layer)),
        );
    });

    it('round-trips Adobe ASE and ACO swatch libraries through the production binary codecs', async ({ bench, random }) => {
        const rows = Array.map(Array.make(25, 400), (count) => {
            const rng = random.fork(String(count));
            const channel = () => rng.int(0, 256) / 256;
            const palette = Palette.make({
                swatches: Array.makeBy(count, (index) =>
                    Palette.Swatch.make({
                        name: `Press swatch ${index} — Épreuve`,
                        value: index % 3 === 0 ? { _tag: 'Gray', gray: channel() } : { _tag: 'Cmyk', c: channel(), m: channel(), y: channel(), k: channel() },
                    }),
                ),
            });
            const aco = Result.getOrThrow(palette.toAco(2));
            return [
                BenchmarkCase.sync(bench, `adobe.ase encode+decode ${count} swatches`, {
                    work: () => Result.getOrThrow(exchange.ase(palette)),
                    validate: ({ swatches }) => isSameSwatches(swatches, palette.swatches),
                    fingerprint: Struct.get('swatches'),
                }),
                BenchmarkCase.sync(bench, `adobe.aco v2 encode+decode ${count} swatches`, {
                    work: () => Result.getOrThrow(exchange.aco(palette)),
                    validate: (decoded) =>
                        Equivalence.Array(Equivalence.String)(decoded.swatches.map(Struct.get('name')), palette.swatches.map(Struct.get('name'))) &&
                        decoded.toAco(2).pipe(
                            Result.getSuccess,
                            Option.exists((bytes) => isDeepStrictEqual(bytes, aco)),
                        ),
                    fingerprint: Struct.get('swatches'),
                }),
            ];
        });
        const results = await bench.compare(...rows.flat());
        Oracle.scale(results, rows);
    });
});
