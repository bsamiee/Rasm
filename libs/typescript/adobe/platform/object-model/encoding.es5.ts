import type { Schema } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

interface Encoder {
    readonly reference?: (value: object) => { readonly type: string; readonly specifier: string; readonly valid: boolean; readonly name?: string } | undefined;
    readonly enumerator?: (value: object) => string | undefined;
    readonly collection?: (value: object) => Schema.Json | undefined;
    readonly replace?: (value: unknown) => unknown;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const isRecord = (value: unknown): value is Readonly<Record<string, unknown>> => (typeof value === 'object' || typeof value === 'function') && value !== null;
const isList = (value: unknown): value is readonly unknown[] => Array.isArray(value);
const isPlain = (value: unknown): value is Readonly<Record<string, unknown>> => isRecord(value) && Object.prototype.toString.call(value) === '[object Object]' && (Object.getPrototypeOf(value) ?? Object.prototype) === Object.prototype;
const attempt = <A, B>(get: (value: A) => B, value: A): B | undefined => {
    try {
        return get(value);
    } catch {
        return undefined;
    }
};
const read = (value: unknown, key: string): unknown => (isRecord(value) ? attempt((held) => held[key], value) : undefined);
const encode = (value: unknown, host: Encoder): unknown => {
    if (!isRecord(value)) {
        return typeof value === 'number' ? (isFinite(value) ? value : null) : typeof value === 'bigint' || typeof value === 'symbol' ? String(value) : value;
    }
    if (isList(value)) {
        const encoded: unknown[] = [];
        for (const item of value) {
            encoded.push(encode(item, host) ?? null);
        }
        return encoded;
    }
    const described = host.enumerator?.(value) ?? host.collection?.(value) ?? host.reference?.(value);
    if (described !== undefined) {
        return described;
    }
    const replaced = host.replace === undefined ? value : host.replace(value);
    const serializer = read(value, 'toJSON');
    const serialized: unknown = replaced === value && typeof serializer === 'function' ? serializer.call(value, '') : replaced;
    if (serialized !== value) {
        return serialized === undefined ? undefined : encode(serialized, host);
    }
    if (!isPlain(value)) {
        return String(value);
    }
    const record: Record<string, unknown> = {};
    for (const key in value) {
        const field = Object.prototype.hasOwnProperty.call(value, key) ? encode(read(value, key), host) : undefined;
        if (field !== undefined) {
            Object.defineProperty(record, key, { value: field, enumerable: true, writable: true, configurable: true });
        }
    }
    return record;
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { attempt, type Encoder, encode, isList, isPlain, isRecord, read };
