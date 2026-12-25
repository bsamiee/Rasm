import { dirname } from 'node:path';
import { buildDefaults } from '@rasm/vite/build-defaults';
import { workspace } from '@rasm/vite/workspace';
import { Array, Cause, Codegen, Effect } from 'effect';
import { build, normalizePath } from 'vite';
import { lowerScript } from '#/lower-script';

// --- [OPERATIONS] ----------------------------------------------------------------------

const bundleScript = Effect.fnUntraced(function* (entries: Array.NonEmptyReadonlyArray<string>, name?: string) {
    const files = Array.map(entries, normalizePath);
    const input = `data:text/javascript,${encodeURIComponent(files.map((file) => `${name === undefined ? 'import' : 'export * from'} ${Codegen.literal(file)};`).join(''))}`;
    const bundle = yield* Effect.tryPromise({
        try: () =>
            build({
                root: dirname(Array.headNonEmpty(files)),
                configFile: false,
                logLevel: 'warn',
                plugins: [buildDefaults(), workspace()],
                build: {
                    write: false,
                    rolldownOptions: { platform: 'neutral', input, preserveEntrySignatures: 'exports-only', treeshake: { moduleSideEffects: (path) => files.includes(path) || undefined }, output: { format: 'iife', ...(name !== undefined && { name }), generatedCode: { symbols: false }, minify: false } },
                },
            }),
        catch: (cause) => new Cause.UnknownError(cause, `bundle of ${entries.join(', ')}: build failed`),
    });
    const { output } = yield* 'output' in bundle ? Effect.succeed(bundle) : new Cause.NoSuchElementError(`bundle of ${entries.join(', ')}: no output`);
    return (yield* lowerScript(output[0].code, { filename: output[0].fileName, minify: true })).code;
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { bundleScript };
