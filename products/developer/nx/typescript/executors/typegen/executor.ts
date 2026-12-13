import { dirname, posix, resolve } from 'node:path';
import { generateTypes, loadAndParseConfig } from '@cloudflare/config';
import { executor } from '@rasm/nx/executor';
import { Cause, Effect, FileSystem, Option, Schema } from 'effect';

// --- [COMPOSITION] ---------------------------------------------------------------------

const typegen = executor(
    Schema.Struct({
        outputPath: Schema.NonEmptyString.annotate({ description: 'Workspace-relative Worker declaration file' }),
        includeRuntime: Schema.Boolean.annotate({ description: 'Include workerd runtime declarations' }),
        mode: Schema.optionalKey(Schema.String).annotate({ description: 'Mode passed to the Cloudflare configuration' }),
    }).annotate({ description: 'Generates Cloudflare Worker binding declarations and optional workerd runtime types' }),
    function* ({ outputPath, includeRuntime, mode, dryRun }, { project, root }) {
        yield* dryRun ? Cause.done(`would generate: ${outputPath}`) : Effect.void;
        const fs = yield* FileSystem.FileSystem;
        const configPath = posix.join(project.data.root, 'cloudflare.config.ts');
        const source = resolve(root, configPath);
        const output = resolve(root, outputPath);
        const directory = dirname(output);
        const [{ config }, existingContent] = yield* Effect.all(
            [Effect.tryPromise({ try: () => loadAndParseConfig(source, { mode, isPreview: false }), catch: (cause) => new Cause.UnknownError(cause, `Failed to load ${configPath}`) }), fs.readFileString(output).pipe(Effect.catchReason('PlatformError', 'NotFound', () => Effect.undefined))],
            { concurrency: 'unbounded' },
        );
        const { compatibilityDate, compatibilityFlags } = yield* Effect.fromOption(Option.fromUndefinedOr(config.worker), () => new Cause.NoSuchElementError(`${configPath} must define a Worker`));
        const bindings = generateTypes({ configPath: source, outputPath: output });
        const content = includeRuntime
            ? yield* Effect.tryPromise({
                  try: () => import('@cloudflare/runtime-types').then(({ appendRuntimeTypes }) => appendRuntimeTypes(bindings, { compatibilityDate, ...(compatibilityFlags !== undefined && { compatibilityFlags }), ...(existingContent !== undefined && { existingContent }) })),
                  catch: (cause) => new Cause.UnknownError(cause, `Failed to generate runtime types for ${configPath}`),
              })
            : bindings;
        yield* content === existingContent
            ? Effect.void
            : fs.makeDirectory(directory, { recursive: true }).pipe(
                  Effect.andThen(fs.makeTempFileScoped({ directory })),
                  Effect.tap((file) => fs.writeFileString(file, content)),
                  Effect.flatMap((file) => fs.rename(file, output)),
              );
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { typegen };
