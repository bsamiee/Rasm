import { PgClient, PgTypes } from '@effect/sql-pg';
import { type Config, DateTime, Effect, Option, Predicate, Result } from 'effect';
import { Engine } from '#/engine';
import { postgresDialect } from '#/postgres/dialect';

// --- [TYPES] ---------------------------------------------------------------------------

type PgConfig<R = never> = Omit<PgClient.PgPoolConfig<R>, 'types' | 'transformJson' | keyof Engine['Service']['names']>;
type PgSingleConfig<R = never> = Omit<Parameters<typeof PgClient.makeClient<R>>[0], 'types' | 'transformJson' | keyof Engine['Service']['names']>;

// --- [CONSTANTS] -----------------------------------------------------------------------

const pgEpochMs = Temporal.Instant.from('2000-01-01T00:00:00Z').epochMilliseconds;
const jsonbWireVersion = 1;

// --- [OPERATIONS] ----------------------------------------------------------------------

const readInt32 = (bytes: Uint8Array, offset: number) => ((bytes[offset] ?? 0) << 24) | ((bytes[offset + 1] ?? 0) << 16) | ((bytes[offset + 2] ?? 0) << 8) | (bytes[offset + 3] ?? 0);
const decodeInt64 = (bytes: Uint8Array, offset: number): Result.Result<number | bigint, PgTypes.CodecError> => {
    const high = readInt32(bytes, offset);
    const low = readInt32(bytes, offset + 4) >>> 0;
    const value = high * 4_294_967_296 + low;
    return Result.succeed(Number.isSafeInteger(value) ? value : (BigInt(high) << 32n) | BigInt(low));
};
const readInt64 = (name: string, bytes: Uint8Array, offset: number, size: number): Result.Result<number | bigint, PgTypes.CodecError> =>
    size === 8 && offset >= 0 && offset + 8 <= bytes.byteLength ? decodeInt64(bytes, offset) : Result.fail(new PgTypes.CodecError({ message: `${name} expects 8 bytes, received ${size}` }));
const pgClientConfig = (names: Engine['Service']['names']) => {
    const { OID, ParameterTypeId, decode, encode, writeParameter } = PgTypes;
    const types = PgTypes.makeRegistry();
    const register = <A>(oid: number, read: NonNullable<PgTypes.Codec<A>['read']>) =>
        types.register(oid, {
            read,
            decode: (bytes) => read(bytes, 0, bytes.byteLength),
            encode: (value) => encode(value, oid),
            write: (sink, value) => writeParameter(sink, { [ParameterTypeId]: ParameterTypeId, oid, value }),
        });
    register(OID.int8, (bytes, offset, size) => readInt64('int8', bytes, offset, size));
    register(OID.timestamptz, (bytes, offset, size) =>
        Result.flatMap(readInt64('timestamptz', bytes, offset, size), (micros) =>
            Option.match(DateTime.make((Predicate.isNumber(micros) ? Math.trunc(micros / 1000) : Number(micros / 1000n)) + pgEpochMs), {
                onNone: () => Result.fail(new PgTypes.CodecError({ message: `Unsupported timestamptz value: ${micros}` })),
                onSome: (instant) => instant.pipe(DateTime.formatIso, Result.succeed),
            }),
        ),
    );
    register(OID.jsonb, (bytes, offset, size) => (size > 1 && offset >= 0 && offset + size <= bytes.byteLength && bytes[offset] === jsonbWireVersion ? decode(bytes.subarray(offset + 1, offset + size), OID.text, 1) : Result.fail(new PgTypes.CodecError({ message: 'Invalid jsonb wire format' }))));
    register(OID.bool, (bytes, offset, size) =>
        Option.fromUndefinedOr(size === 1 && offset >= 0 && offset < bytes.byteLength ? bytes[offset] : undefined).pipe(
            Result.fromOption(() => new PgTypes.CodecError({ message: `bool expects 1 byte, received ${size}` })),
            Result.flatMap((byte) => (byte === 0 || byte === 1 ? Result.succeed(byte) : Result.fail(new PgTypes.CodecError({ message: `Invalid bool wire value: ${byte}` })))),
        ),
    );
    return { ...names, transformJson: false, types };
};
const dialect = (names: Engine['Service']['names']) => (client: PgClient.PgClient) => Effect.flatMap(client.poolStats, ({ max }) => postgresDialect(names, { singleConnection: max === 1 }));

// --- [COMPOSITION] ---------------------------------------------------------------------

const Pg = {
    layer: <R = never>(config: PgConfig<R>, names: Engine['Service']['names'] = Engine.names.snake) => Engine.provide(PgClient.PgClient, PgClient.make({ ...config, ...pgClientConfig(names) }), dialect(names)),
    layerConfig: <R = never>(config: Config.Wrap<PgConfig<R>>, names: Engine['Service']['names'] = Engine.names.snake) => Engine.provideConfig(PgClient.PgClient, config, (settings) => PgClient.make({ ...settings, ...pgClientConfig(names) }), dialect(names)),
    layerClient: <R = never>(config: PgSingleConfig<R>, names: Engine['Service']['names'] = Engine.names.snake) => Engine.provide(PgClient.PgClient, PgClient.makeClient({ ...config, ...pgClientConfig(names) }), dialect(names)),
    layerClientConfig: <R = never>(config: Config.Wrap<PgSingleConfig<R>>, names: Engine['Service']['names'] = Engine.names.snake) => Engine.provideConfig(PgClient.PgClient, config, (settings) => PgClient.makeClient({ ...settings, ...pgClientConfig(names) }), dialect(names)),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Pg };
