import { ReasonError } from '@rasm/errors/reason';
import { Effect, FileSystem, Option, Schema } from 'effect';

// --- [ERRORS] --------------------------------------------------------------------------

class BenchmarkError extends ReasonError.tagged<BenchmarkError>()('BenchmarkError', {
    Undecodable: { files: Schema.Array(Schema.String) },
    Missing: { expected: Schema.String, searched: Schema.String.pipe(Schema.Array, Schema.optionalKey) },
    Mismatch: { field: Schema.optionalKey(Schema.String), expected: Schema.String, actual: Schema.String },
    Refused: { detail: Schema.String, findings: Schema.String.pipe(Schema.Array, Schema.optionalKey) },
}) {
    static readonly decode =
        <S extends Schema.Top & { readonly DecodingServices: never }>(schema: S, subject: string) =>
        (input: unknown) =>
            Schema.decodeUnknownEffect(schema)(input).pipe(Effect.mapError(BenchmarkError.from({ _tag: 'Undecodable', files: [subject] }, subject)));

    static readonly readOptional = <S extends Schema.Top & { readonly DecodingServices: never }>(schema: S, file: string) =>
        FileSystem.FileSystem.use((fs) => fs.readFileString(file)).pipe(
            Effect.flatMap(BenchmarkError.decode(schema, file)),
            Effect.asSome,
            Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeed(Option.none<S['Type']>())),
        );
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { BenchmarkError };
