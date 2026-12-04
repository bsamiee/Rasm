import { encode } from '@rasm/object-model/encoding.es5';
import type { Schema } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

type Probe = { readonly readable: false } | { readonly readable: true; readonly value: unknown };

interface Write {
    readonly target: object;
    readonly key: string;
    readonly value: unknown;
    readonly path: string;
    readonly prior: Probe;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const isObject = (value: unknown): value is Readonly<Record<string, unknown>> => (typeof value === 'object' || typeof value === 'function') && value !== null;
const isPlain = (value: unknown): value is Readonly<Record<string, unknown>> => isObject(value) && Object.prototype.toString.call(value) === '[object Object]' && (Object.getPrototypeOf(value) ?? Object.prototype) === Object.prototype;
const isArray = (value: Schema.Json | undefined): value is readonly Schema.Json[] => Array.isArray(value);
const textOf = (value: unknown): string => {
    try {
        return String(value);
    } catch {
        return Object.prototype.toString.call(value);
    }
};
const read = (value: unknown, key: string): unknown => {
    if (!isObject(value)) {
        return undefined;
    }
    try {
        return value[key];
    } catch {
        return undefined;
    }
};
const quote = (text: string) => `"${text.replace(/[^ !#-[\]-~]/g, (character) => `\\u${(character.charCodeAt(0) + 0x1_00_00).toString(16).slice(1)}`)}"`;
const stringify = (tree: Schema.Json | undefined): string =>
    isArray(tree)
        ? `[${tree.map(stringify).join(',')}]`
        : typeof tree === 'object' && tree !== null
          ? `{${Object.keys(tree)
                .filter((key) => tree[key] !== undefined)
                .map((key) => `${quote(key)}:${stringify(tree[key])}`)
                .join(',')}}`
          : typeof tree === 'string'
            ? quote(tree)
            : typeof tree === 'number'
              ? isFinite(tree)
                  ? String(tree)
                  : 'null'
              : tree === undefined
                ? 'null'
                : String(tree);
const toFailure = (error: unknown): Schema.Json => {
    const tag = read(error, '_tag');
    if (tag === 'IllegalArgument') {
        const message = read(error, 'message');
        if (typeof message === 'string') {
            return { _tag: 'IllegalArgument', message };
        }
    }
    if (tag === 'Unmatched') {
        const subject = read(error, 'subject');
        const candidates = read(error, 'candidates');
        const query = read(error, 'query');
        if (typeof subject === 'string' && Array.isArray(candidates) && candidates.every((item): item is string => typeof item === 'string') && (query === undefined || typeof query === 'string')) {
            return query === undefined ? { _tag: 'Unmatched', subject, candidates } : { _tag: 'Unmatched', subject, query, candidates };
        }
    }
    const number = read(error, 'number');
    const line = read(error, 'line') ?? read(error, 'lineNumber');
    const thrown: Record<string, Schema.Json> = { _tag: 'Thrown', message: textOf(read(error, 'message') ?? error) };
    if (typeof number === 'number' && isFinite(number)) {
        thrown['number'] = number;
    }
    if (typeof line === 'number' && isFinite(line) && Math.floor(line) === line && Math.abs(line) <= 9_007_199_254_740_991) {
        thrown['line'] = line;
    }
    return thrown;
};
const reply = (answer: () => unknown, encoder: Parameters<typeof encode>[1] = {}): string => {
    try {
        const value = encode(answer(), encoder);
        return stringify(value === undefined ? { _tag: 'Value' } : { _tag: 'Value', value });
    } catch (error) {
        return stringify(toFailure(error));
    }
};
const store = (target: object, key: string, value: unknown, path: string): readonly string[] => {
    const descriptor = Object.getOwnPropertyDescriptor(target, key);
    if (descriptor !== undefined && descriptor.set === undefined && descriptor.writable === false) {
        return [`${path}: property is read-only`];
    }
    try {
        (target as Record<string, unknown>)[key] = value;
        return [];
    } catch (error) {
        return [`${path}: ${textOf(read(error, 'message') ?? error)}`];
    }
};
const probe = (target: object, key: string): Probe => {
    try {
        return { readable: true, value: (target as Readonly<Record<string, unknown>>)[key] };
    } catch {
        return { readable: false };
    }
};
const collect = (target: object, values: Readonly<Record<string, unknown>>, prefix: string): readonly Write[] =>
    Object.keys(values).reduce<readonly Write[]>((all, key) => {
        const value = values[key];
        if (value === undefined) {
            return all;
        }
        const path = `${prefix}${key}`;
        const prior = probe(target, key);
        if (isPlain(value) && prior.readable && typeof prior.value === 'object' && prior.value !== null && !Array.isArray(prior.value) && key !== '__proto__' && key !== 'constructor' && key !== 'prototype') {
            return all.concat(collect(prior.value, value, `${path}.`));
        }
        return all.concat([{ target, key, value, path, prior }]);
    }, []);
const preserve = <A>(target: object, values: Readonly<Record<string, unknown>>, body: () => A): A => {
    const applied = collect(target, values, '').map((write) => ({ write, refused: store(write.target, write.key, write.value, write.path) }));
    const restore = () => applied.reduceRight<readonly string[]>((all, { write, refused }) => (refused.length > 0 || !write.prior.readable ? all : all.concat(store(write.target, write.key, write.prior.value, write.path))), []);
    const refused = applied.reduce<readonly string[]>((all, each) => all.concat(each.refused), []);
    if (refused.length > 0) {
        throw { _tag: 'IllegalArgument', message: `${Object.prototype.toString.call(target)} refused ${refused.concat(restore()).join(', ')}` };
    }
    const outcome = ((): { readonly ok: true; readonly value: A } | { readonly ok: false; readonly error: unknown } => {
        try {
            return { ok: true, value: body() };
        } catch (error) {
            return { ok: false, error };
        }
    })();
    const failed = restore();
    if (!outcome.ok) {
        throw outcome.error;
    }
    if (failed.length > 0) {
        throw new Error(`${Object.prototype.toString.call(target)} refused ${failed.join(', ')}`);
    }
    return outcome.value;
};
const ExtendScriptHost = { reply, preserve } as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { ExtendScriptHost };
