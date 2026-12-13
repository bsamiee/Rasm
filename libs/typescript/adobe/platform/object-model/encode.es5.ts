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
        if (seen.some((ancestor) => ancestor === current)) {
            throw new TypeError('Converting circular structure to JSON');
        }
        const composite = typeof current === 'function' || (typeof current === 'object' && current !== null);
        const replaced: unknown = composite ? (host.describe?.(current) ?? (host.replace === undefined ? current : host.replace(current))) : current;
        const serializer: unknown = composite && replaced === current ? attempt(() => (current as Readonly<Record<string, unknown>>)['toJSON'], undefined) : undefined;
        const transformed: unknown = typeof serializer === 'function' ? serializer.call(current, key) : replaced;
        const list = attempt((): readonly unknown[] | undefined => (Array.isArray(current) ? current : undefined), undefined);
        const tag = attempt(() => Object.prototype.toString.call(current), '[object]');
        const keys = attempt(() => {
            const prototype: unknown = tag === '[object Object]' ? Object.getPrototypeOf(current) : false;
            return composite && ((prototype ?? Object.prototype) === Object.prototype || (typeof prototype === 'object' && Object.getPrototypeOf(prototype) === null)) ? Object.keys(current) : undefined;
        }, undefined);
        const next = seen.concat(composite ? [current] : []);
        return typeof current === 'number'
            ? isFinite(current)
                ? current
                : null
            : transformed === current
              ? current === null || current === undefined || typeof current === 'string' || typeof current === 'boolean'
                  ? current
                  : list === undefined
                    ? keys === undefined
                        ? attempt(() => String(current), tag)
                        : keys.reduce<Record<string, Schema.Json>>((record, property) => {
                              const field = walk(
                                  attempt(() => (current as Readonly<Record<string, unknown>>)[property], undefined),
                                  next,
                                  property,
                              );
                              return field === undefined ? record : Object.defineProperty(record, property, { value: field, enumerable: true, writable: true, configurable: true });
                          }, {})
                    : Array.prototype.join
                          .call({ length: list.length + 1 }, ' ')
                          .split('')
                          .map((_hole, index) => walk(list[index], next, String(index)) ?? null)
              : walk(transformed, next, key);
    };
    return walk(value, [], '');
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { encode };
