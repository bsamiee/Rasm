import { encode } from '@rasm/object-model/encode.es5';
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

const recover = <A, B>(run: () => A, onError: (error: unknown) => B): A | B => {
    try {
        return run();
    } catch (error) {
        return onError(error);
    }
};
const isObject = (value: unknown): value is Readonly<Record<string, unknown>> => (typeof value === 'object' || typeof value === 'function') && value !== null;
const isArray = (value: unknown): value is readonly unknown[] =>
    recover(
        () => Array.isArray(value),
        () => false,
    );
const isSafeInt = (value: unknown): value is number => typeof value === 'number' && isFinite(value) && Math.floor(value) === value && Math.abs(value) <= 9_007_199_254_740_991;
const tagOf = (value: unknown): string =>
    recover(
        () => Object.prototype.toString.call(value),
        () => '[object]',
    );
const textOf = (value: unknown): string =>
    recover(
        () => String(value),
        () => tagOf(value),
    );
const read = (value: unknown, key: string): unknown =>
    isObject(value)
        ? recover(
              () => value[key],
              () => undefined,
          )
        : undefined;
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
const writable = (owner: unknown, key: string): boolean => {
    const descriptor = isObject(owner) ? Object.getOwnPropertyDescriptor(owner, key) : undefined;
    const next: unknown = isObject(owner) && descriptor === undefined ? Object.getPrototypeOf(owner) : owner;
    return descriptor === undefined ? next === owner || writable(next, key) : descriptor.set !== undefined || descriptor.writable === true;
};
const store = ({ target, key, value, path }: Pick<Write, 'target' | 'key' | 'value' | 'path'>): readonly string[] => {
    const settable =
        key !== '__proto__' &&
        recover(
            () => writable(target, key),
            () => true,
        );
    try {
        (settable ? [value] : []).forEach((written) => {
            (target as Record<string, unknown>)[key] = written;
        });
        return settable ? [] : [`${path}: ${key === '__proto__' ? 'forbidden property' : 'property is read-only'}`];
    } catch (error) {
        return [`${path}: ${textOf(read(error, 'message') ?? error)}`];
    }
};
const collect = (target: object, values: Readonly<Record<string, unknown>>, prefix: string): readonly Write[] =>
    Object.keys(values)
        .filter((key) => values[key] !== undefined)
        .reduce<readonly Write[]>((all, key) => {
            const value = values[key];
            const path = `${prefix}${key}`;
            const prior: Write['prior'] = recover(
                () => ({ readable: true, value: (target as Readonly<Record<string, unknown>>)[key] }) as const,
                () => ({ readable: false }) as const,
            );
            const plain =
                isObject(value) &&
                recover(
                    () => {
                        const prototype: unknown = Object.prototype.toString.call(value) === '[object Object]' ? Object.getPrototypeOf(value) : false;
                        return (prototype ?? Object.prototype) === Object.prototype || (typeof prototype === 'object' && Object.getPrototypeOf(prototype) === null);
                    },
                    () => false,
                );
            return key !== '__proto__' && key !== 'constructor' && key !== 'prototype' && prior.readable && typeof prior.value === 'object' && prior.value !== null && !isArray(prior.value) && plain ? all.concat(collect(prior.value, value, `${path}.`)) : all.concat([{ target, key, value, path, prior }]);
        }, []);
const ExtendScriptHost = {
    reply: (answer: () => unknown, encoder: Parameters<typeof encode>[1] = {}): string => {
        try {
            const value = encode(answer(), encoder);
            return stringify(value === undefined ? { _tag: 'Value' } : { _tag: 'Value', value });
        } catch (error) {
            const tag = read(error, '_tag');
            const message = read(error, 'message');
            const reason = read(error, 'reason');
            const kind = read(reason, '_tag');
            const subject = read(error, 'subject');
            const listed = read(error, 'candidates');
            const query = read(error, 'query');
            const candidates = isArray(listed) ? listed.filter((candidate): candidate is string => typeof candidate === 'string') : [];
            const searched = tag === 'SearchError' && (reason === undefined || kind === 'Missing' || kind === 'Ambiguous') && typeof subject === 'string' && isArray(listed) && candidates.length === listed.length && (query === undefined || typeof query === 'string');
            const number = read(error, 'number');
            const line = read(error, 'line');
            const at = isSafeInt(line) ? line : read(error, 'lineNumber');
            return stringify(
                tag === 'IllegalArgument' && typeof message === 'string'
                    ? { _tag: 'IllegalArgument', message }
                    : searched
                      ? encode({ _tag: 'SearchError', reason: { _tag: kind === 'Ambiguous' ? 'Ambiguous' : 'Missing' }, subject, query, candidates })
                      : encode({ _tag: 'Thrown', message: textOf(message ?? error), number: typeof number === 'number' && isFinite(number) ? number : undefined, line: isSafeInt(at) ? at : undefined }),
            );
        }
    },
    preserve: <A>(target: object, values: Readonly<Record<string, unknown>>, body: () => A): A => {
        const applied = collect(target, values, '').map((write) => ({ write, refused: store(write) }));
        const restore = () => applied.reduceRight<readonly string[]>((all, { write, refused }) => (refused.length > 0 || !write.prior.readable ? all : all.concat(store({ target: write.target, key: write.key, value: write.prior.value, path: write.path }))), []);
        const refused = applied.reduce<readonly string[]>((all, step) => all.concat(step.refused), []);
        if (refused.length > 0) {
            throw { _tag: 'IllegalArgument', message: `${tagOf(target)} refused ${refused.concat(restore()).join(', ')}` };
        }
        const result = recover(body, (error) => {
            restore();
            throw error;
        });
        const failed = restore();
        if (failed.length > 0) {
            throw new Error(`${tagOf(target)} refused ${failed.join(', ')}`);
        }
        return result;
    },
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { ExtendScriptHost };
