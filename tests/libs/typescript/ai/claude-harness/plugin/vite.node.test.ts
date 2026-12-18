import { layer } from '@effect/platform-node/NodeServices';
import { assert, describe, expect, it } from '@effect/vitest';
import { claudeCodePlugin } from '@rasm/claude-harness/plugin/vite.node';
import { Cause, Effect, FileSystem, Path, Record } from 'effect';
import { build, type Plugin } from 'vite';

// --- [CONSTANTS] -----------------------------------------------------------------------

const LIMIT = 64 * 1024 * 1024;
const HOOKS = { 'hooks/hooks.json': '{"modules":["./alpha.ts","./nested/beta.ts"]}' };

// --- [OPERATIONS] ----------------------------------------------------------------------

const vitePlugin = () => {
    const plugin = claudeCodePlugin().plugins?.find((candidate): candidate is Plugin => typeof candidate === 'object' && candidate !== null && 'name' in candidate && candidate.name === '@rasm/claude-harness/plugin/vite.node');
    assert(plugin);
    return plugin;
};
const pluginRoot = Effect.fnUntraced(function* (files: Readonly<Record<string, string>>) {
    const [fs, path] = yield* Effect.all([FileSystem.FileSystem, Path.Path]);
    const root = yield* fs.makeTempDirectoryScoped();
    yield* Effect.forEach(
        Record.toEntries(files).map(([name, text]) => [path.join(root, name), text] as const),
        ([file, text]) => fs.makeDirectory(path.dirname(file), { recursive: true }).pipe(Effect.andThen(fs.writeFileString(file, text))),
        { discard: true },
    );
    return root;
});
const bundled = (root: string, plugins: readonly Plugin[]) =>
    Effect.tryPromise({
        try: () => build({ root, configFile: false, logLevel: 'silent', plugins: [...plugins], build: { write: false, rolldownOptions: { input: `${root}/entry.js`, treeshake: false }, reportCompressedSize: false } }),
        catch: (cause) => new Cause.UnknownError(cause, Error.isError(cause) ? cause.message : 'Unexpected non-Error build refusal'),
    }).pipe(
        Effect.map((built) => {
            assert('output' in built);
            return new Map(built.output.flatMap((file) => (file.type === 'asset' ? [[file.fileName, file.source] as const] : [])));
        }),
    );
const bundleParser = Effect.fnUntraced(function* (size: number) {
    const fs = yield* FileSystem.FileSystem;
    const root = yield* pluginRoot({ 'entry.js': "import { shade } from 'sample-parser'; console.log(shade);", 'parser.wasm': '' });
    yield* fs.truncate(`${root}/parser.wasm`, size);
    const { name, generateBundle } = vitePlugin();
    assert(generateBundle);
    const marker: Plugin = {
        name: 'sample-parser',
        resolveId(id) {
            return id === 'sample-parser' ? { id: '\0sample-parser', meta: { [name]: `${root}/parser.wasm` } } : null;
        },
        load(id) {
            return id === '\0sample-parser' ? 'console.log("sample"); export const shade = "blue";' : null;
        },
    };
    return yield* bundled(root, [marker, { name: 'sample-generation', generateBundle }]);
});
const bundleManifests = Effect.fnUntraced(function* (files: Readonly<Record<string, string>>) {
    const root = yield* pluginRoot({ 'entry.js': 'export const ready = true;', ...HOOKS, ...files });
    const { buildStart } = vitePlugin();
    assert(buildStart);
    return yield* bundled(root, [{ name: 'sample-start', buildStart }]);
});

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('Vite plugin manifests', () => {
    it.live('names an output entry for each hook module of the manifest, folders kept', () =>
        Effect.gen(function* () {
            const path = yield* Path.Path;
            const root = yield* pluginRoot(HOOKS);

            expect(yield* claudeCodePlugin.modules(root)).toStrictEqual({ alpha: path.join(root, 'hooks/alpha.ts'), 'nested/beta': path.join(root, 'hooks/nested/beta.ts') });
        }).pipe(Effect.provide(layer)),
    );

    it.live.each([
        { manifest: 'no package manifest', files: {}, packed: [] },
        { manifest: 'a package manifest without files', files: { 'package.json': '{}' }, packed: [] },
        { manifest: 'a package manifest naming files', files: { 'package.json': '{"files":["icons/*","README.md"]}' }, packed: ['icons/*', 'README.md'] },
    ])('packs $packed beside $manifest', ({ files, packed }) =>
        Effect.gen(function* () {
            const root = yield* pluginRoot(files);

            expect(yield* claudeCodePlugin.files(root)).toStrictEqual(packed);
        }).pipe(Effect.provide(layer)),
    );

    it.live('emits the hooks manifest over built modules, and the types the plugin declares', () =>
        Effect.gen(function* () {
            const assets = yield* bundleManifests({ '.claude-plugin/plugin.json': '{"types":"./types.d.ts"}', 'types.d.ts': 'export type Sample = number;' });

            expect(assets.get('hooks/hooks.json')).toBe('{"modules":["./alpha.js","./nested/beta.js"]}');
            expect(assets.get('types.d.ts')).toBe('export type Sample = number;');
        }).pipe(Effect.provide(layer)),
    );

    it.live('refuses types outside the plugin root', () =>
        Effect.gen(function* () {
            const refused = yield* Effect.flip(bundleManifests({ '.claude-plugin/plugin.json': '{"types":"../outside.d.ts"}' }));

            expect(refused.message).toContain('types ../outside.d.ts resolves outside the plugin root');
        }).pipe(Effect.provide(layer)),
    );

    it.live('emits a parser exactly at the resource limit', () =>
        Effect.gen(function* () {
            const assets = yield* bundleParser(LIMIT);

            expect(assets.get('hooks/main.wasm')?.length).toBe(LIMIT);
        }).pipe(Effect.provide(layer)),
    );

    it.live('refuses a parser one byte past the resource limit', () =>
        Effect.gen(function* () {
            const refused = yield* Effect.flip(bundleParser(LIMIT + 1));

            expect(refused.message).toContain('over the 64');
        }).pipe(Effect.provide(layer)),
    );
});
