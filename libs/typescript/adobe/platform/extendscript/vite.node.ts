import { dirname } from 'node:path';
import { checks } from '@rasm/vite/checks';
import { Array, Cause, Effect, Schema } from 'effect';
import type { MacroContext } from 'unplugin-macros';
import { build } from 'vite';
import { ExtendScriptEnvelope, lower } from '#/lowering.node';

// --- [MODELS] --------------------------------------------------------------------------

const Built = Schema.Struct({ output: Schema.NonEmptyArray(Schema.Struct({ code: Schema.String })) });

// --- [OPERATIONS] ----------------------------------------------------------------------

const bundle: (entry: string, name: string) => Promise<string> = function (this: Pick<MacroContext, 'id'>, entry, name) {
    return Effect.tryPromise({
        try: () =>
            build({
                root: dirname(this.id),
                configFile: false,
                logLevel: 'warn',
                plugins: [checks()],
                build: {
                    write: false,
                    rolldownOptions: {
                        input: entry,
                        platform: 'neutral',
                        preserveEntrySignatures: 'exports-only',
                        output: { format: 'iife', name, generatedCode: { symbols: false }, minify: false, plugins: { name: 'extendscript', renderChunk: (code, { fileName }) => Effect.runPromise(lower(code, fileName, ExtendScriptEnvelope.engine)) } },
                    },
                },
            }),
        catch: (cause) => new Cause.UnknownError(cause, `Build of ${entry} failed`),
    }).pipe(
        Effect.flatMap(Schema.decodeUnknownEffect(Built)),
        Effect.map(({ output }) => Array.headNonEmpty(output).code),
        Effect.runPromise,
    );
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { bundle };
