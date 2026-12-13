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
        const object = typeof current === 'function' || (typeof current === 'object' && current !== null) ? current : undefined;
        const described = object === undefined ? undefined : host.describe?.(object);
        const source = described === undefined ? object : undefined;
        const replaced = source === undefined || host.replace === undefined ? current : host.replace(source);
        const serializer: unknown = source === undefined || replaced !== source ? undefined : attempt(() => (source as Readonly<Record<string, unknown>>)['toJSON'], undefined);
        const resolved: unknown = typeof serializer === 'function' ? serializer.call(source, key) : replaced;
        const raw = resolved === source ? source : undefined;
        const list = raw === undefined ? undefined : attempt((): readonly unknown[] | undefined => (Array.isArray(raw) ? raw : undefined), undefined);
        const tag = raw === undefined || list !== undefined ? '[object]' : attempt(() => Object.prototype.toString.call(raw), '[object]');
        const keys =
            raw === undefined || tag !== '[object Object]'
                ? undefined
                : attempt(() => {
                      const prototype: unknown = Object.getPrototypeOf(raw);
                      return (prototype ?? Object.prototype) === Object.prototype || (typeof prototype === 'object' && Object.getPrototypeOf(prototype) === null) ? Object.keys(raw) : undefined;
                  }, undefined);
        const next = source === undefined ? seen : seen.concat([source]);
        return described === undefined
            ? typeof current === 'number'
                ? isFinite(current)
                    ? current
                    : null
                : resolved === current
                  ? current === null || current === undefined || typeof current === 'string' || typeof current === 'boolean'
                      ? current
                      : list === undefined
                        ? keys === undefined
                            ? attempt(() => String(current), tag)
                            : keys.reduce<Record<string, Schema.Json>>((record, property) => {
                                  const field = walk(
                                      attempt(() => (raw as Readonly<Record<string, unknown>>)[property], undefined),
                                      next,
                                      property,
                                  );
                                  return field === undefined ? record : Object.defineProperty(record, property, { value: field, enumerable: true, writable: true, configurable: true });
                              }, {})
                        : Array.prototype.join
                              .call({ length: list.length + 1 }, ' ')
                              .split('')
                              .map((_hole, index) => walk(list[index], next, String(index)) ?? null)
                  : walk(resolved, next, key)
            : described;
    };
    return walk(value, [], '');
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { encode };
