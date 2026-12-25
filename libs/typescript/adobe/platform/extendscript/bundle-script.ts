import { dirname } from 'node:path';
import { checks } from '@rasm/vite/checks';
import { workspace } from '@rasm/vite/workspace';
import { Array, Cause, Codegen, Effect } from 'effect';
import { build, normalizePath } from 'vite';
import { lower } from '#/lower';

// --- [OPERATIONS] ----------------------------------------------------------------------

const bundleScript = Effect.fnUntraced(function* (entries: Array.NonEmptyReadonlyArray<string>, name?: string) {
    const files = Array.map(entries, normalizePath);
    const built = yield* Effect.tryPromise({
        try: () =>
            build({
                root: dirname(Array.headNonEmpty(files)),
                configFile: false,
                logLevel: 'warn',
                plugins: [checks(), workspace()],
                build: {
                    write: false,
                    rolldownOptions: {
                        platform: 'neutral',
                        input: name === undefined ? `data:text/javascript,${encodeURIComponent(files.map((file) => `import ${Codegen.literal(file)};`).join(''))}` : Array.headNonEmpty(files),
                        preserveEntrySignatures: 'exports-only',
                        treeshake: { moduleSideEffects: (path) => files.includes(path) || undefined },
                        output: { format: 'iife', ...(name !== undefined && { name }), generatedCode: { symbols: false }, minify: false },
                    },
                },
            }),
        catch: (cause) => new Cause.UnknownError(cause, `bundle of ${entries.join(', ')}: build failed`),
    });
    const { output } = yield* 'output' in built ? Effect.succeed(built) : new Cause.NoSuchElementError(`bundle of ${entries.join(', ')}: no output`);
    return (yield* lower(output[0].code, { filename: output[0].fileName, minify: true })).code;
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { bundleScript };
