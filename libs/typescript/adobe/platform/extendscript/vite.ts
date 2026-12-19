import { dirname } from 'node:path';
import { checks } from '@rasm/vite/checks';
import { Cause, Effect, Formatter, Struct } from 'effect';
import type { MacroContext } from 'unplugin-macros';
import { build, type Plugin } from 'vite';
import { ExtendScript } from '#/script';

// --- [OPERATIONS] ----------------------------------------------------------------------

const bundleScript: (entry: string, name?: string) => Promise<string> = function (this: Pick<MacroContext, 'id'>, entry, name) {
    const importer = this.id;
    const input = name === undefined ? `\0${entry}` : entry;
    const pattern = new RegExp(`^${RegExp.escape(input)}$`, 'u');
    return Effect.tryPromise({
        try: () =>
            build({
                root: dirname(importer),
                configFile: false,
                logLevel: 'warn',
                plugins: [
                    checks(),
                    name === undefined &&
                        ({
                            name: 'extendscript-entry',
                            enforce: 'pre',
                            sharedDuringBuild: true,
                            resolveId: {
                                filter: { id: [pattern, new RegExp(`^${RegExp.escape(entry)}$`, 'u')] },
                                handler(source, from) {
                                    return source === input ? input : this.resolve(source, from === input ? importer : from, { skipSelf: true }).then((resolved) => (resolved === null ? null : { ...resolved, moduleSideEffects: true }));
                                },
                            },
                            load: { filter: { id: pattern }, handler: () => ({ code: `import ${Formatter.formatJson(entry)};`, moduleType: 'js', description: `Side-effect-preserving ExtendScript entry wrapper for ${entry}` }) },
                        } satisfies Plugin),
                ],
                build: { write: false, rolldownOptions: { input, platform: 'neutral', preserveEntrySignatures: 'exports-only', output: { format: 'iife', ...(name !== undefined && { name }), generatedCode: { symbols: false }, minify: false } } },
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
