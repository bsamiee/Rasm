import { encode } from '@rasm/object-model/encoding.es5';

// --- [OPERATIONS] ----------------------------------------------------------------------

const isObject = (value: unknown): value is Readonly<Record<string, unknown>> => (typeof value === 'object' || typeof value === 'function') && value !== null;
const isPlain = (value: unknown): value is Readonly<Record<string, unknown>> => isObject(value) && Object.prototype.toString.call(value) === '[object Object]' && (Object.getPrototypeOf(value) ?? Object.prototype) === Object.prototype;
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
const stringify = (tree: unknown): string =>
    Array.isArray(tree)
        ? `[${tree.map(stringify).join(',')}]`
        : typeof tree === 'object' && tree !== null
          ? `{${Object.keys(tree)
                .map((key) => `${quote(key)}:${stringify((tree as Readonly<Record<string, unknown>>)[key])}`)
                .join(',')}}`
          : typeof tree === 'string'
            ? quote(tree)
            : String(tree);
const reply = (answer: () => unknown, encoder: Parameters<typeof encode>[1] = {}): string => {
    try {
        return stringify(encode({ _tag: 'Value', value: answer() }, encoder));
    } catch (error) {
        const tag = read(error, '_tag');
        const number = read(error, 'number');
        const line = read(error, 'line') ?? read(error, 'lineNumber');
        return stringify(encode(tag === 'Unmatched' || tag === 'IllegalArgument' ? error : { _tag: 'Thrown', message: String(read(error, 'message') ?? error), number: typeof number === 'number' ? number : undefined, line: typeof line === 'number' ? line : undefined }, encoder));
    }
};
const store = (target: object, key: string, value: unknown, path: string): readonly string[] => {
    try {
        (target as Record<string, unknown>)[key] = value;
        return [];
    } catch (error) {
        return [`${path}: ${String(read(error, 'message') ?? error)}`];
    }
};
const replace = (target: object, values: Readonly<Record<string, unknown>>, prefix: string): { readonly refused: readonly string[]; readonly restore: () => readonly string[] } => {
    const named = Object.keys(values).filter((key) => values[key] !== undefined);
    const priors = named.map((key) => read(target, key));
    const replaced = named.map((key, index) => {
        const value = values[key];
        const prior = priors[index];
        const path = `${prefix}${key}`;
        if (isPlain(value) && isObject(prior)) {
            return replace(prior, value, `${path}.`);
        }
        const refused = store(target, key, value, path);
        return { refused, restore: () => (refused.length > 0 || prior === undefined ? [] : store(target, key, prior, path)) };
    });
    return { refused: replaced.reduce<readonly string[]>((all, each) => all.concat(each.refused), []), restore: () => replaced.reduce<readonly string[]>((all, each) => all.concat(each.restore()), []) };
};
const refuse = (target: object, refused: readonly string[]): void => {
    if (refused.length > 0) {
        throw { _tag: 'IllegalArgument', message: `${Object.prototype.toString.call(target)} refused ${refused.join(', ')}` };
    }
};
const preserve = <A>(target: object, values: Readonly<Record<string, unknown>>, body: () => A): A => {
    const replaced = replace(target, values, '');
    refuse(target, replaced.refused.length === 0 ? [] : replaced.refused.concat(replaced.restore()));
    try {
        return body();
    } finally {
        refuse(target, replaced.restore());
    }
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { preserve, reply };
