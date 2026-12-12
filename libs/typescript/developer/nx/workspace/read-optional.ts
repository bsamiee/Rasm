import { Array, Effect, FileSystem, Option } from 'effect';

// --- [COMPOSITION] ---------------------------------------------------------------------

const readOptional = {
    file: (at: string) =>
        FileSystem.FileSystem.use((fs) => fs.readFileString(at)).pipe(
            Effect.asSome,
            Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeed(Option.none<string>())),
        ),
    folder: (at: string) => FileSystem.FileSystem.use((fs) => fs.readDirectory(at)).pipe(Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeed(Array.empty<string>()))),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { readOptional };
