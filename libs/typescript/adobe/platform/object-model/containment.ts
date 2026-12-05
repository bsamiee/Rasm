import { Unmatched } from '@rasm/search/unmatched';
import { Array, Effect, Function, Iterable, Option, Predicate, Record, Result, type Schema, String, Struct, UndefinedOr } from 'effect';
import { Specifier } from '#/specifier';

// --- [TYPES] ---------------------------------------------------------------------------

type Kind = { is?(value: object): boolean | undefined; owner?(value: object): unknown } & (
    | {
          readonly _tag: 'Collection';
          read(owner: object): { readonly length: number; readonly item: (index: number) => unknown; readonly all: Iterable<unknown> };
          find(owner: object, key: string, value: number | string): unknown;
          select(owner: object, value: object): Option.Option<typeof Specifier.Selector.Type>;
      }
    | { readonly _tag: 'Property'; property(owner: object): unknown }
);
type Keys<F, T> = { readonly [K in keyof F]: K extends keyof T ? (F[K] extends Schema.Top ? (T[K] extends F[K]['Type'] | undefined ? F[K] : never) : never) : never };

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
        const shared: Pick<Kind, 'is' | 'owner'> = {
            ...(definition.is === undefined ? {} : { is: UndefinedOr.liftThrowable(definition.is) }),
            ...(definition.owner === undefined ? {} : { owner: UndefinedOr.liftThrowable(definition.owner) }),
        };
        if (!('items' in definition)) {
            return { _tag: 'Property', ...shared, property: UndefinedOr.liftThrowable(definition.property) };
        }
        const items = UndefinedOr.liftThrowable(definition.items);
        const base = definition.base ?? 0;
        const nested = definition.nested === true;
        const by: Record.ReadonlyRecord<string, ((owner: O, value: number | string) => unknown) | undefined> = definition.by ?? {};
        const lookups = Record.filterMap(by, (lookup) => (lookup === undefined ? Result.failVoid : Result.succeed(UndefinedOr.liftThrowable(lookup))));
        const keys: readonly string[] = definition.key === undefined ? [] : Struct.keys(definition.key.fields);
        const read = (owner: O) => {
            const collection = items(owner);
            const count = readProperty(collection, 'length');
            const length = Predicate.isNumber(count) && Number.isSafeInteger(count) && count > 0 ? count : 0;
            const item = (index: number) => (index >= 0 && index < length ? readProperty(collection, index + base) : undefined);
            return { length, item, all: length > 0 ? Iterable.makeBy(item, { length }) : Iterable.empty<unknown>() };
        };
        return {
            _tag: 'Collection',
            ...shared,
            read,
            find: (owner: O, key: string, value: number | string) =>
                Option.match(Record.get(lookups, key), {
                    onNone: () => Option.getOrUndefined(findByKey(owner, read, nested, key, `${value}`)),
                    onSome: (lookup) => lookup(owner, value),
                }),
            select: (owner: O, value: object) =>
                Array.findFirst(keys, (key) => {
                    const current = readProperty(value, key);
                    const resolved = Predicate.isObjectKeyword(current) ? formatKey(current) : current;
                    return (Predicate.isNumber(resolved) && Number.isSafeInteger(resolved)) || (Predicate.isString(resolved) && String.isNonEmpty(resolved)) ? Option.some({ _tag: 'Key' as const, key, value: resolved }) : Option.none();
                }).pipe(Option.orElse(() => Iterable.findFirst(read(owner).all, (each, index) => (each === value ? Option.some({ _tag: 'Index' as const, index }) : Option.none())))),
        };
    };

    readonly #root: object;
    readonly kinds: Kinds;

    constructor(root: object, kinds: Kinds) {
        this.#root = root;
        this.kinds = kinds;
    }

    resolve(specifier: Specifier): Effect.Effect<object, Unmatched> {
        const query = Option.some(specifier.path);
        if (specifier.end !== undefined) {
            return Unmatched.of({ subject: 'range', query });
        }
        return Effect.reduce(
            specifier.steps,
            () => this.#root,
            (container, { kind, selector }) => {
                const entry = Option.getOrUndefined(Record.get(this.kinds, kind));
                const unmatched = (candidates: readonly string[] = entry === undefined ? Record.keys(this.kinds) : []) => Unmatched.of({ subject: kind, query, candidates });
                if (selector === undefined) {
                    const direct = entry?._tag === 'Property' ? entry.property(container) : readProperty(container, kind.startsWith('@') ? kind.slice(1) : kind);
                    return Predicate.isObjectKeyword(direct) ? Effect.succeed(direct) : unmatched();
                }
                if (entry?._tag !== 'Collection') {
                    return unmatched();
                }
                return Specifier.Selector.match(selector, {
                    Key: ({ key, value }) => {
                        const found = entry.find(container, key, value);
                        return Predicate.isObjectKeyword(found) ? Effect.succeed(found) : unmatched(Array.filterMap(entry.read(container).all, (each) => Result.fromNullishOr(formatKey(readProperty(each, key)), Function.constVoid)));
                    },
                    Index: ({ index }) => {
                        const { length, item } = entry.read(container);
                        const found = item(index < 0 ? length + index : index);
                        return Predicate.isObjectKeyword(found) ? Effect.succeed(found) : Unmatched.of({ subject: length > 0 ? `${kind} among indexes 0 to ${length - 1}` : kind, query });
                    },
                });
            },
        );
    }

    reference(value: object): Option.Option<typeof Specifier.Reference.Type> {
        return Option.map(this.#steps(value), (steps) =>
            Specifier.Reference.make({
                type: readTypeName(value),
                specifier: Specifier.make({ steps }).path,
                name: Option.liftPredicate(readProperty(value, 'name'), Predicate.isString),
                valid: true,
            }),
        );
    }

    #steps(value: object, seen?: ReadonlySet<object>): Option.Option<typeof Specifier.fields.steps.Type> {
        if (value === this.#root) {
            return Option.some([]);
        }
        if (seen?.has(value) === true) {
            return Option.none();
        }
        const visited = new Set(seen).add(value);
        const typeName = String.uncapitalize(readTypeName(value));
        return Array.findFirst(Record.toEntries(this.kinds), ([kind, entry]) => {
            if (entry.is === undefined ? kind !== typeName : entry.is(value) !== true) {
                return Option.none();
            }
            const owner = entry.owner === undefined ? this.#root : entry.owner(value);
            return Predicate.isObjectKeyword(owner)
                ? Option.gen(this, function* () {
                      const steps = yield* this.#steps(owner, visited);
                      const selector = entry._tag === 'Collection' ? yield* entry.select(owner, value) : undefined;
                      return Array.append(steps, { separator: '/' as const, kind, ...(selector === undefined ? {} : { selector }) });
                  })
                : Option.none();
        });
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const readProperty = UndefinedOr.liftThrowable((value: unknown, key: PropertyKey): unknown => (Predicate.isObjectKeyword(value) ? Reflect.get(value, key) : undefined));
const formatKey = UndefinedOr.liftThrowable((value: unknown): string | undefined => {
    if (!Predicate.isObjectKeyword(value)) {
        return Predicate.isNullish(value) ? undefined : globalThis.String(value);
    }
    const toText: unknown = Reflect.get(value, 'toString');
    const rendered: unknown = Predicate.isFunction(toText) ? Reflect.apply(toText, value, []) : undefined;
    return Predicate.isString(rendered) ? rendered : undefined;
});
const readTypeName = (value: object): string =>
    Option.liftPredicate(readProperty(value, 'typename'), Predicate.isString).pipe(
        Option.orElse(() => Option.liftPredicate(readProperty(readProperty(value, 'constructor'), 'name'), Predicate.isString)),
        Option.getOrElse(() => ''),
    );
const findByKey = (container: unknown, read: Extract<Kind, { readonly _tag: 'Collection' }>['read'], nested: boolean, key: string, expected: string, seen?: ReadonlySet<object>): Option.Option<unknown> => {
    if (!Predicate.isObjectKeyword(container) || seen?.has(container) === true) {
        return Option.none();
    }
    const visited = nested ? new Set(seen).add(container) : undefined;
    return Iterable.findFirst(read(container).all, (each) => {
        if (formatKey(readProperty(each, key)) === expected) {
            return Option.some(each);
        }
        return nested ? findByKey(each, read, nested, key, expected, visited) : Option.none();
    });
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Containment };
