import { PgClient, PgTypes } from '@effect/sql-pg';
import { BigInt, DateTime, Effect, Function, Option, Result } from 'effect';
import { Engine } from '#/engine';
import { postgresDialect } from '#/postgres/dialect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const epoch = Temporal.Instant.from('2000-01-01T00:00:00Z').epochMilliseconds;

// --- [OPERATIONS] ----------------------------------------------------------------------

const fixed =
    <A>(name: string, width: number, read: (view: DataView) => A) =>
    (bytes: Uint8Array, offset: number, size: number) => {
        const failure = () => new PgTypes.CodecError({ message: `${name} expects ${width} bytes, received ${size}` });
        return Result.try({ try: () => read(new DataView(bytes.buffer, bytes.byteOffset + offset, size)), catch: failure }).pipe(Result.filterOrFail(() => size === width, failure));
    };
const types = () => {
    const { OID, ParameterTypeId, decode, encode, writeParameter } = PgTypes;
    const registry = PgTypes.makeRegistry();
    const register = <A>(oid: number, read: NonNullable<PgTypes.Codec<A>['read']>) => registry.register(oid, { read, decode: (bytes) => read(bytes, 0, bytes.byteLength), encode: (value) => encode(value, oid), write: (sink, value) => writeParameter(sink, { [ParameterTypeId]: ParameterTypeId, oid, value }) });
    register(OID.int8, (bytes, offset, size) => Result.map(fixed('int8', 8, (view) => view.getBigInt64(0))(bytes, offset, size), (value) => Option.getOrElse(BigInt.toNumber(value), () => value)));
    register(OID.timestamptz, (bytes, offset, size) =>
        Result.flatMap(fixed('timestamptz', 8, (view) => view.getBigInt64(0))(bytes, offset, size), (micros) =>
            DateTime.make(globalThis.Number(micros / 1000n) + epoch).pipe(
                Option.match({
                    onNone: () => Result.fail(new PgTypes.CodecError({ message: `Unsupported timestamptz value: ${micros}` })),
                    onSome: Function.flow(DateTime.formatIso, Result.succeed),
                }),
            ),
        ),
    );
    register(OID.jsonb, (bytes, offset, size) => {
        const body = bytes.subarray(offset, offset + size);
        return body.length === size && size > 1 && body[0] === 1 ? decode(body.subarray(1), OID.text, 1) : Result.fail(new PgTypes.CodecError({ message: 'Invalid jsonb wire format' }));
    });
    register(OID.bool, (bytes, offset, size) =>
        fixed('bool', 1, (view) => view.getUint8(0))(bytes, offset, size).pipe(
            Result.filterOrFail(
                (byte) => byte < 2,
                (byte) => new PgTypes.CodecError({ message: `Invalid bool wire value: ${byte}` }),
            ),
        ),
    );
    return registry;
};
const dialect = (client: PgClient.PgClient, names: Engine['Service']['names']) => Effect.flatMap(client.poolStats, ({ max }) => postgresDialect(names, { singleConnection: max === 1 }));

// --- [COMPOSITION] ---------------------------------------------------------------------

const Pg = {
    ...Engine.driver(PgClient.PgClient, (config: PgClient.PgPoolConfig) => PgClient.make({ ...config, transformJson: false, types: types() }), dialect),
    client: Engine.driver(PgClient.PgClient, (config: Parameters<typeof PgClient.makeClient<never>>[0]) => PgClient.makeClient({ ...config, transformJson: false, types: types() }), dialect),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Pg };
