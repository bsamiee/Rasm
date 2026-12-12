import { SearchError } from '@rasm/search/errors';
import { Array, Effect, flow, Iterable, Match, Option, Predicate, Record, Schema, String, Struct, UndefinedOr } from 'effect';
import { Specifier } from '#/specifier';

// --- [TYPES] ---------------------------------------------------------------------------

type Kind = {
    is?(value: object): boolean;
    owner?(value: object): unknown;
    property?(owner: object): unknown;
    find?(owner: object, selector: typeof Specifier.Selector.Type): { readonly found: unknown; readonly missed: (kind: string) => Partial<Pick<SearchError, 'subject' | 'candidates'>> };
    select?(owner: object, value: object): Option.Option<{ readonly selector?: typeof Specifier.Selector.Type }>;
};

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
    ): Kind =>
        Match.value(definition).pipe(
            Match.when(Predicate.hasProperty('items'), ({ items, key = { fields: {} }, by = {}, base = 0, nested = false, ...shared }) => {
                const lookups: Record.ReadonlyRecord<string, (owner: O, value: number | string) => unknown> = Record.filter(by, Predicate.isNotUndefined);
                const read = flow(UndefinedOr.liftThrowable(items), (collection) => {
                    const length = Option.getOrElse(
                        Option.liftPredicate(readProperty(collection, 'length'), (count): count is number => Number.isSafeInteger(count)),
                        () => 0,
                    );
                    const item = (index: number) => (index >= 0 && index < length ? readProperty(collection, index + base) : undefined);
                    return { length, item, all: Iterable.take(Iterable.makeBy(item), length) };
                });
                const scan = (path: Array.NonEmptyReadonlyArray<O>, wanted: { readonly field: string; readonly text: string }): Option.Option<unknown> =>
                    Iterable.findFirst(read(path[0]).all, (each) => {
                        if (Option.contains(formatKey(readProperty(each, wanted.field)), wanted.text)) {
                            return Option.some(each);
                        }
                        return Option.liftPredicate(each, (held): held is O => nested && Predicate.isObjectKeyword(held) && path.every((owner) => owner !== held)).pipe(Option.flatMap((held) => scan([held, ...path], wanted)));
                    });
                return {
                    ...shared,
                    find: (owner: O, selector: typeof Specifier.Selector.Type) =>
                        Specifier.Selector.match(selector, {
                            Key: ({ key: field, value }) => ({
                                found: Option.match(Record.get(lookups, field), { onNone: () => Option.getOrUndefined(scan([owner], { field, text: `${value}` })), onSome: (lookup) => UndefinedOr.liftThrowable(lookup)(owner, value) }),
                                missed: () => ({ candidates: Array.getSomes(Iterable.map(read(owner).all, (each) => formatKey(readProperty(each, field)))) }),
                            }),
                            Index: ({ index }) => {
                                const { length, item } = read(owner);
                                return { found: item(index < 0 ? length + index : index), missed: (kind: string) => ({ subject: length > 0 ? `${kind} among indexes 0 to ${length - 1}` : kind }) };
                            },
                        }),
                    select: (owner: O, value: object) =>
                        Array.findFirst(Struct.keys(key.fields), (field) => {
                            const held = readProperty(value, field);
                            return Option.filter(Schema.decodeUnknownOption(Specifier.Selector.cases.Key)({ _tag: 'Key', key: field, value: Predicate.isObjectKeyword(held) ? Option.getOrUndefined(formatKey(held)) : held }), (selector) => selector.value !== '');
                        }).pipe(
                            Option.orElse(() =>
                                Option.map(
                                    Array.findFirstIndex(read(owner).all, (each) => each === value),
                                    (index) => Specifier.Selector.cases.Index.make({ index }),
                                ),
                            ),
                            Option.bindTo('selector'),
                        ),
                };
            }),
            Match.orElse((property) => property),
        );

    readonly #root: object;
    readonly kinds: Kinds;

    constructor(root: object, kinds: Kinds) {
        this.#root = root;
        this.kinds = kinds;
    }

    resolve(specifier: Specifier): Effect.Effect<object, SearchError> {
        const query = Option.some(specifier.path);
        return UndefinedOr.match(specifier.end, {
            onDefined: () => SearchError.of({ subject: 'range', query }),
            onUndefined: () =>
                Effect.reduce(
                    specifier.steps,
                    () => this.#root,
                    (container, { kind, selector }) => {
                        const absent = () => ({ candidates: Record.has(this.kinds, kind) ? [] : Record.keys(this.kinds) });
                        const { property = (owner: object): unknown => Reflect.get(owner, kind.replace(/^@/u, '')), find = () => ({ found: undefined, missed: absent }) }: Kind = Option.getOrElse(Record.get(this.kinds, kind), () => ({}));
                        const { found, missed } = UndefinedOr.match(selector, {
                            onUndefined: () => ({ found: UndefinedOr.liftThrowable(property)(container), missed: absent }),
                            onDefined: (held) => find(container, held),
                        });
                        return Effect.fromOption(Option.liftPredicate(found, Predicate.isObjectKeyword), () => SearchError.of({ subject: kind, query, ...missed(kind) }));
                    },
                ),
        });
    }

    reference(value: object): Option.Option<typeof Specifier.Reference.Type> {
        return Option.map(this.#steps([value]), (steps) =>
            Specifier.Reference.make({
                type: readTypeName(value),
                specifier: Specifier.make({ steps }).path,
                name: Option.liftPredicate(readProperty(value, 'name'), Predicate.isString),
                valid: true,
            }),
        );
    }

    #steps(path: Array.NonEmptyReadonlyArray<object>): Option.Option<typeof Specifier.fields.steps.Type> {
        const [value] = path;
        const typeName = String.uncapitalize(readTypeName(value));
        return value === this.#root
            ? Option.some([])
            : Array.findFirst(Record.toEntries(this.kinds), ([kind, { is = () => kind === typeName, owner = () => this.#root, select = () => Option.some({}) }]) =>
                  Option.gen(this, function* () {
                      const holder = yield* Option.filter(Option.liftThrowable((held: object) => is(held) && owner(held))(value), (held): held is object => Predicate.isObjectKeyword(held) && !path.includes(held));
                      const steps = yield* this.#steps([holder, ...path]);
                      return [...steps, { separator: '/' as const, kind, ...(yield* select(holder, value)) }];
                  }),
              );
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const readProperty = UndefinedOr.liftThrowable((value: unknown, key: PropertyKey): unknown => (Predicate.isObjectKeyword(value) ? Reflect.get(value, key) : undefined));
const formatKey = (value: unknown): Option.Option<string> => Option.fromNullishOr(value).pipe(Option.flatMap(Option.liftThrowable((held): unknown => Reflect.apply(held.toString, held, []))), Option.filter(Predicate.isString));
const readTypeName = (value: object): string =>
    Option.getOrElse(
        Array.findFirst([['typename'], ['constructor', 'name']], (path) => Option.liftPredicate(Array.reduce(path, value, readProperty), Predicate.isString)),
        () => '',
    );

// --- [EXPORTS] -------------------------------------------------------------------------

export type { Kind };
export { Containment };
