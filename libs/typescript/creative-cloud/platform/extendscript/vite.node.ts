import { createRequire } from 'node:module';
import { checks } from '@rasm/vite/checks';
import { Array, Cause, Effect, Schema } from 'effect';
import type { MacroContext } from 'unplugin-macros';
import { build, type Rolldown } from 'vite';
import { lower } from '#/declarations.node';

// --- [MODELS] --------------------------------------------------------------------------

const Built = Schema.Struct({ output: Schema.NonEmptyArray(Schema.Struct({ code: Schema.String })) }).annotate({ description: 'Single-environment Vite build output, entry chunk first' });

// --- [OPERATIONS] ----------------------------------------------------------------------

const extendscript = (): Rolldown.Plugin => ({ name: 'extendscript', renderChunk: (code) => Effect.runPromise(lower(code, lower.extendscript)) });
const bundle: (entry: string, name: string) => Promise<string> = function (this: Pick<MacroContext, 'id'>, entry: string, name: string): Promise<string> {
    const input = createRequire(this.id).resolve(entry);
    return Effect.tryPromise({
        try: () =>
            build({
                configFile: false,
                logLevel: 'warn',
                plugins: [checks()],
                build: {
                    write: false,
                    rolldownOptions: {
                        input,
                        platform: 'neutral',
                        preserveEntrySignatures: 'exports-only',
                        output: { format: 'iife', name, generatedCode: { symbols: false }, minify: false, plugins: extendscript() },
                    },
                },
            }),
        catch: (cause) => new Cause.UnknownError(cause, `Build of ${input} failed`),
    }).pipe(
        Effect.flatMap(Schema.decodeUnknownEffect(Built)),
        Effect.map(({ output }) => Array.headNonEmpty(output).code),
        Effect.runPromise,
    );
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { bundle, extendscript };
