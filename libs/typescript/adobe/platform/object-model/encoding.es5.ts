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
const walk = (value: unknown, host: Host, seen: readonly object[], key: string): Schema.Json | undefined => {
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
    if (seen.some((ancestor) => ancestor === value)) {
        throw new TypeError('Converting circular structure to JSON');
    }
    const next = seen.concat([value]);
    const described = host.describe?.(value);
    if (described !== undefined) {
        return described;
    }
    const replaced = host.replace === undefined ? value : host.replace(value);
    const serializer = replaced === value ? read(value, 'toJSON') : undefined;
    const transformed: unknown = typeof serializer === 'function' ? serializer.call(value, key) : replaced;
    if (transformed !== value) {
        return walk(transformed, host, next, key);
    }
    let tag = '[object]';
    let list: readonly unknown[] | null = null;
    let keys: readonly string[] | null = null;
    try {
        if (Array.isArray(value)) {
            list = value;
        } else {
            tag = Object.prototype.toString.call(value);
            const prototype: unknown = tag === '[object Object]' ? Object.getPrototypeOf(value) : false;
            keys = (prototype ?? Object.prototype) === Object.prototype || (typeof prototype === 'object' && Object.getPrototypeOf(prototype) === null) ? Object.keys(value) : null;
        }
    } catch {
        keys = null;
    }
    if (list !== null) {
        const elements: Schema.Json[] = [];
        for (let index = 0; index < list.length; index += 1) {
            elements.push(walk(list[index], host, next, String(index)) ?? null);
        }
        return elements;
    }
    if (keys !== null) {
        return keys.reduce<Record<string, Schema.Json>>((record, property) => {
            const field = walk(read(value, property), host, next, property);
            return field === undefined ? record : Object.defineProperty(record, property, { value: field, enumerable: true, writable: true, configurable: true });
        }, {});
    }
    try {
        return String(value);
    } catch {
        return tag;
    }
};
const encode = (value: unknown, host: Host = {}): Schema.Json | undefined => walk(value, host, [], '');

// --- [EXPORTS] -------------------------------------------------------------------------

export { encode };
