import { PgClient, PgTypes } from '@effect/sql-pg';
import { type Config, DateTime, Function, Option, Result } from 'effect';
import { Engine } from '#/engine';
import { postgresDialect } from '#/postgres';

// --- [TYPES] ---------------------------------------------------------------------------

type PgConfig<R = never> = Omit<PgClient.PgPoolConfig<R>, 'types' | 'transformJson' | keyof Engine['Service']['names']>;
type PgSingleConfig<R = never> = Omit<Parameters<typeof PgClient.makeClient<R>>[0], 'types' | 'transformJson' | keyof Engine['Service']['names']>;

// --- [CONSTANTS] -----------------------------------------------------------------------

const pgEpochMs = Date.UTC(2000, 0, 1);
const jsonbWireVersion = 1;
const safeHighLimit = 2_097_152;
const scratchView8 = new DataView(new ArrayBuffer(8));

// --- [OPERATIONS] ----------------------------------------------------------------------

const readInt32 = (bytes: Uint8Array, offset: number) => ((bytes[offset] ?? 0) << 24) | ((bytes[offset + 1] ?? 0) << 16) | ((bytes[offset + 2] ?? 0) << 8) | (bytes[offset + 3] ?? 0);
const readInt64 = (name: string, bytes: Uint8Array, offset: number, size: number): Result.Result<number | bigint, PgTypes.CodecError> => {
    if (size !== 8 || offset < 0 || offset + 8 > bytes.byteLength) {
        return Result.fail(new PgTypes.CodecError({ message: `${name} expects 8 bytes, received ${size}` }));
    }
    const high = readInt32(bytes, offset);
    const low = readInt32(bytes, offset + 4) >>> 0;
    if ((high > -safeHighLimit && high < safeHighLimit) || (high === -safeHighLimit && low >= 1)) {
        return Result.succeed(high * 4_294_967_296 + low);
    }
    scratchView8.setInt32(0, high);
    scratchView8.setInt32(4, low);
    return Result.succeed(scratchView8.getBigInt64(0, false));
};
const readTimestamptz = (bytes: Uint8Array, offset: number, size: number) =>
    Result.flatMap(readInt64('timestamptz', bytes, offset, size), (micros) => {
        const millis = (typeof micros === 'number' ? Math.trunc(micros / 1000) : Number(micros / 1000n)) + pgEpochMs;
        return Option.match(DateTime.make(millis), {
            onNone: () => Result.fail(new PgTypes.CodecError({ message: `Unsupported timestamptz value: ${micros}` })),
            onSome: Function.flow(DateTime.formatIso, Result.succeed),
        });
    });
const buildRegistry = () => {
    const { OID, ParameterTypeId, decode, encode, writeParameter } = PgTypes;
    const registry = PgTypes.makeRegistry();
    const register = <A>(oid: number, read: NonNullable<PgTypes.Codec<A>['read']>) =>
        registry.register(oid, {
            read,
            decode: (bytes) => read(bytes, 0, bytes.byteLength),
            encode: (value) => encode(value, oid),
            write: (sink, value) => writeParameter(sink, { [ParameterTypeId]: ParameterTypeId, oid, value }),
        });
    register(OID.int8, (bytes, offset, size) => readInt64('int8', bytes, offset, size));
    register(OID.timestamptz, readTimestamptz);
    register(OID.jsonb, (bytes, offset, size) => (size > 1 && offset >= 0 && offset + size <= bytes.byteLength && bytes[offset] === jsonbWireVersion ? decode(bytes.subarray(offset + 1, offset + size), OID.text, 1) : Result.fail(new PgTypes.CodecError({ message: 'Invalid jsonb wire format' }))));
    register(OID.bool, (bytes, offset, size) => {
        const byte = size === 1 && offset >= 0 && offset < bytes.byteLength ? bytes[offset] : undefined;
        return byte === 0 || byte === 1 ? Result.succeed(byte) : Result.fail(new PgTypes.CodecError({ message: `Invalid bool wire value of size ${size}` }));
    });
    return registry;
};
const pgClientConfig = (names: Engine['Service']['names']) => ({ ...names, transformJson: false, types: buildRegistry() });

// --- [COMPOSITION] ---------------------------------------------------------------------

const Pg = {
    layer: <R = never>(config: PgConfig<R>, names: Engine['Service']['names'] = Engine.names.snake) => Engine.provide(PgClient.PgClient, PgClient.make({ ...config, ...pgClientConfig(names) }), postgresDialect(names)),
    layerConfig: <R = never>(config: Config.Wrap<PgConfig<R>>, names: Engine['Service']['names'] = Engine.names.snake) => Engine.provideConfig(PgClient.PgClient, config, (settings) => PgClient.make({ ...settings, ...pgClientConfig(names) }), postgresDialect(names)),
    layerClient: <R = never>(config: PgSingleConfig<R>, names: Engine['Service']['names'] = Engine.names.snake) => Engine.provide(PgClient.PgClient, PgClient.makeClient({ ...config, ...pgClientConfig(names) }), postgresDialect(names, { singleConnection: true })),
    layerClientConfig: <R = never>(config: Config.Wrap<PgSingleConfig<R>>, names: Engine['Service']['names'] = Engine.names.snake) =>
        Engine.provideConfig(PgClient.PgClient, config, (settings) => PgClient.makeClient({ ...settings, ...pgClientConfig(names) }), postgresDialect(names, { singleConnection: true })),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Pg };
