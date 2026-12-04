import { Unmatched } from '@rasm/search/unmatched';
import { Array, Effect, Function, Iterable, Option, Predicate, Record, Result, type Schema, String, Struct, UndefinedOr } from 'effect';
import { Specifier } from '#/specifier';

// --- [TYPES] ---------------------------------------------------------------------------

type Kind = { is?(value: object): boolean; owner?(value: object): unknown } & (
    | {
          items(owner: object): { readonly length: number } | null | undefined;
          find(owner: object, key: string, value: number | string): unknown;
          readonly key?: Pick<Schema.Struct<Schema.Struct.Fields>, 'fields'>;
          readonly base?: number;
      }
    | { property(owner: object): unknown }
);
type Elements = Extract<Kind, { items(owner: object): unknown }>;
type Keys<F, T> = { readonly [K in keyof F]: K extends keyof T ? (F[K] extends Schema.Top ? (T[K] extends F[K]['Type'] | undefined ? F[K] : never) : never) : never };
type Step = (typeof Specifier.fields.steps.Type)[number];

// --- [MODELS] --------------------------------------------------------------------------

class Containment<const Kinds extends Record.ReadonlyRecord<string, Kind> = Record.ReadonlyRecord<string, Kind>> {
    static readonly parent = ({ parent }: { readonly parent: unknown }) => parent;
    static readonly kind = <O extends object, T extends object, const F extends Keys<F, T> = Record<never, never>>(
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
        const lookups: Record.ReadonlyRecord<string, ((owner: O, value: number | string) => unknown) | undefined> = row.by ?? {};
        return {
            ...row,
            find: (owner: O, key: string, value: number | string) => {
                const lookup = Option.getOrUndefined(Record.get(lookups, key));
                return lookup === undefined ? findByKey(owner, row, key, value) : UndefinedOr.liftThrowable(lookup)(owner, value);
            },
        };
    };

    readonly root: object;
    readonly kinds: Kinds;

    constructor(root: object, kinds: Kinds) {
        this.root = root;
        this.kinds = kinds;
    }

    resolve(specifier: Specifier): Effect.Effect<object, Unmatched> {
        const query = Option.some(specifier.path);
        if (specifier.end !== undefined) {
            return Unmatched.of({ subject: 'range', query });
        }
        return Effect.reduce(specifier.steps, () => this.root, resolveStep(this.kinds, query));
    }

    reference(value: object): Option.Option<typeof Specifier.Reference.Type> {
        return Option.map(specify(this, value), (steps) =>
            Specifier.Reference.make({
                type: classOf(value),
                specifier: Specifier.make({ steps }).path,
                name: Option.liftPredicate(read(value, 'name'), Predicate.isString),
                valid: true,
            }),
        );
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const read = UndefinedOr.liftThrowable((value: unknown, key: string): unknown => (Predicate.isObjectKeyword(value) ? Reflect.get(value, key) : undefined));
const keyText = UndefinedOr.liftThrowable((value: unknown): string | undefined => {
    if (Predicate.isString(value)) {
        return value;
    }
    if (Predicate.isNumber(value) || Predicate.isBoolean(value) || Predicate.isBigInt(value)) {
        return `${value}`;
    }
    if (Predicate.isSymbol(value)) {
        return value.toString();
    }
    if (!Predicate.isObjectKeyword(value)) {
        return undefined;
    }
    const toText: unknown = Reflect.get(value, 'toString');
    const rendered: unknown = Predicate.isFunction(toText) ? Reflect.apply(toText, value, []) : undefined;
    return Predicate.isString(rendered) ? rendered : undefined;
});
const classOf = (value: object): string => {
    const typename = read(value, 'typename');
    if (Predicate.isString(typename)) {
        return typename;
    }
    const named = read(read(value, 'constructor'), 'name');
    return Predicate.isString(named) ? named : '';
};
const elements = (container: unknown, row: Pick<Elements, 'items' | 'base'>) => {
    const collection = Predicate.isObjectKeyword(container) ? UndefinedOr.liftThrowable(row.items)(container) : undefined;
    const count = Number(read(collection, 'length') ?? 0);
    const length = Number.isSafeInteger(count) && count > 0 ? count : 0;
    const item = (index: number) => (index >= 0 && index < length ? read(collection, `${index + (row.base ?? 0)}`) : undefined);
    return { length, item, all: () => (length > 0 ? Iterable.map(Iterable.range(0, length - 1), item) : Iterable.empty<unknown>()) };
};
const findByKey = (container: unknown, row: Pick<Elements, 'items' | 'base'> & { readonly nested?: boolean }, key: string, value: number | string, seen: ReadonlySet<object> = new Set()): unknown => {
    if (!Predicate.isObjectKeyword(container) || seen.has(container)) {
        return undefined;
    }
    const visited = row.nested === true ? new Set(seen).add(container) : seen;
    return Option.getOrUndefined(
        Iterable.findFirst(elements(container, row).all(), (each) => {
            if (keyText(read(each, key)) === `${value}`) {
                return Option.some(each);
            }
            return row.nested === true ? Option.fromUndefinedOr(findByKey(each, row, key, value, visited)) : Option.none();
        }),
    );
};
const resolveStep =
    (kinds: Record.ReadonlyRecord<string, Kind>, query: Option.Option<string>) =>
    (at: object, { kind, selector }: Step): Effect.Effect<object, Unmatched> => {
        const row = Option.getOrUndefined(Record.get(kinds, kind));
        if (selector === undefined) {
            const direct = row !== undefined && 'property' in row ? UndefinedOr.liftThrowable(row.property)(at) : read(at, kind.replace(/^@/u, ''));
            const candidates = row === undefined ? Record.keys(kinds) : [];
            return Predicate.isObjectKeyword(direct) ? Effect.succeed(direct) : Unmatched.of({ subject: kind, query, candidates });
        }
        if (row === undefined) {
            return Unmatched.of({ subject: kind, query, candidates: Record.keys(kinds) });
        }
        if (!('items' in row)) {
            return Unmatched.of({ subject: kind, query });
        }
        if (Specifier.Selector.guards.Key(selector)) {
            const found = row.find(at, selector.key, selector.value);
            return Predicate.isObjectKeyword(found) ? Effect.succeed(found) : Unmatched.of({ subject: kind, query, candidates: Array.fromIterable(Iterable.filterMap(elements(at, row).all(), (each) => Result.fromNullishOr(keyText(read(each, selector.key)), Function.constVoid))) });
        }
        const { length, item } = elements(at, row);
        const found = item(selector.index < 0 ? length + selector.index : selector.index);
        const subject = length > 0 ? `${kind} among indexes 0 to ${length - 1}` : kind;
        return Predicate.isObjectKeyword(found) ? Effect.succeed(found) : Unmatched.of({ subject, query });
    };
const identify = (row: Elements, owner: unknown, value: object): Option.Option<typeof Specifier.Selector.Type> => {
    const keyed = Array.findFirst(row.key === undefined ? [] : Struct.keys(row.key.fields), (key) => {
        const held = read(value, key);
        if (Predicate.isNumber(held) && Number.isInteger(held)) {
            return Option.some(Specifier.Selector.cases.Key.make({ key, value: held }));
        }
        const text = Predicate.isString(held) || Predicate.isObjectKeyword(held) ? keyText(held) : undefined;
        return text !== undefined && text.length > 0 ? Option.some(Specifier.Selector.cases.Key.make({ key, value: text })) : Option.none();
    });
    if (Option.isSome(keyed)) {
        return keyed;
    }
    return Iterable.findFirst(elements(owner, row).all(), (each, index) => (each === value ? Option.some(Specifier.Selector.cases.Index.make({ index })) : Option.none()));
};
const specify = (containment: Containment, value: object, seen: ReadonlySet<object> = new Set()): Option.Option<readonly Step[]> => {
    if (value === containment.root) {
        return Option.some([]);
    }
    if (seen.has(value)) {
        return Option.none();
    }
    const visited = new Set(seen).add(value);
    const own = String.uncapitalize(classOf(value));
    return Array.findFirst(Record.toEntries(containment.kinds), ([kind, row]) => {
        const matches = row.is === undefined ? kind === own : UndefinedOr.liftThrowable(row.is)(value) === true;
        if (!matches) {
            return Option.none();
        }
        const owner = row.owner === undefined ? containment.root : UndefinedOr.liftThrowable(row.owner)(value);
        if (!Predicate.isObjectKeyword(owner)) {
            return Option.none();
        }
        const above = specify(containment, owner, visited);
        if (Option.isNone(above)) {
            return Option.none();
        }
        if (!('items' in row)) {
            return Option.some([...above.value, { separator: '/' as const, kind }]);
        }
        const chosen = identify(row, owner, value);
        return Option.isSome(chosen) ? Option.some([...above.value, { separator: '/' as const, kind, selector: chosen.value }]) : Option.none();
    });
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Containment };
