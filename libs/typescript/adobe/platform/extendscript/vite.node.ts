import { dirname } from 'node:path';
import { checks } from '@rasm/vite/checks';
import { Array, Cause, Effect, Schema, Struct } from 'effect';
import type { MacroContext } from 'unplugin-macros';
import { build, type Plugin } from 'vite';
import { ExtendScript } from '#/script.node';

// --- [CONSTANTS] -----------------------------------------------------------------------

const VIRTUAL_ENTRY = '\0extendscript-entry';

// --- [MODELS] --------------------------------------------------------------------------

const BuildOutput = Schema.Struct({ output: Schema.NonEmptyArray(Schema.Struct({ code: Schema.String })) });

// --- [OPERATIONS] ----------------------------------------------------------------------

const bundleScript: (entry: string, name?: string) => Promise<string> = function (this: Pick<MacroContext, 'id'>, entry, name) {
    const importer = this.id;
    const sideEffect: readonly Plugin[] =
        name === undefined
            ? [
                  {
                      name: 'extendscript-entry',
                      resolveId: (source) => (source === VIRTUAL_ENTRY ? VIRTUAL_ENTRY : undefined),
                      load(source) {
                          return source === VIRTUAL_ENTRY ? this.resolve(entry, importer).then((resolved) => `import ${JSON.stringify(resolved?.id ?? entry)};`) : undefined;
                      },
                  },
              ]
            : [];
    return Effect.tryPromise({
        try: () =>
            build({
                root: dirname(importer),
                configFile: false,
                logLevel: 'warn',
                plugins: [checks(), ...sideEffect],
                build: {
                    write: false,
                    rolldownOptions: {
                        input: name === undefined ? VIRTUAL_ENTRY : entry,
                        platform: 'neutral',
                        preserveEntrySignatures: 'exports-only',
                        output: {
                            format: 'iife',
                            ...(name === undefined ? {} : { name }),
                            generatedCode: { symbols: false },
                            minify: false,
                            plugins: { name: 'extendscript', renderChunk: (code, { fileName }) => Effect.runPromise(Effect.map(ExtendScript.lower(code, fileName), Struct.get('code'))) },
                        },
                    },
                },
            }),
        catch: (cause) => new Cause.UnknownError(cause, `bundle ${entry}: build failed`),
    }).pipe(
        Effect.flatMap(Schema.decodeUnknownEffect(BuildOutput)),
        Effect.map(({ output }) => Array.headNonEmpty(output).code),
        Effect.runPromise,
    );
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { bundleScript };
