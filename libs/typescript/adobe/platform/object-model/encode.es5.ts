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
    const walk = (current: unknown, above: readonly object[], key: string): Schema.Json | undefined => (isObject(current) ? walkObject(current, above, key) : isScalar(current) ? current : typeof current === 'number' ? null : String(current));
    const walkObject = (object: object, above: readonly object[], key: string): Schema.Json | undefined => {
        if (above.some((each) => each === object)) {
            throw new TypeError('Converting circular structure to JSON');
        }
        const described = describe?.(object);
        return described === undefined ? walkReplaced(object, above.concat([object]), key) : described;
    };
    const walkReplaced = (object: object, held: readonly object[], key: string): Schema.Json | undefined => {
        const replaced = replace === undefined ? object : replace(object);
        const serializer = replaced === object ? read(object, 'toJSON') : undefined;
        const resolved: unknown = typeof serializer === 'function' ? serializer.call(object, key) : replaced;
        return resolved === object ? walkFields(object, held) : walk(resolved, held, key);
    };
    const walkFields = (object: object, held: readonly object[]): Schema.Json => {
        const list = attempt((): readonly unknown[] | undefined => (Array.isArray(object) ? object : undefined));
        const places = list === undefined ? undefined : Array.prototype.join.call({ length: list.length + 1 }, ' ').split('');
        const keys = list === undefined && isRecord(object) ? attempt(() => Object.keys(object)) : undefined;
        const fields = keys?.reduce<Record<string, Schema.Json>>((record, key) => {
            const field = walk(read(object, key), held, key);
            return field === undefined ? record : Object.defineProperty(record, key, { value: field, enumerable: true, writable: true, configurable: true });
        }, {});
        return places?.map((_, index) => walk(list?.[index], held, String(index)) ?? null) ?? fields ?? attempt(() => String(object)) ?? attempt(() => Object.prototype.toString.call(object)) ?? '[object]';
    };
    return walk(value, [], '');
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { encode };
