import { encode } from '@rasm/object-model/encoding';
import type { Schema } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

interface Write {
    readonly target: object;
    readonly key: string;
    readonly value: unknown;
    readonly path: string;
    readonly prior: { readonly readable: false } | { readonly readable: true; readonly value: unknown };
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const safe = <A>(run: () => A, fallback: A): A => {
    try {
        return run();
    } catch {
        return fallback;
    }
};
const isObject = (value: unknown): value is Readonly<Record<string, unknown>> => (typeof value === 'object' || typeof value === 'function') && value !== null;
const isArray = (value: unknown): value is readonly unknown[] => safe(() => Array.isArray(value), false);
const isSafeInt = (value: unknown): value is number => typeof value === 'number' && isFinite(value) && Math.floor(value) === value && Math.abs(value) <= 9_007_199_254_740_991;
const tagOf = (value: unknown): string => safe(() => Object.prototype.toString.call(value), '[object]');
const textOf = (value: unknown): string => {
    try {
        return String(value);
    } catch {
        return tagOf(value);
    }
};
const read = (value: unknown, key: string): unknown => (isObject(value) ? safe(() => value[key], undefined) : undefined);
const quote = (text: string) => `"${text.replace(/[^ !#-[\]-~]/g, (character) => `\\u${(character.charCodeAt(0) + 0x1_00_00).toString(16).slice(1)}`)}"`;
const stringify = (value: Schema.Json | undefined): string =>
    isArray(value)
        ? `[${value.map(stringify).join(',')}]`
        : typeof value === 'object' && value !== null
          ? `{${Object.keys(value)
                .filter((key) => value[key] !== undefined)
                .map((key) => `${quote(key)}:${stringify(value[key])}`)
                .join(',')}}`
          : typeof value === 'string'
            ? quote(value)
            : typeof value === 'number'
              ? isFinite(value)
                  ? String(value)
                  : 'null'
              : value === undefined
                ? 'null'
                : String(value);
const readStringList = (listed: readonly unknown[]): string[] | undefined => {
    const result: string[] = [];
    for (let index = 0; index < listed.length; index += 1) {
        const candidate = read(listed, String(index));
        if (typeof candidate !== 'string') {
            return undefined;
        }
        result.push(candidate);
    }
    return result;
};
const toFailure = (error: unknown): Schema.Json => {
    const tag = read(error, '_tag');
    const message = read(error, 'message');
    if (tag === 'IllegalArgument' && typeof message === 'string') {
        return { _tag: 'IllegalArgument', message };
    }
    if (tag === 'Unmatched') {
        const subject = read(error, 'subject');
        const listed = read(error, 'candidates');
        const query = read(error, 'query');
        if (typeof subject === 'string' && isArray(listed) && (query === undefined || typeof query === 'string')) {
            const candidates = readStringList(listed);
            if (candidates !== undefined) {
                return query === undefined ? { _tag: 'Unmatched', subject, candidates } : { _tag: 'Unmatched', subject, query, candidates };
            }
        }
    }
    const number = read(error, 'number');
    const line = read(error, 'line');
    const at = isSafeInt(line) ? line : read(error, 'lineNumber');
    const thrown: Record<string, Schema.Json> = { _tag: 'Thrown', message: textOf(message ?? error) };
    if (typeof number === 'number' && isFinite(number)) {
        thrown['number'] = number;
    }
    if (isSafeInt(at)) {
        thrown['line'] = at;
    }
    return thrown;
};
const store = (target: object, key: string, value: unknown, path: string): readonly string[] => {
    if (key === '__proto__') {
        return [`${path}: forbidden property`];
    }
    const readOnly = safe(() => {
        let owner: unknown = target;
        while (isObject(owner)) {
            const descriptor = Object.getOwnPropertyDescriptor(owner, key);
            if (descriptor !== undefined) {
                return descriptor.set === undefined && descriptor.writable !== true;
            }
            const next: unknown = Object.getPrototypeOf(owner);
            owner = next === owner ? null : next;
        }
        return false;
    }, false);
    if (readOnly) {
        return [`${path}: property is read-only`];
    }
    try {
        (target as Record<string, unknown>)[key] = value;
        return [];
    } catch (error) {
        return [`${path}: ${textOf(read(error, 'message') ?? error)}`];
    }
};
const collect = (target: object, values: Readonly<Record<string, unknown>>, prefix: string): readonly Write[] =>
    Object.keys(values).reduce<readonly Write[]>((all, key) => {
        const value = values[key];
        if (value === undefined) {
            return all;
        }
        const path = `${prefix}${key}`;
        if (key === '__proto__') {
            return all.concat([{ target, key, value, path, prior: { readable: false } }]);
        }
        const prior = safe<Write['prior']>(() => ({ readable: true, value: (target as Readonly<Record<string, unknown>>)[key] }), { readable: false });
        const plain =
            isObject(value) &&
            safe(() => {
                const prototype: unknown = Object.prototype.toString.call(value) === '[object Object]' ? Object.getPrototypeOf(value) : false;
                return (prototype ?? Object.prototype) === Object.prototype || (typeof prototype === 'object' && Object.getPrototypeOf(prototype) === null);
            }, false);
        return key !== 'constructor' && key !== 'prototype' && prior.readable && typeof prior.value === 'object' && prior.value !== null && !isArray(prior.value) && plain ? all.concat(collect(prior.value, value, `${path}.`)) : all.concat([{ target, key, value, path, prior }]);
    }, []);
const ExtendScriptHost = {
    reply: (answer: () => unknown, encoder: Parameters<typeof encode>[1] = {}): string => {
        try {
            const value = encode(answer(), encoder);
            return stringify(value === undefined ? { _tag: 'Value' } : { _tag: 'Value', value });
        } catch (error) {
            return stringify(toFailure(error));
        }
    },
    preserve: <A>(target: object, values: Readonly<Record<string, unknown>>, body: () => A): A => {
        const applied = collect(target, values, '').map((write) => ({ write, refused: store(write.target, write.key, write.value, write.path) }));
        const restore = () => applied.reduceRight<readonly string[]>((all, { write, refused }) => (refused.length > 0 || !write.prior.readable ? all : all.concat(store(write.target, write.key, write.prior.value, write.path))), []);
        const refused = applied.reduce<readonly string[]>((all, step) => all.concat(step.refused), []);
        if (refused.length > 0) {
            throw { _tag: 'IllegalArgument', message: `${tagOf(target)} refused ${refused.concat(restore()).join(', ')}` };
        }
        let restored = false;
        try {
            const result = body();
            const failed = restore();
            restored = true;
            if (failed.length > 0) {
                throw new Error(`${tagOf(target)} refused ${failed.join(', ')}`);
            }
            return result;
        } catch (error) {
            if (!restored) {
                restore();
            }
            throw error;
        }
    },
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { ExtendScriptHost };
