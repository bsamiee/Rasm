import { dirname, join } from 'node:path';
import { generateTypes, loadAndParseConfig } from '@cloudflare/config';
import { Cause, Effect, Option } from 'effect';

// --- [VALUES] --------------------------------------------------------------------------

const OUTPUT = '.cloudflare/types/index.d.ts';

// --- [EXPORTS] -------------------------------------------------------------------------

export default ({ includeRuntime, mode }: { readonly includeRuntime: boolean; readonly mode?: string }) => ({
    [OUTPUT]: {
        sources: { source: { file: 'cloudflare.config.ts' } },
        make: Effect.fnUntraced(function* ({ source }: { readonly source: string }) {
            const generationError = (cause: unknown) => new Cause.UnknownError(cause, `Failed to generate Worker types for ${source}`);
            const { config } = yield* Effect.tryPromise({ try: () => loadAndParseConfig(source, { mode, isPreview: false }), catch: generationError });
            const { compatibilityDate, compatibilityFlags } = yield* Effect.fromOption(Option.fromUndefinedOr(config.worker), () => new Cause.NoSuchElementError(`${source} must define a Worker`));
            const bindings = generateTypes({ configPath: source, outputPath: join(dirname(source), OUTPUT) });
            return includeRuntime ? yield* Effect.tryPromise({ try: () => import('@cloudflare/runtime-types').then(({ appendRuntimeTypes }) => appendRuntimeTypes(bindings, { compatibilityDate, ...(compatibilityFlags !== undefined && { compatibilityFlags }) })), catch: generationError }) : bindings;
        }),
    },
});
