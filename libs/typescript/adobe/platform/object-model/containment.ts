import { Unmatched } from '@rasm/search/unmatched';
import { Array, Effect, Function, Iterable, Match, Option, Predicate, Record, Result, type Schema, String, Struct, UndefinedOr } from 'effect';
import { Specifier } from '#/specifier';

// --- [TYPES] ---------------------------------------------------------------------------

type Kind = { is?(value: object): boolean | undefined; owner?(value: object): unknown } & (
    | {
          readonly _tag: 'Collection';
          items(owner: object): { readonly length: number } | null | undefined;
          find(owner: object, key: string, value: number | string): unknown;
          readonly keys: readonly string[];
          readonly base: number;
          readonly nested: boolean;
      }
    | {
          readonly _tag: 'Property';
          property(owner: object): unknown;
      }
);
type Collection = Extract<Kind, { readonly _tag: 'Collection' }>;
type Keys<F, T> = { readonly [K in keyof F]: K extends keyof T ? (F[K] extends Schema.Top ? (T[K] extends F[K]['Type'] | undefined ? F[K] : never) : never) : never };
type Step = (typeof Specifier.fields.steps.Type)[number];

// --- [MODELS] --------------------------------------------------------------------------

class Containment<const Kinds extends Record.ReadonlyRecord<string, Kind> = Record.ReadonlyRecord<string, Kind>> {
    static readonly kind = <O extends object, T extends object, const F extends Keys<F, T> = Record<never, never>>(
        definition: { readonly is?: (value: object) => value is T; owner?(value: NoInfer<T>): unknown } & (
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
        const baseFields: Pick<Kind, 'is' | 'owner'> = {
            ...(definition.is === undefined ? {} : { is: UndefinedOr.liftThrowable(definition.is) }),
            ...(definition.owner === undefined ? {} : { owner: UndefinedOr.liftThrowable(definition.owner) }),
        };
        if (!('items' in definition)) {
            return { _tag: 'Property', ...baseFields, property: UndefinedOr.liftThrowable(definition.property) };
        }
        const items = UndefinedOr.liftThrowable(definition.items);
        const base = definition.base ?? 0;
        const nested = definition.nested === true;
        const by: Record.ReadonlyRecord<string, ((owner: O, value: number | string) => unknown) | undefined> = definition.by ?? {};
        const lookups = Record.map(Record.filter(by, Predicate.isNotUndefined), UndefinedOr.liftThrowable);
        const collection: Pick<Collection, 'items' | 'base' | 'nested'> = { items, base, nested };
        return {
            _tag: 'Collection',
            ...baseFields,
            ...collection,
            keys: definition.key === undefined ? [] : Struct.keys(definition.key.fields),
            find: (owner: O, key: string, value: number | string) =>
                Option.match(Record.get(lookups, key), {
                    onNone: () => findByKey(owner, collection, key, value),
                    onSome: (lookup) => lookup(owner, value),
                }),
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
        return Effect.reduce(
            specifier.steps,
            () => this.root,
            (container, step) => resolveStep(this.kinds, query, container, step),
        );
    }

    reference(value: object): Option.Option<typeof Specifier.Reference.Type> {
        return Option.map(specifyPath(this, value), (steps) =>
            Specifier.Reference.make({
                type: readTypeName(value),
                specifier: Specifier.make({ steps }).path,
                name: Option.liftPredicate(readProperty(value, 'name'), Predicate.isString),
                valid: true,
            }),
        );
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const readProperty = UndefinedOr.liftThrowable((value: unknown, key: PropertyKey): unknown => (Predicate.isObjectKeyword(value) ? Reflect.get(value, key) : undefined));
const formatKey = UndefinedOr.liftThrowable(
    Match.type<unknown>().pipe(
        Match.whenOr(Match.string, Match.number, Match.boolean, Match.bigint, Match.symbol, globalThis.String),
        Match.when(Predicate.isObjectKeyword, (value) => {
            const toText: unknown = Reflect.get(value, 'toString');
            const rendered: unknown = Predicate.isFunction(toText) ? Reflect.apply(toText, value, []) : undefined;
            return Predicate.isString(rendered) ? rendered : undefined;
        }),
        Match.orElse(Function.constUndefined),
    ),
);
const readTypeName = (value: object): string =>
    Option.liftPredicate(readProperty(value, 'typename'), Predicate.isString).pipe(
        Option.orElse(() => Option.liftPredicate(readProperty(readProperty(value, 'constructor'), 'name'), Predicate.isString)),
        Option.getOrElse(() => ''),
    );
const readCollection = (container: unknown, entry: Pick<Collection, 'items' | 'base'>) => {
    const collection = Predicate.isObjectKeyword(container) ? entry.items(container) : undefined;
    const count = Number(readProperty(collection, 'length') ?? 0);
    const length = Number.isSafeInteger(count) && count > 0 ? count : 0;
    const item = (index: number) => (index >= 0 && index < length ? readProperty(collection, index + entry.base) : undefined);
    return { length, item, all: () => (length > 0 ? Iterable.makeBy(item, { length }) : Iterable.empty<unknown>()) };
};
const findByKey = (container: unknown, entry: Pick<Collection, 'items' | 'base' | 'nested'>, key: string, value: number | string, seen: ReadonlySet<object> = new Set()): unknown => {
    if (!Predicate.isObjectKeyword(container) || seen.has(container)) {
        return undefined;
    }
    const visited = entry.nested ? new Set(seen).add(container) : seen;
    return Option.getOrUndefined(
        Iterable.findFirst(readCollection(container, entry).all(), (each) => {
            if (formatKey(readProperty(each, key)) === `${value}`) {
                return Option.some(each);
            }
            return entry.nested ? Option.fromUndefinedOr(findByKey(each, entry, key, value, visited)) : Option.none();
        }),
    );
};
const resolveStep = (kinds: Record.ReadonlyRecord<string, Kind>, query: Option.Option<string>, container: object, { kind, selector }: Step): Effect.Effect<object, Unmatched> => {
    const entry = Option.getOrUndefined(Record.get(kinds, kind));
    if (selector === undefined) {
        const direct = entry?._tag === 'Property' ? entry.property(container) : readProperty(container, kind.startsWith('@') ? kind.slice(1) : kind);
        return Predicate.isObjectKeyword(direct) ? Effect.succeed(direct) : Unmatched.of({ subject: kind, query, candidates: entry === undefined ? Record.keys(kinds) : [] });
    }
    if (entry === undefined) {
        return Unmatched.of({ subject: kind, query, candidates: Record.keys(kinds) });
    }
    if (entry._tag !== 'Collection') {
        return Unmatched.of({ subject: kind, query });
    }
    return Specifier.Selector.match(selector, {
        Key: ({ key, value }) => {
            const found = entry.find(container, key, value);
            return Predicate.isObjectKeyword(found) ? Effect.succeed(found) : Unmatched.of({ subject: kind, query, candidates: Array.filterMap(readCollection(container, entry).all(), (each) => Result.fromNullishOr(formatKey(readProperty(each, key)), Function.constVoid)) });
        },
        Index: ({ index }) => {
            const { length, item } = readCollection(container, entry);
            const found = item(index < 0 ? length + index : index);
            return Predicate.isObjectKeyword(found) ? Effect.succeed(found) : Unmatched.of({ subject: length > 0 ? `${kind} among indexes 0 to ${length - 1}` : kind, query });
        },
    });
};
const identifySelector = (entry: Collection, owner: unknown, value: object): Option.Option<typeof Specifier.Selector.Type> =>
    Array.findFirst(entry.keys, (key): Option.Option<typeof Specifier.Selector.Type> => {
        const propertyValue = readProperty(value, key);
        if (Predicate.isNumber(propertyValue) && Number.isSafeInteger(propertyValue)) {
            return Option.some({ _tag: 'Key', key, value: propertyValue });
        }
        const text = Predicate.isString(propertyValue) || Predicate.isObjectKeyword(propertyValue) ? formatKey(propertyValue) : undefined;
        return text !== undefined && String.isNonEmpty(text) ? Option.some({ _tag: 'Key', key, value: text }) : Option.none();
    }).pipe(Option.orElse(() => Iterable.findFirst(readCollection(owner, entry).all(), (each, index): Option.Option<typeof Specifier.Selector.Type> => (each === value ? Option.some({ _tag: 'Index', index }) : Option.none()))));
const specifyPath = (containment: Containment, value: object, seen: ReadonlySet<object> = new Set()): Option.Option<readonly Step[]> => {
    if (value === containment.root) {
        return Option.some([]);
    }
    if (seen.has(value)) {
        return Option.none();
    }
    const visited = new Set(seen).add(value);
    const typeName = String.uncapitalize(readTypeName(value));
    return Array.findFirst(Record.toEntries(containment.kinds), ([kind, entry]) => {
        if (entry.is === undefined ? kind !== typeName : entry.is(value) !== true) {
            return Option.none();
        }
        const owner = entry.owner === undefined ? containment.root : entry.owner(value);
        if (!Predicate.isObjectKeyword(owner)) {
            return Option.none();
        }
        const prefix = specifyPath(containment, owner, visited);
        return entry._tag === 'Collection' ? Option.flatMap(prefix, (steps) => Option.map(identifySelector(entry, owner, value), (selector) => Array.append(steps, { separator: '/' as const, kind, selector }))) : Option.map(prefix, Array.append({ separator: '/' as const, kind }));
    });
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Containment };
