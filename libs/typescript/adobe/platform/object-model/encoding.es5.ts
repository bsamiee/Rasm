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
const walk = (value: unknown, host: Host, seen: readonly object[]): Schema.Json | undefined => {
    if (value === null || typeof value === 'string' || typeof value === 'boolean') {
        return value;
    }
    if (typeof value === 'number') {
        return isFinite(value) ? value : null;
    }
    if (typeof value === 'bigint' || typeof value === 'symbol') {
        return String(value);
    }
    if (typeof value !== 'object' && typeof value !== 'function') {
        return undefined;
    }
    for (const ancestor of seen) {
        if (ancestor === value) {
            throw new TypeError('Converting circular structure to JSON');
        }
    }
    const next = seen.concat([value]);
    if (Array.isArray(value)) {
        const encoded: Schema.Json[] = [];
        for (const item of value) {
            encoded.push(walk(item, host, next) ?? null);
        }
        return encoded;
    }
    const described = host.describe?.(value);
    if (described !== undefined) {
        return described;
    }
    const replaced = host.replace === undefined ? value : host.replace(value);
    if (replaced !== value) {
        return walk(replaced, host, next);
    }
    const serializer = read(value, 'toJSON');
    const serialized: unknown = typeof serializer === 'function' ? serializer.call(value, '') : value;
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
