import { PgClient, PgTypes } from '@effect/sql-pg';
import { BigInt, DateTime, Effect, Option, Predicate, Result } from 'effect';
import { postgresDialect } from '#/dialects/postgres/dialect';
import { SqlDialect } from '#/sql-dialect';

// --- [OPERATIONS] ----------------------------------------------------------------------

const codecError = (message: string) => new PgTypes.CodecError({ message });

const makeTypeRegistry = () => {
    const { OID, ParameterTypeId, decode, encode, writeParameter } = PgTypes;
    const registry = PgTypes.makeRegistry();
    const builtins = PgTypes.makeRegistry();
    const register = <A>(oid: number, read: NonNullable<PgTypes.Codec<A>['read']>) => registry.register(oid, { read, decode: (bytes) => read(bytes, 0, bytes.byteLength), encode: (value) => encode(value, oid), write: (sink, value) => writeParameter(sink, { [ParameterTypeId]: ParameterTypeId, oid, value }) });
    const registerMapped = <A>(oid: number, read: (value: unknown) => Result.Result<A, PgTypes.CodecError>) => register(oid, (bytes, offset, size) => decode(bytes.subarray(offset, offset + size), oid, 1, builtins).pipe(Result.flatMap(read)));
    registerMapped(OID.int8, (value) =>
        Predicate.isBigInt(value)
            ? BigInt.toNumber(value).pipe(
                  Option.getOrElse(() => value),
                  Result.succeed,
              )
            : Result.fail(codecError('Expected PostgreSQL int8 to decode to bigint')),
    );
    registerMapped(OID.timestamptz, (value) =>
        Option.liftPredicate(value, Predicate.isDate).pipe(
            Option.flatMap(DateTime.make),
            Option.map(DateTime.formatIso),
            Result.fromOption(() => codecError('Unsupported timestamptz value')),
        ),
    );
    register(OID.jsonb, (bytes, offset, size) => {
        const body = bytes.subarray(offset, offset + size);
        return body.length === size && size > 1 && body[0] === 1 ? decode(body.subarray(1), OID.text, 1) : Result.fail(codecError('Invalid jsonb wire format'));
    });
    register(OID.bool, (bytes, offset, size) => {
        const byte = bytes[offset];
        return size === 1 && (byte === 0 || byte === 1) ? Result.succeed(byte) : Result.fail(codecError(`Invalid bool wire value: ${byte} in ${size} bytes`));
    });
    return registry;
};

const dialect = (client: PgClient.PgClient) => Effect.flatMap(client.poolStats, ({ max }) => postgresDialect(client, { batched: true, singleConnection: max === 1 }));

// --- [COMPOSITION] ---------------------------------------------------------------------

const Pg = {
    ...SqlDialect.driver(PgClient.PgClient, (config: PgClient.PgPoolConfig) => PgClient.make({ ...config, transformJson: false, types: makeTypeRegistry() }), dialect),
    layerConnection: SqlDialect.driver(PgClient.PgClient, (config: Parameters<typeof PgClient.makeClient<never>>[0]) => PgClient.makeClient({ ...config, transformJson: false, types: makeTypeRegistry() }), dialect).layer,
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Pg };
