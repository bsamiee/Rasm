import type { Schema } from 'effect';
import { isRecord } from '#/is-record.es5';

// --- [OPERATIONS] ----------------------------------------------------------------------

const attempt = <A>(run: () => A): A | undefined => {
    try {
        return run();
    } catch {
        return undefined;
    }
};

const read = (object: object, key: string): unknown => attempt(() => (object as Readonly<Record<string, unknown>>)[key]);
const isObject = (value: unknown): value is object => typeof value === 'function' || (typeof value === 'object' && value !== null);
const isScalar = (value: unknown): value is string | number | boolean | null | undefined => value === null || value === undefined || typeof value === 'string' || typeof value === 'boolean' || (typeof value === 'number' && isFinite(value));

const encode = (value: unknown, { describe, replace }: { readonly describe?: (value: object) => Schema.Json | undefined; readonly replace?: (value: object) => unknown } = {}): Schema.Json | undefined => {
    const walk = (current: unknown, ancestors: readonly object[], key: string): Schema.Json | undefined => (isObject(current) ? walkObject(current, ancestors, key) : isScalar(current) ? current : typeof current === 'number' ? null : String(current));
    const walkObject = (object: object, ancestors: readonly object[], key: string): Schema.Json | undefined => {
        if (ancestors.some((each) => each === object)) {
            throw new TypeError('Converting circular structure to JSON');
        }
        const description = describe?.(object);
        return description === undefined ? walkReplaced(object, ancestors.concat([object]), key) : description;
    };
    const walkReplaced = (object: object, path: readonly object[], key: string): Schema.Json | undefined => {
        const replaced = replace === undefined ? object : replace(object);
        const serializer = replaced === object ? read(object, 'toJSON') : undefined;
        const resolved: unknown = typeof serializer === 'function' ? serializer.call(object, key) : replaced;
        return resolved === object ? walkFields(object, path) : walk(resolved, path, key);
    };
    const walkFields = (object: object, path: readonly object[]): Schema.Json => {
        const list = attempt((): readonly unknown[] | undefined => (Array.isArray(object) ? object : undefined));
        const places = list === undefined ? undefined : Array.prototype.join.call({ length: list.length + 1 }, ' ').split('');
        const keys = list === undefined && isRecord(object) ? attempt(() => Object.keys(object)) : undefined;
        const fields = keys?.reduce<Record<string, Schema.Json>>((record, key) => {
            const field = walk(read(object, key), path, key);
            return field === undefined ? record : Object.defineProperty(record, key, { value: field, enumerable: true, writable: true, configurable: true });
        }, {});
        return places?.map((_, index) => walk(list?.[index], path, String(index)) ?? null) ?? fields ?? attempt(() => String(object)) ?? attempt(() => Object.prototype.toString.call(object)) ?? '[object]';
    };
    return walk(value, [], '');
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { encode };
