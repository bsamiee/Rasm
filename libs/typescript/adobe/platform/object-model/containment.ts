import { SearchError } from '@rasm/search/errors';
import { Array, Effect, Function, Iterable, Match, Option, Predicate, Record, Result, type Schema, String, Struct, UndefinedOr } from 'effect';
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

// --- [MODELS] --------------------------------------------------------------------------

class Containment<const Kinds extends Record.ReadonlyRecord<string, Kind> = Record.ReadonlyRecord<string, Kind>> {
    static readonly kind = <O extends object, T extends object, const F extends { readonly [K in keyof F]: K extends keyof T ? (F[K] extends Schema.Top ? (T[K] extends F[K]['Type'] | undefined ? F[K] : never) : never) : never } = Record<never, never>>(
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
        const { key, by = {}, base = 0, nested = false } = definition;
        const collected = UndefinedOr.liftThrowable(definition.items);
        const lookups: Record.ReadonlyRecord<string, (owner: O, value: number | string) => unknown> = Record.map(Record.filter(by, Predicate.isNotUndefined), (lookup) => UndefinedOr.liftThrowable(lookup));
        const read = (owner: O) => {
            const collection = collected(owner);
            const length = Option.liftPredicate(readProperty(collection, 'length'), Predicate.isNumber).pipe(
                Option.filter((count) => Number.isSafeInteger(count) && count > 0),
                Option.getOrElse(() => 0),
            );
            const item = (index: number) => (index >= 0 && index < length ? readProperty(collection, index + base) : undefined);
            return { length, item, all: length > 0 ? Iterable.makeBy(item, { length }) : Iterable.empty<unknown>() };
        };
        return {
            _tag: 'Collection',
            ...shared,
            read,
            find: (owner: O, field: string, value: number | string) => Option.match(Record.get(lookups, field), { onNone: () => Option.getOrUndefined(findByKey(owner, { read, nested, field, expected: `${value}` })), onSome: (lookup) => lookup(owner, value) }),
            select: (owner: O, value: object) =>
                Array.findFirst(key === undefined ? [] : Struct.keys(key.fields), (field) => {
                    const current = readProperty(value, field);
                    return Option.map(
                        Option.liftPredicate(Predicate.isObjectKeyword(current) ? formatKey(current) : current, (resolved): resolved is number | string => (Predicate.isNumber(resolved) && Number.isSafeInteger(resolved)) || (Predicate.isString(resolved) && String.isNonEmpty(resolved))),
                        (resolved) => Specifier.Selector.cases.Key.make({ key: field, value: resolved }),
                    );
                }).pipe(
                    Option.orElse(() =>
                        Iterable.findFirst(read(owner).all, (each, index) =>
                            Option.as(
                                Option.liftPredicate(each, (held) => held === value),
                                Specifier.Selector.cases.Index.make({ index }),
                            ),
                        ),
                    ),
                ),
        };
    };

    readonly #root: object;
    readonly kinds: Kinds;

    constructor(root: object, kinds: Kinds) {
        this.#root = root;
        this.kinds = kinds;
    }

    resolve(specifier: Specifier): Effect.Effect<object, SearchError> {
        const query = Option.some(specifier.path);
        return Effect.succeed(specifier).pipe(
            Effect.filterOrFail(
                ({ end }) => end === undefined,
                () => SearchError.of({ subject: 'range', query }),
            ),
            Effect.andThen(
                Effect.reduce(
                    specifier.steps,
                    () => this.#root,
                    (container, { kind, selector }) => {
                        const entry = Option.getOrUndefined(Record.get(this.kinds, kind));
                        const absent = () => SearchError.of({ subject: kind, query, candidates: entry === undefined ? Record.keys(this.kinds) : [] });
                        const { found, missed } = Option.match(Option.fromUndefinedOr(selector), {
                            onNone: () => ({ found: entry?._tag === 'Property' ? entry.property(container) : readProperty(container, kind.replace(/^@/u, '')), missed: absent }),
                            onSome: (held) =>
                                entry?._tag === 'Collection'
                                    ? Specifier.Selector.match(held, {
                                          Key: ({ key, value }) => ({
                                              found: entry.find(container, key, value),
                                              missed: () => SearchError.of({ subject: kind, query, candidates: Array.filterMap(entry.read(container).all, (each) => Result.fromNullishOr(formatKey(readProperty(each, key)), Function.constVoid)) }),
                                          }),
                                          Index: ({ index }) => {
                                              const { length, item } = entry.read(container);
                                              return { found: item(index < 0 ? length + index : index), missed: () => SearchError.of({ subject: length > 0 ? `${kind} among indexes 0 to ${length - 1}` : kind, query }) };
                                          },
                                      })
                                    : { found: undefined, missed: absent },
                        });
                        return Effect.fromOption(Option.liftPredicate(found, Predicate.isObjectKeyword), missed);
                    },
                ),
            ),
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

    #steps(value: object, seen: ReadonlySet<object> = new Set()): Option.Option<typeof Specifier.fields.steps.Type> {
        return Match.value(value).pipe(
            Match.when(
                (held) => held === this.#root,
                () => Option.some([]),
            ),
            Match.when(
                (held) => seen.has(held),
                () => Option.none(),
            ),
            Match.orElse(() => {
                const typeName = String.uncapitalize(readTypeName(value));
                return Array.findFirst(Record.toEntries(this.kinds), ([kind, entry]) =>
                    Option.gen(this, function* () {
                        yield* Option.liftPredicate(entry, (held) => (held.is === undefined ? kind === typeName : held.is(value) === true));
                        const owner = yield* Option.liftPredicate(entry.owner === undefined ? this.#root : entry.owner(value), Predicate.isObjectKeyword);
                        const steps = yield* this.#steps(owner, new Set(seen).add(value));
                        const selector = Predicate.isTagged(entry, 'Collection') ? yield* entry.select(owner, value) : undefined;
                        return Array.append(steps, { separator: '/' as const, kind, ...(selector === undefined ? {} : { selector }) });
                    }),
                );
            }),
        );
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const readProperty = UndefinedOr.liftThrowable((value: unknown, key: PropertyKey): unknown => (Predicate.isObjectKeyword(value) ? Reflect.get(value, key) : undefined));
const formatKey = UndefinedOr.liftThrowable((value: unknown): string | undefined =>
    Match.value(value).pipe(
        Match.when(Predicate.isNullish, () => undefined),
        Match.when(Predicate.isObjectKeyword, (held) =>
            Option.liftPredicate(Reflect.get(held, 'toString'), Predicate.isFunction).pipe(
                Option.map((render): unknown => Reflect.apply(render, held, [])),
                Option.filter(Predicate.isString),
                Option.getOrUndefined,
            ),
        ),
        Match.orElse(globalThis.String),
    ),
);
const readTypeName = (value: object): string =>
    Option.liftPredicate(readProperty(value, 'typename'), Predicate.isString).pipe(
        Option.orElse(() => Option.liftPredicate(readProperty(readProperty(value, 'constructor'), 'name'), Predicate.isString)),
        Option.getOrElse(() => ''),
    );

const findByKey = (container: unknown, search: { readonly read: Extract<Kind, { readonly _tag: 'Collection' }>['read']; readonly nested: boolean; readonly field: string; readonly expected: string }, seen: ReadonlySet<object> = new Set()): Option.Option<unknown> =>
    Predicate.isObjectKeyword(container) && !seen.has(container)
        ? Iterable.findFirst(search.read(container).all, (each) =>
              Option.orElse(
                  Option.liftPredicate(each, () => formatKey(readProperty(each, search.field)) === search.expected),
                  () => (search.nested ? findByKey(each, search, new Set(seen).add(container)) : Option.none()),
              ),
          )
        : Option.none();

// --- [EXPORTS] -------------------------------------------------------------------------

export type { Kind };
export { Containment };
