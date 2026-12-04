import type { Schema } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

interface Host {
    readonly describe?: (value: object) => Schema.Json | undefined;
    readonly replace?: (value: object) => unknown;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const read = (value: object, key: string): unknown => {
    try {
        return (value as Readonly<Record<string, unknown>>)[key];
    } catch {
        return undefined;
    }
};
const encodeList = (items: readonly unknown[], host: Host, seen: readonly object[]): readonly Schema.Json[] => {
    const encoded: Schema.Json[] = [];
    for (const item of items) {
        encoded.push(walk(item, host, seen) ?? null);
    }
    return encoded;
};
const walk = (value: unknown, host: Host, seen: readonly object[]): Schema.Json | undefined => {
    if ((typeof value !== 'object' && typeof value !== 'function') || value === null) {
        return typeof value === 'number' ? (isFinite(value) ? value : null) : typeof value === 'bigint' || typeof value === 'symbol' ? String(value) : typeof value === 'string' || typeof value === 'boolean' || value === null ? value : undefined;
    }
    if (seen.some((ancestor) => ancestor === value)) {
        throw new TypeError('Converting circular structure to JSON');
    }
    const next = seen.concat([value]);
    if (Array.isArray(value)) {
        return encodeList(value, host, next);
    }
    const described = host.describe?.(value);
    if (described !== undefined) {
        return described;
    }
    const replaced = host.replace === undefined ? value : host.replace(value);
    const serializer = replaced === value ? read(value, 'toJSON') : undefined;
    const serialized: unknown = typeof serializer === 'function' ? serializer.call(value, '') : replaced;
    if (serialized !== value) {
        return walk(serialized, host, next);
    }
    const tag = Object.prototype.toString.call(value);
    if (tag === '[object Object]' && (Object.getPrototypeOf(value) ?? Object.prototype) === Object.prototype) {
        return Object.keys(value).reduce<Record<string, Schema.Json>>((record, key) => {
            const field = walk(read(value, key), host, next);
            return field === undefined ? record : Object.defineProperty(record, key, { value: field, enumerable: true, writable: true, configurable: true });
        }, {});
    }
    try {
        return String(value);
    } catch {
        return tag;
    }
};
const encode = (value: unknown, host: Host = {}): Schema.Json | undefined => walk(value, host, []);

// --- [EXPORTS] -------------------------------------------------------------------------

export { encode };
