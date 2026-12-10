import { dirname } from 'node:path';
import { Array, Effect, FileSystem, Match, Predicate, Record, Schema, Stream, String, Struct } from 'effect';
import { Csv, Ndjson } from 'effect/encoding';
import { NxError } from '#/errors';

// --- [OPERATIONS] ----------------------------------------------------------------------

const readOptional = (filePath: string) => FileSystem.FileSystem.use((fs) => fs.readFileString(filePath)).pipe(Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeed('')));

const makeLedger = <Row>(codec: { readonly parse: (text: string, subject: string) => Effect.Effect<readonly Row[], NxError>; readonly format: (rows: readonly Row[], options?: { readonly headers?: boolean; readonly subject?: string }) => Effect.Effect<string, NxError>; readonly withHeader: boolean }) => ({
    parse: codec.parse,
    format: codec.format,
    read: (filePath: string) => readOptional(filePath).pipe(Effect.flatMap((text) => codec.parse(text, filePath))),
    append: Effect.fnUntraced(function* (filePath: string, rows: readonly Row[]) {
        const fs = yield* FileSystem.FileSystem;
        const existing = yield* readOptional(filePath);
        const emptyExisting = String.isEmpty(existing.trim());
        const encoded = Array.isReadonlyArrayEmpty(rows) ? '' : yield* codec.format(rows, { headers: codec.withHeader && emptyExisting, subject: filePath });
        const prefix = !emptyExisting && String.isNonEmpty(encoded) && !existing.endsWith('\n') ? '\n' : '';
        yield* Effect.when(fs.makeDirectory(dirname(filePath), { recursive: true }).pipe(Effect.andThen(fs.writeFileString(filePath, `${prefix}${encoded}`, { flag: emptyExisting ? 'w' : 'a' }))), Effect.succeed(String.isNonEmpty(encoded)));
    }),
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const Ledger = {
    tsv: <S extends Schema.Constraint & { readonly DecodingServices: never; readonly EncodingServices: never; readonly fields: Record.ReadonlyRecord<string, unknown> }>(schema: S) => {
        const columns = Struct.keys(schema.fields);
        const header = columns.join('\t');
        const stringTree = Schema.toCodecStringTree(schema);
        return {
            columns,
            header,
            ...makeLedger<S['Type']>({
                withHeader: true,
                parse: (text, subject) => {
                    const clean = text.replace(/^\uFEFF/u, '');
                    const trimmed = clean.trim();
                    const firstLine = trimmed.split(/\r?\n/u, 1)[0] ?? '';
                    return Match.value({ empty: String.isEmpty(trimmed), matchesHeader: firstLine === header }).pipe(
                        Match.when({ empty: true }, () => Effect.succeed(Array.empty<S['Type']>())),
                        Match.when({ matchesHeader: false }, () => Effect.fail(NxError.of({ _tag: 'Mismatch', field: 'header', expected: header, actual: firstLine }, subject))),
                        Match.orElse(() => Stream.make(clean).pipe(Stream.pipeThroughChannel(Csv.decodeSchemaString(schema)({ delimiter: '\t', headers: true, ignoreEmptyLines: true })), Stream.runCollect, Effect.mapError(NxError.from({ _tag: 'Undecodable', files: [subject] }, subject)))),
                    );
                },
                format: (rows, options) =>
                    Stream.fromIterable(rows).pipe(
                        Stream.mapEffect((row) => Schema.encodeEffect(stringTree)(row)),
                        Stream.map((row) => (Predicate.isReadonlyObject(row) ? Record.map(row, (cell) => (Predicate.isString(cell) ? cell.replaceAll(/[\t\r\n]+/gu, ' ').trim() : undefined)) : Record.empty<string, string | undefined>())),
                        Stream.pipeThroughChannel(Csv.encodeString({ delimiter: '\t', newline: '\n', columns, headers: options?.headers ?? false })),
                        Stream.mkString,
                        Effect.mapError(NxError.from({ _tag: 'Undecodable' }, options?.subject ?? 'tsv')),
                    ),
            }),
        };
    },
    ndjson: <S extends Schema.Constraint & { readonly DecodingServices: never; readonly EncodingServices: never }>(schema: S) =>
        makeLedger<S['Type']>({
            withHeader: false,
            parse: (text, subject) => Stream.make(text.replace(/^\uFEFF/u, '')).pipe(Stream.pipeThroughChannel(Ndjson.decodeSchemaString(schema)({ ignoreEmptyLines: true })), Stream.runCollect, Effect.mapError(NxError.from({ _tag: 'Undecodable', files: [subject] }, subject))),
            format: (entries, options) => Stream.fromIterable(entries).pipe(Stream.pipeThroughChannel(Ndjson.encodeSchemaString(schema)()), Stream.mkString, Effect.mapError(NxError.from({ _tag: 'Undecodable' }, options?.subject ?? 'ndjson'))),
        }),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Ledger };
