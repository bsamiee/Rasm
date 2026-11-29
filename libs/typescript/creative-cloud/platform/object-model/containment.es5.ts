import type { Unmatched } from '@rasm/search/unmatched';
import type { Schema } from 'effect';
import { attempt, isRecord, read } from '#/encoding.es5';
import { format, type Specifier, type Step } from '#/specifier.es5';

// --- [TYPES] ---------------------------------------------------------------------------

interface Elements {
    items(owner: object): { readonly length: number } | null | undefined;
    find(owner: object, key: string, value: number | string): unknown;
    readonly key?: Pick<Schema.Struct<Schema.Struct.Fields>, 'fields'>;
    readonly base?: number;
}
type Kind = { is?(value: object): boolean; owner?(value: object): unknown } & (Elements | { property(owner: object): unknown });
type Keys<F, T> = { readonly [K in keyof F]: K extends keyof T ? (F[K] extends Schema.Top ? (T[K] extends F[K]['Type'] | undefined ? F[K] : never) : never) : never };
interface Containment {
    readonly root: object;
    readonly kinds: Readonly<Record<string, Kind>>;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const classOf = (value: object): string => {
    const named = attempt(({ typename, constructor }: { readonly typename?: unknown; readonly constructor?: unknown }) => (typeof typename === 'string' ? typename : read(constructor, 'name')), value);
    return typeof named === 'string' ? named : '';
};
const elements = (container: unknown, row: Pick<Elements, 'items' | 'base'> | undefined) => {
    const collection = row !== undefined && isRecord(container) ? attempt(row.items, container) : undefined;
    const length = Number(read(collection, 'length') ?? 0);
    return { length, item: (index: number) => (index >= 0 && index < length ? read(collection, String(index + (row?.base ?? 0))) : undefined) };
};
const items = (container: unknown, row: Pick<Elements, 'items' | 'base'>): unknown[] => {
    const [{ length, item }, listed] = [elements(container, row), [] as unknown[]];
    for (let at = 0; at < length; at += 1) {
        listed.push(item(at));
    }
    return listed;
};
const findByKey = (container: unknown, row: Pick<Elements, 'items' | 'base'> & { readonly nested?: boolean }, key: string, value: number | string): unknown => {
    const { length, item } = elements(container, row);
    for (let at = 0; at < length; at += 1) {
        const each = item(at);
        const found = String(read(each, key)) === String(value) ? each : row.nested === true ? findByKey(each, row, key, value) : undefined;
        if (found !== undefined) {
            return found;
        }
    }
    return undefined;
};
const resolve = ({ root, kinds }: Containment, path: Specifier): unknown => {
    let [at, missed]: [object, { readonly subject: string; readonly candidates: readonly string[] } | undefined] = [root, path.end === undefined ? undefined : { subject: 'range', candidates: [] }];
    for (const { kind, selector } of missed === undefined ? path.steps : []) {
        const row = kinds[kind];
        const listed = row !== undefined && 'items' in row ? row : undefined;
        const { length, item } = elements(at, selector?._tag === 'Index' ? listed : undefined);
        const found = selector === undefined ? attempt(row !== undefined && 'property' in row ? row.property : (owner: object) => read(owner, kind.replace(/^@/, '')), at) : selector._tag === 'Key' ? listed?.find(at, selector.key, selector.value) : item(selector.index < 0 ? length + selector.index : selector.index);
        if (!isRecord(found)) {
            missed = { subject: length > 0 ? `${kind} among indexes 0 to ${length - 1}` : kind, candidates: row === undefined ? Object.keys(kinds) : selector?._tag === 'Key' && listed !== undefined ? items(at, listed).map((each) => String(read(each, selector.key))) : [] };
            break;
        }
        at = found;
    }
    return missed === undefined ? at : ({ _tag: 'Unmatched', query: format(path), ...missed } satisfies Pick<Unmatched, '_tag' | 'subject' | 'candidates'> & { readonly query: string });
};
const identify = (row: Elements, owner: unknown, value: object): Step['selector'] => {
    for (const key of row.key === undefined ? [] : Object.keys(row.key.fields)) {
        const held = read(value, key);
        if (typeof held === 'number' || (typeof held === 'string' && held !== '') || isRecord(held)) {
            return { _tag: 'Key', key, value: typeof held === 'number' ? held : String(held) };
        }
    }
    const index = items(owner, row).indexOf(value);
    return index === -1 ? undefined : { _tag: 'Index', index };
};
const specify = (containment: Containment, value: object): Step[] | undefined => {
    if (value === containment.root) {
        return [];
    }
    const named = classOf(value);
    const own = named.charAt(0).toLowerCase() + named.slice(1);
    for (const kind in containment.kinds) {
        const row = containment.kinds[kind];
        const owner = row !== undefined && (row.is === undefined ? kind === own : row.is(value)) ? (row.owner === undefined ? containment.root : attempt(row.owner, value)) : undefined;
        const above = isRecord(owner) ? specify(containment, owner) : undefined;
        const listed = row !== undefined && 'items' in row ? row : undefined;
        const chosen = above !== undefined && listed !== undefined ? identify(listed, owner, value) : undefined;
        if (above !== undefined && (listed === undefined || chosen !== undefined)) {
            return above.concat([{ separator: '/', kind, ...(chosen === undefined ? {} : { selector: chosen }) }]);
        }
    }
    return undefined;
};
const Containment = {
    parent: ({ parent }: { readonly parent: unknown }) => parent,
    kind: <O extends object, T extends object, const F extends Keys<F, T> = Record<never, never>>(
        row: { readonly is?: (value: object) => value is T; owner?(value: NoInfer<T>): unknown } & (
            | {
                  items(owner: O): ArrayLike<T> | { readonly length: number } | null | undefined;
                  readonly key?: { readonly fields: F };
                  readonly by?: { readonly [K in keyof NoInfer<F>]?: (owner: O, value: number | string) => unknown };
                  readonly base?: number;
                  readonly nested?: boolean;
              }
            | { property(owner: O): T | null | undefined }
        ),
    ): Kind => {
        if (!('items' in row)) {
            return row;
        }
        const lookups: Readonly<Record<string, ((owner: O, value: number | string) => unknown) | undefined>> = row.by ?? {};
        return { ...row, find: (owner: O, key: string, value: number | string) => attempt((held) => (lookups[key] ?? ((each: O) => findByKey(each, row, key, value)))(held, value), owner) };
    },
};
const reference = (containment: Containment, value: object) => {
    const [steps, name] = [specify(containment, value), read(value, 'name')];
    return steps === undefined ? undefined : { type: classOf(value), specifier: format({ steps }), valid: true, ...(typeof name === 'string' ? { name } : {}) };
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Containment, type Kind, reference, resolve };
