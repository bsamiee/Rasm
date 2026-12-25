import { dirname } from 'node:path';
import { checks } from '@rasm/vite/checks';
import { Array, Cause, Codegen, Effect, Predicate, Struct } from 'effect';
import { defineMacro, resolveMacroPath } from 'unplugin-macros';
import { build, normalizePath } from 'vite';
import { ExtendScript } from '#/script';

// --- [OPERATIONS] ----------------------------------------------------------------------

const bundleScript = defineMacro(function bundleScript(...[entry, name]: [entry: string, name?: string | undefined] | [entries: Array.NonEmptyReadonlyArray<string>]) {
    const { id } = this;
    const entries = Predicate.isString(entry) ? Array.make(entry) : entry;
    return Effect.tryPromise({
        try: () => {
            const files = Array.map(entries, (target) => normalizePath(resolveMacroPath(target, id)));
            return build({
                root: dirname(id),
                configFile: false,
                logLevel: 'warn',
                plugins: [checks()],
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
            });
        },
        catch: (cause) => new Cause.UnknownError(cause, `bundle ${entries.join(', ')}: build failed`),
    }).pipe(
        Effect.filterOrFail(
            (built) => 'output' in built,
            () => new Cause.NoSuchElementError(`bundle ${entries.join(', ')}: no output`),
        ),
        Effect.flatMap(({ output }) => ExtendScript.lower(output[0].code, { filename: output[0].fileName })),
        Effect.map(Struct.get('code')),
        Effect.runPromise,
    );
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { bundleScript };
