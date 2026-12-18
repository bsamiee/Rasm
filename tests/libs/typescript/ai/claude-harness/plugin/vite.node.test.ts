import { layer } from '@effect/platform-node/NodeServices';
import { assert, describe, expect, it } from '@effect/vitest';
import { claudeCodePlugin } from '@rasm/claude-harness/plugin/vite.node';
import { Cause, Effect, FileSystem, Path } from 'effect';
import { build, type Plugin } from 'vite';

// --- [OPERATIONS] ----------------------------------------------------------------------

const bundleParser = Effect.fnUntraced(function* (size: number) {
    const [fs, path] = yield* Effect.all([FileSystem.FileSystem, Path.Path]);
    const root = yield* fs.makeTempDirectoryScoped();
    const parser = path.join(root, 'parser.wasm');
    const entry = path.join(root, 'entry.js');
    yield* fs.writeFile(parser, new Uint8Array());
    yield* fs.truncate(parser, size);
    yield* fs.writeFileString(entry, "import { shade } from 'sample-parser'; console.log(shade);");
    const plugin = claudeCodePlugin().plugins?.find((candidate): candidate is Plugin => typeof candidate === 'object' && candidate !== null && 'name' in candidate && candidate.name === '@rasm/claude-harness/plugin/vite.node');
    assert(plugin?.generateBundle);
    const marker: Plugin = {
        name: 'fixture-parser',
        resolveId(id) {
            return id === 'sample-parser' ? { id: '\0sample-parser', meta: { [plugin.name]: parser } } : null;
        },
        load(id) {
            return id === '\0sample-parser' ? 'console.log("fixture"); export const shade = "blue";' : null;
        },
    };
    return yield* Effect.tryPromise({
        try: () => build({ root, configFile: false, logLevel: 'silent', plugins: [marker, { name: 'fixture-generation', generateBundle: plugin.generateBundle }], build: { write: false, rolldownOptions: { input: entry, treeshake: false }, reportCompressedSize: false } }),
        catch: (cause) => new Cause.UnknownError(cause, Error.isError(cause) ? cause.message : 'Unexpected non-Error build refusal'),
    });
});

// --- [TESTS] ---------------------------------------------------------------------------

describe('Vite plugin manifests', () => {
    it.live('derives output entries from the manifest and preserves nested module stems', () =>
        Effect.gen(function* () {
            const [fs, path] = yield* Effect.all([FileSystem.FileSystem, Path.Path]);
            const root = yield* fs.makeTempDirectoryScoped();
            yield* fs.makeDirectory(path.join(root, 'hooks'));
            yield* fs.writeFileString(path.join(root, 'hooks/hooks.json'), '{"modules":["./alpha.ts","./nested/beta.ts"]}');

            expect(yield* claudeCodePlugin.modules(root)).toStrictEqual({ alpha: path.join(root, 'hooks/alpha.ts'), 'nested/beta': path.join(root, 'hooks/nested/beta.ts') });
            expect(yield* claudeCodePlugin.files(root)).toStrictEqual([]);

            yield* fs.writeFileString(path.join(root, 'package.json'), '{"files":["icons/*","README.md"]}');

            expect(yield* claudeCodePlugin.files(root)).toStrictEqual(['icons/*', 'README.md']);
        }).pipe(Effect.provide(layer)),
    );

    it.live('emits a parser exactly at the resource limit', () =>
        Effect.gen(function* () {
            const built = yield* bundleParser(64 * 1024 * 1024);
            assert('output' in built);
            const parser = built.output.filter((file) => file.type === 'asset').find((file) => file.fileName === 'hooks/main.wasm');

            expect(parser?.source).toBeInstanceOf(Uint8Array);
            expect(parser?.source.length).toBe(64 * 1024 * 1024);
        }).pipe(Effect.provide(layer)),
    );

    it.live('refuses a parser one byte past the resource limit', () =>
        Effect.gen(function* () {
            const failed = yield* Effect.flip(bundleParser(64 * 1024 * 1024 + 1));

            expect(failed.message).toContain('over the 64');
        }).pipe(Effect.provide(layer)),
    );
});
