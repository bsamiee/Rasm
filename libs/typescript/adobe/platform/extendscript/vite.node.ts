import { dirname } from 'node:path';
import { checks } from '@rasm/vite/checks';
import { Cause, Effect, Struct } from 'effect';
import type { MacroContext } from 'unplugin-macros';
import { build } from 'vite';
import { ExtendScript } from '#/script.node';

// --- [CONSTANTS] -----------------------------------------------------------------------

const VIRTUAL_ENTRY = '\0extendscript-entry';

// --- [OPERATIONS] ----------------------------------------------------------------------

const bundleScript: (entry: string, name?: string) => Promise<string> = function (this: Pick<MacroContext, 'id'>, entry, name) {
    const importer = this.id;
    const named = name !== undefined;
    return Effect.tryPromise({
        try: () =>
            build({
                root: dirname(importer),
                configFile: false,
                logLevel: 'warn',
                plugins: [
                    checks(),
                    named
                        ? undefined
                        : {
                              name: 'extendscript-entry',
                              enforce: 'pre',
                              resolveId(source, from) {
                                  if (from === VIRTUAL_ENTRY) {
                                      return this.resolve(source, importer, { skipSelf: true }).then((resolved) => (resolved === null ? null : { ...resolved, moduleSideEffects: true }));
                                  }
                                  return source === VIRTUAL_ENTRY ? VIRTUAL_ENTRY : undefined;
                              },
                              load: (source) => (source === VIRTUAL_ENTRY ? `import ${JSON.stringify(entry)};` : undefined),
                          },
                ],
                build: {
                    write: false,
                    rolldownOptions: {
                        input: named ? entry : VIRTUAL_ENTRY,
                        platform: 'neutral',
                        preserveEntrySignatures: 'exports-only',
                        output: {
                            format: 'iife',
                            ...(named ? { name } : {}),
                            generatedCode: { symbols: false },
                            minify: false,
                        },
                    },
                },
            }),
        catch: (cause) => new Cause.UnknownError(cause, `bundle ${entry}: build failed`),
    }).pipe(
        Effect.filterOrFail(
            (built) => 'output' in built,
            () => new Cause.NoSuchElementError(`bundle ${entry}: no output`),
        ),
        Effect.flatMap(({ output }) => ExtendScript.lower(output[0].code, output[0].fileName)),
        Effect.map(Struct.get('code')),
        Effect.runPromise,
    );
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { bundleScript };
