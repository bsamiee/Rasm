import { Buffer } from 'node:buffer';
import type { FunctionSignature, WrappedFunctionFromSignature } from 'node:ffi';
import { constants, endianness } from 'node:os';
import { getSystemErrorMap } from 'node:util';
import { classifyErrno } from '@rasm/process/errno';
import { Array, Context, Effect, Layer, Option, PlatformError, Predicate, Record, Result, Struct } from 'effect';
import { sdk } from '#/sdk';

// --- [TYPES] ---------------------------------------------------------------------------

type Call = Omit<Parameters<typeof PlatformError.systemError>[0], '_tag' | 'description' | 'cause'>;
interface Field {
    readonly offset: number;
    readonly type: keyof typeof READERS;
}
interface Read extends Struct.Lambda {
    (field: Field): number | bigint;
    readonly '~lambda.out': ReturnType<(typeof READERS)[Extract<this['~lambda.in'], Field>['type']]>;
}
interface Method {
    readonly selector: string;
    readonly signature: FunctionSignature;
}
interface Send extends Struct.Lambda {
    (method: Method): (receiver: bigint, ...rest: readonly unknown[]) => unknown;
    readonly '~lambda.out': WrappedFunctionFromSignature<Extract<this['~lambda.in'], Method>['signature']> extends (receiver: infer Receiver, selector: never, ...rest: infer Rest) => infer Result ? (receiver: Receiver, ...rest: Rest) => Result : never;
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const LITTLE_ENDIAN = endianness() === 'LE';
const READERS = {
    i8: (view, offset) => view.getInt8(offset),
    u8: (view, offset) => view.getUint8(offset),
    i16: (view, offset) => view.getInt16(offset, LITTLE_ENDIAN),
    u16: (view, offset) => view.getUint16(offset, LITTLE_ENDIAN),
    i32: (view, offset) => view.getInt32(offset, LITTLE_ENDIAN),
    u32: (view, offset) => view.getUint32(offset, LITTLE_ENDIAN),
    i64: (view, offset) => view.getBigInt64(offset, LITTLE_ENDIAN),
    u64: (view, offset) => view.getBigUint64(offset, LITTLE_ENDIAN),
    f32: (view, offset) => view.getFloat32(offset, LITTLE_ENDIAN),
    f64: (view, offset) => view.getFloat64(offset, LITTLE_ENDIAN),
} satisfies Record.ReadonlyRecord<string, (view: DataView, offset: number) => number | bigint>;
const DISJUNCTION = new Intl.ListFormat(undefined, { type: 'disjunction' });

// --- [SERVICES] ------------------------------------------------------------------------

class DarwinFfi extends Context.Service<DarwinFfi>()('@rasm/darwin/ffi/DarwinFfi', {
    make: Effect.gen(function* () {
        const ffi = yield* Effect.tryPromise({ try: () => import('node:ffi'), catch: (cause): PlatformError.PlatformError => PlatformError.systemError({ _tag: 'NotFound', module: DarwinFfi.key, method: 'make', pathOrDescriptor: 'node:ffi', cause }) });
        const { functions: native, lib } = yield* Effect.acquireDisposable(Effect.try({ try: () => ffi.dlopen(null, sdk.functions), catch: (cause): PlatformError.PlatformError => PlatformError.systemError({ _tag: 'Unknown', module: DarwinFfi.key, method: 'make', syscall: 'dlopen', cause }) }));
        const messenger = lib.getSymbol('objc_msgSend');
        const send = Struct.map(
            sdk.methods,
            Struct.lambda<Send>(({ selector, signature }) => {
                const message = lib.toFunction(messenger, signature);
                const named = native.sel_registerName(selector);
                return (receiver, ...rest): unknown => message(receiver, named, ...rest);
            }),
        );
        const names = new Map([
            ...Record.collect(constants.errno, (name, value) => [value, name] as const),
            ...getSystemErrorMap()
                .entries()
                .map(([negative, [name]]) => [-negative, name] as const),
        ]);
        const location = native.__error();
        const errno = () => ffi.getInt32(location);
        const refused = (call: Call, code = errno()) => {
            const name = names.get(code);
            return PlatformError.systemError({ _tag: classifyErrno(name), ...call, description: `${ffi.toString(native.strerror(code))} (${name ?? code})` });
        };
        const { kern_return_t: kernReturns } = sdk.enumerations;
        const machRefused = (call: Call, code: number) => {
            const name = Option.match(
                Record.findFirst(kernReturns, (value) => value === code),
                { onNone: () => code, onSome: ([member]) => member },
            );
            return PlatformError.systemError({ _tag: code === kernReturns.KERN_NO_ACCESS || code === kernReturns.KERN_DENIED ? 'PermissionDenied' : 'Unknown', ...call, description: `${ffi.toString(native.mach_error_string(code))} (${name})` });
        };
        return { ffi, lib, native, send, errno, refused, machRefused };
    }),
}) {
    static readonly layer = Layer.effect(this, this.make);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const decoder =
    <Fields extends Record.ReadonlyRecord<string, Field>>(fields: Fields) =>
    (record: Uint8Array) => {
        const view = new DataView(record.buffer, record.byteOffset, record.byteLength);
        return Struct.map(
            fields,
            Struct.lambda<Read>(({ offset, type }) => READERS[type](view, offset)),
        );
    };
const enumerator = <const Name extends string, Value extends number | string>(group: Record.ReadonlyRecord<Name, Value>, value: Value, call: Call): Effect.Effect<Name, PlatformError.PlatformError> =>
    Option.match(
        Record.findFirst(group, (member) => member === value),
        {
            onNone: () => PlatformError.systemError({ _tag: 'InvalidData', ...call, description: `${value} names none of ${DISJUNCTION.format(Record.keys(group))}` }),
            onSome: ([name]) => Effect.succeed(name),
        },
    );
const mask = <const Name extends string>(group: Record.ReadonlyRecord<Name, number>, members: readonly (Name | number)[]) => Array.reduce(members, 0, (bits, member) => (bits | (Predicate.isNumber(member) ? member : group[member])) >>> 0);
const flags = <const Name extends string>(group: Record.ReadonlyRecord<Name, number>, bits: number | bigint) => {
    const value = Predicate.isBigInt(bits) ? BigInt.asUintN(64, bits) : BigInt(bits < 0 ? bits >>> 0 : bits);
    const named = Array.filterMap(Record.toEntries(group), ([name, flag]) => (flag !== 0 && (value & BigInt(flag)) === BigInt(flag) ? Result.succeed(name) : Result.failVoid));
    const unnamed = Array.unfold(value & ~BigInt(mask(group, named)), (rest) => (rest === 0n ? Option.none() : Option.some([Number(rest & -rest), rest & (rest - 1n)] as const)));
    return [...named, ...unnamed];
};
const text = (record: Uint8Array, { offset, size }: { readonly offset: number; readonly size: number }) => {
    const characters = Buffer.from(record.buffer, record.byteOffset + offset, size);
    const end = characters.indexOf(0);
    return characters.toString('utf-8', 0, end === -1 ? size : end);
};
const scopedStack = Effect.acquireDisposable(Effect.sync(() => new DisposableStack()));

// --- [EXPORTS] -------------------------------------------------------------------------

export { type Call, DarwinFfi, decoder, enumerator, flags, mask, scopedStack, text };
