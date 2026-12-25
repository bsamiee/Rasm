import { fileURLToPath } from 'node:url';
import { assert, it } from '@effect/vitest';
import { Array, Effect } from 'effect';
import { type AliasOptions, build } from 'vite';

// --- [OPERATIONS] ----------------------------------------------------------------------

const fileSystemStubs = Effect.fnUntraced(function* (alias: AliasOptions) {
    const built = yield* Effect.promise(() => build({ configFile: false, logLevel: 'silent', resolve: { alias }, build: { write: false, minify: false, target: 'esnext', rolldownOptions: { input: fileURLToPath(import.meta.resolve('@rasm/web-media/ingest/serve')) } } }));
    return Array.ensure(built)
        .flatMap((bundle) => ('output' in bundle ? bundle.output : []))
        .flatMap((file) => (file.type === 'chunk' ? file.moduleIds : []))
        .filter((id) => id.includes('node:fs/promises'));
});

// --- [TESTS] ---------------------------------------------------------------------------

it.effect(
    'gives a worker built without the plugin of this package its interpreter by one alias, where a browser build leaves an empty module',
    Effect.fnUntraced(function* () {
        const [bare, aliased] = yield* Effect.forEach([{}, { 'node:fs/promises': fileURLToPath(import.meta.resolve('@rasm/web-media/ingest/interpreter-file')) }], (alias) => fileSystemStubs(alias), { concurrency: 'unbounded' });

        assert.lengthOf(bare ?? [], 1);
        assert.deepStrictEqual(aliased, []);
    }),
);
