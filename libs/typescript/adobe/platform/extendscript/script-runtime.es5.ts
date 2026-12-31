import { encode } from '@rasm/object-model/encode.es5';
import { isRecord } from '@rasm/object-model/is-record.es5';
import type { Schema } from 'effect';

// --- [TYPES] ---------------------------------------------------------------------------

interface Write {
    readonly target: object;
    readonly key: string;
    readonly value: unknown;
    readonly path: string;
    readonly prior: { readonly value: unknown } | undefined;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const recover = <A, B>(run: () => A, onError: (error: unknown) => B): A | B => {
    try {
        return run();
    } catch (error) {
        return onError(error);
    }
};

const attempt = <A>(read: () => A) => recover(read, () => undefined);
const isObject = (value: unknown): value is Readonly<Record<string, unknown>> => (typeof value === 'object' || typeof value === 'function') && value !== null;
const isArray = (value: unknown): value is readonly unknown[] => attempt(() => Array.isArray(value)) ?? false;
const isSafeInt = (value: unknown): value is number => typeof value === 'number' && isFinite(value) && Math.floor(value) === value && Math.abs(value) <= 9_007_199_254_740_991;
const tagOf = (value: unknown): string => attempt(() => Object.prototype.toString.call(value)) ?? '[object]';
const textOf = (value: unknown): string => attempt(() => String(value)) ?? tagOf(value);
const read = (value: unknown, key: string): unknown => (isObject(value) ? attempt(() => value[key]) : undefined);

const quote = (text: string) => `"${text.replace(/[^ !#-[\]-~]/g, (character) => `\\u${(character.charCodeAt(0) + 0x1_00_00).toString(16).slice(1)}`)}"`;

const stringify = (value: Schema.Json | undefined): string =>
    isArray(value)
        ? `[${value.map(stringify).join(',')}]`
        : typeof value === 'object' && value !== null
          ? `{${Object.keys(value)
                .map((key) => `${quote(key)}:${stringify(value[key])}`)
                .join(',')}}`
          : typeof value === 'string'
            ? quote(value)
            : String(value);

const isWritable = (owner: unknown, key: string): boolean => {
    const descriptor = isObject(owner) ? Object.getOwnPropertyDescriptor(owner, key) : undefined;
    const next: unknown = isObject(owner) && descriptor === undefined ? Object.getPrototypeOf(owner) : owner;
    return descriptor === undefined ? next === owner || isWritable(next, key) : descriptor.set !== undefined || descriptor.writable === true;
};

const assign = ({ target, key, value, path }: Pick<Write, 'target' | 'key' | 'value' | 'path'>): readonly string[] => {
    const write = () => {
        (target as Record<string, unknown>)[key] = value;
        return [];
    };
    const forbidden = key === '__proto__';
    const writable = !forbidden && (attempt(() => isWritable(target, key)) ?? true);
    const refusal = forbidden ? 'forbidden property' : 'property is read-only';
    return writable ? recover(write, (error) => [`${path}: ${textOf(read(error, 'message') ?? error)}`]) : [`${path}: ${refusal}`];
};

const collect = (target: object, values: Readonly<Record<string, unknown>>, prefix: string): readonly Write[] =>
    Object.keys(values)
        .map((key) => ({ key, value: values[key] }))
        .filter(({ value }) => value !== undefined)
        .reduce<readonly Write[]>((all, { key, value }) => {
            const path = `${prefix}${key}`;
            const prior = attempt(() => ({ value: (target as Readonly<Record<string, unknown>>)[key] }));
            return key !== '__proto__' && key !== 'constructor' && key !== 'prototype' && prior !== undefined && typeof prior.value === 'object' && prior.value !== null && !isArray(prior.value) && isObject(value) && isRecord(value)
                ? all.concat(collect(prior.value, value, `${path}.`))
                : all.concat([{ target, key, value, path, prior }]);
        }, []);

const ScriptRuntime = {
    reply: (answer: () => unknown, encoder: Parameters<typeof encode>[1] = {}): string => {
        try {
            const value = encode(answer(), encoder);
            return stringify(value === undefined ? { _tag: 'Value' } : { _tag: 'Value', value });
        } catch (error) {
            const tag = read(error, '_tag');
            const message = read(error, 'message');
            const number = read(error, 'number');
            const line = read(error, 'line');
            const throwLine = isSafeInt(line) ? line : read(error, 'lineNumber');
            return stringify(tag === 'IllegalArgument' && typeof message === 'string' ? { _tag: 'IllegalArgument', message } : encode({ _tag: 'Thrown', message: textOf(message ?? error), number: typeof number === 'number' && isFinite(number) ? number : undefined, line: isSafeInt(throwLine) ? throwLine : undefined }));
        }
    },
    preserve: <A>(target: object, values: Readonly<Record<string, unknown>>, body: () => A): A => {
        const writes = collect(target, values, '').map((write) => ({ write, refusals: assign(write) }));
        const restore = () => writes.reduceRight<readonly string[]>((all, { write, refusals }) => (refusals.length > 0 || write.prior === undefined ? all : all.concat(assign({ target: write.target, key: write.key, value: write.prior.value, path: write.path }))), []);
        const refusals = writes.reduce<readonly string[]>((all, step) => all.concat(step.refusals), []);
        if (refusals.length > 0) {
            throw { _tag: 'IllegalArgument', message: `${tagOf(target)} refused ${refusals.concat(restore()).join(', ')}` };
        }
        const result = recover(body, (error) => {
            restore();
            throw error;
        });
        const restoreRefusals = restore();
        if (restoreRefusals.length > 0) {
            throw new Error(`${tagOf(target)} refused ${restoreRefusals.join(', ')}`);
        }
        return result;
    },
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { ScriptRuntime };
