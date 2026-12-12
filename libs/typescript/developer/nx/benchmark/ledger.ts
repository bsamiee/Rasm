import { dirname } from 'node:path';
import { type Array, Effect, FileSystem, Predicate, Record, Schema, Stream, String, Struct } from 'effect';
import { Csv } from 'effect/encoding';
import { NxError } from '#/errors';

// --- [COMPOSITION] ---------------------------------------------------------------------

const Ledger = {
    append: Effect.fnUntraced(function* <S extends Schema.Constraint & { readonly DecodingServices: never; readonly EncodingServices: never; readonly fields: Record.ReadonlyRecord<string, unknown> }>(schema: S, filePath: string, rows: Array.NonEmptyReadonlyArray<S['Type']>) {
        const fs = yield* FileSystem.FileSystem;
        const existing = yield* fs.readFileString(filePath).pipe(Effect.catchReason('PlatformError', 'NotFound', () => Effect.succeed('')));
        const headers = String.isEmpty(existing.trim());
        const stringTree = Schema.toCodecStringTree(schema);
        const encoded = yield* Stream.fromIterable(rows).pipe(
            Stream.mapEffect((row) => Schema.encodeEffect(stringTree)(row)),
            Stream.map((row) => (Predicate.isReadonlyObject(row) ? Record.map(row, (cell) => (Predicate.isString(cell) ? cell.replaceAll(/[\t\r\n]+/gu, ' ').trim() : undefined)) : Record.empty<string, string | undefined>())),
            Stream.pipeThroughChannel(Csv.encodeString({ delimiter: '\t', newline: '\n', columns: Struct.keys(schema.fields), headers })),
            Stream.mkString,
            Effect.mapError(NxError.from({ _tag: 'Undecodable' }, filePath)),
        );
        yield* fs.makeDirectory(dirname(filePath), { recursive: true });
        yield* fs.writeFileString(filePath, `${headers || existing.endsWith('\n') ? '' : '\n'}${encoded}`, { flag: headers ? 'w' : 'a' });
    }),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Ledger };
