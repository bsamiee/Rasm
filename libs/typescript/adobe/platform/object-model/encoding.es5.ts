import type { Schema } from 'effect';

// --- [OPERATIONS] ----------------------------------------------------------------------

const attempt = <A>(run: () => A, fallback: A): A => {
    try {
        return run();
    } catch {
        return fallback;
    }
};
const encode = (value: unknown, host: { readonly describe?: (value: object) => Schema.Json | undefined; readonly replace?: (value: object) => unknown } = {}): Schema.Json | undefined => {
    const walk = (current: unknown, seen: readonly object[], key: string): Schema.Json | undefined => {
        if (current === null || typeof current === 'string' || typeof current === 'boolean') {
            return current;
        }
        if (typeof current === 'number') {
            return isFinite(current) ? current : null;
        }
        if (typeof current !== 'object' && typeof current !== 'function') {
            return current === undefined ? undefined : String(current);
        }
        if (seen.some((ancestor) => ancestor === current)) {
            throw new TypeError('Converting circular structure to JSON');
        }
        const next = seen.concat([current]);
        const described = host.describe?.(current);
        if (described !== undefined) {
            return described;
        }
        const replaced = host.replace === undefined ? current : host.replace(current);
        const serializer: unknown = replaced === current ? attempt(() => (current as Readonly<Record<string, unknown>>)['toJSON'], undefined) : undefined;
        const transformed: unknown = typeof serializer === 'function' ? serializer.call(current, key) : replaced;
        if (transformed !== current) {
            return walk(transformed, next, key);
        }
        const list = attempt((): readonly unknown[] | undefined => (Array.isArray(current) ? current : undefined), undefined);
        if (list !== undefined) {
            return Array.prototype.join
                .call({ length: list.length + 1 }, ' ')
                .split('')
                .map((_hole, index) => walk(list[index], next, String(index)) ?? null);
        }
        const tag = attempt(() => Object.prototype.toString.call(current), '[object]');
        const keys = attempt(() => {
            const prototype: unknown = tag === '[object Object]' ? Object.getPrototypeOf(current) : false;
            return (prototype ?? Object.prototype) === Object.prototype || (typeof prototype === 'object' && Object.getPrototypeOf(prototype) === null) ? Object.keys(current) : undefined;
        }, undefined);
        return keys === undefined
            ? attempt(() => String(current), tag)
            : keys.reduce<Record<string, Schema.Json>>((record, property) => {
                  const field = walk(
                      attempt(() => (current as Readonly<Record<string, unknown>>)[property], undefined),
                      next,
                      property,
                  );
                  return field === undefined ? record : Object.defineProperty(record, property, { value: field, enumerable: true, writable: true, configurable: true });
              }, {});
    };
    return walk(value, [], '');
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { encode };
