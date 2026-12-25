import { SearchError } from '@rasm/search/errors';
import { Array, Effect, Function, flow, Inspectable, Iterable, Match, Option, Predicate, Random, Record, Schema, String, Struct, UndefinedOr } from 'effect';
import { encode } from '#/encode.es5';
import { ObjectModelError } from '#/errors';
import { HostObject } from '#/host-object';
import { Specifier } from '#/specifier';

// --- [TYPES] ---------------------------------------------------------------------------

type Kind = {
    is?(value: object): boolean;
    owner?(value: object): unknown;
    property?(owner: object): unknown;
    find?(owner: object, selector: typeof Specifier.Selector.Type): { readonly found: unknown; readonly missed: (kind: string) => Partial<Pick<SearchError, 'subject' | 'candidates'>> };
    select?(owner: object, value: object): Option.Option<{ readonly selector?: typeof Specifier.Selector.Type }>;
};

class Containment<const Name extends string = string> {
    static readonly kind = <O extends object, T extends object, const F extends { readonly [K in keyof F]: K extends keyof T ? (F[K] extends Schema.Top ? (T[K] extends F[K]['Type'] | undefined ? F[K] : never) : never) : never } = Record<never, never>>(
        definition: { readonly is?: (value: object) => value is T; owner?(value: NoInfer<T>): unknown } & (
            | { items(owner: O): ArrayLike<T> | { readonly length: number } | null | undefined; readonly key?: { readonly fields: F }; readonly by?: { readonly [K in keyof NoInfer<F>]?: (owner: O, value: number | string) => unknown }; readonly base?: number; readonly nested?: boolean }
            | { property(owner: O): T | null | undefined }
        ),
    ): Kind =>
        Match.value(definition).pipe(
            Match.when(Predicate.hasProperty('items'), ({ items, key = { fields: {} }, by = {}, base = 0, nested = false, ...shared }) => {
                const lookups: Record.ReadonlyRecord<string, (owner: O, value: number | string) => unknown> = Record.filter(by, Predicate.isNotUndefined);
                const fields = Struct.keys(key.fields);
                const read = flow(UndefinedOr.liftThrowable(items), (collection) => {
                    const count = readProperty(collection, 'length');
                    const length = typeof count === 'number' && Number.isSafeInteger(count) ? count : 0;
                    const item = (index: number) => (index >= 0 && index < length ? readProperty(collection, index + base) : undefined);
                    return { length, item, all: Iterable.take(Iterable.makeBy(item), length) };
                });
                const scan = (path: Array.NonEmptyReadonlyArray<O>, wanted: { readonly field: string; readonly text: string }): Option.Option<unknown> =>
                    Iterable.findFirst(read(path[0]).all, (each) =>
                        Option.contains(formatKey(readProperty(each, wanted.field)), wanted.text) ? Option.some(each) : Option.liftPredicate(each, (held): held is O => nested && Predicate.isObjectKeyword(held) && path.every((owner) => owner !== held)).pipe(Option.flatMap((held) => scan([held, ...path], wanted))),
                    );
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
                        Array.findFirst(fields, (field) => {
                            const held = readProperty(value, field);
                            return Option.filter(decodeKeySelector({ _tag: 'Key', key: field, value: Predicate.isObjectKeyword(held) ? Option.getOrUndefined(formatKey(held)) : held }), (selector) => selector.value !== '');
                        }).pipe(
                            Option.orElse(() => Array.findFirstIndex(read(owner).all, (each) => each === value).pipe(Option.map((index) => Specifier.Selector.cases.Index.make({ index })))),
                            Option.bindTo('selector'),
                        ),
                };
            }),
            Match.orElse((property) => property),
        );

    readonly #root: object;
    readonly kinds: Readonly<Record<Name, Kind>>;

    constructor(root: object, kinds: Containment<Name>['kinds']) {
        this.#root = root;
        this.kinds = kinds;
    }

    readonly resolve = (specifier: Specifier): Effect.Effect<object, SearchError> =>
        UndefinedOr.match(specifier.end, {
            onDefined: () => SearchError.from({ _tag: 'Missing' }, 'range', { query: specifier.path })(),
            onUndefined: () =>
                Effect.reduce(
                    specifier.steps,
                    () => this.#root,
                    (container, { kind, selector }) => {
                        const defined = Option.getOrUndefined(Record.get<string, Kind>(this.kinds, kind));
                        const absent = () => ({ candidates: defined === undefined ? Record.keys(this.kinds) : [] });
                        const { found, missed } = UndefinedOr.match(selector, {
                            onUndefined: () => ({ found: defined?.property === undefined ? readProperty(container, kind.replace(/^@/v, '')) : UndefinedOr.liftThrowable(defined.property)(container), missed: absent }),
                            onDefined: (held) => defined?.find?.(container, held) ?? { found: undefined, missed: absent },
                        });
                        return Effect.fromOption(Option.liftPredicate(found, Predicate.isObjectKeyword), () => {
                            const { subject, candidates } = { subject: kind, candidates: [], ...missed(kind) };
                            return SearchError.from({ _tag: 'Missing' }, subject, { query: specifier.path, candidates })();
                        });
                    },
                ),
        });

    reference(value: object): Option.Option<typeof Specifier.Reference.Type> {
        return Option.map(this.#steps([value]), (steps) => Specifier.Reference.make({ type: readTypeName(value), specifier: Specifier.make({ steps }).path, name: Option.liftPredicate(readProperty(value, 'name'), Predicate.isString), valid: true }));
    }

    evaluate<E = never, R = never>(
        code: string,
        { step = Function.identity, scope = {} }: { readonly step?: ((call: Effect.Effect<unknown, ObjectModelError>) => Effect.Effect<unknown, ObjectModelError | E, R>) | undefined; readonly scope?: Record.ReadonlyRecord<string, unknown> | undefined } = {},
    ): Effect.Effect<Option.Option<Schema.Json>, ObjectModelError | E, R> {
        return Effect.gen({ self: this }, function* () {
            const url = `body-${yield* Random.nextIntBetween(0, Number.MAX_SAFE_INTEGER)}.js`;
            const lines = new WeakMap<object, number | undefined>();
            const previous: unknown = Reflect.get(Error, 'prepareStackTrace');
            yield* Effect.acquireRelease(
                Effect.sync(() =>
                    Reflect.set(Error, 'prepareStackTrace', (error: Error, frames: readonly { readonly getScriptNameOrSourceURL: () => string | null; readonly getLineNumber: () => number | null; readonly toString: () => string }[]) => {
                        lines.set(error, frames.find((frame) => frame.getScriptNameOrSourceURL() === url)?.getLineNumber() ?? undefined);
                        return isCallable(previous) ? previous(error, frames) : [globalThis.String(error), ...frames.map((frame) => `    at ${frame.toString()}`)].join('\n');
                    }),
                ),
                Function.constant(Effect.sync(() => Reflect.set(Error, 'prepareStackTrace', previous))),
            );
            const thrown = (cause: unknown): ObjectModelError => {
                const line = Predicate.hasProperty(cause, 'stack') && Predicate.isString(cause.stack) ? Option.fromUndefinedOr(lines.get(cause)) : Option.none();
                return ObjectModelError.thrown(Inspectable.toStringUnknown(Predicate.hasProperty(cause, 'message') ? cause.message : cause, 0), line)(cause);
            };
            const reachable = { ...scope, resolve: flow(Specifier.parse, Effect.flatMap(this.resolve), Effect.runSync) };
            const body = yield* Effect.try({ try: (): unknown => Reflect.apply(new globalThis.Function(`{ ${Record.keys(reachable).join(', ')} }`, 'return eval(arguments[1])'), undefined, [reachable, `${code}\n//# sourceURL=${url}`]), catch: thrown }).pipe(
                Effect.filterOrFail(Predicate.isFunction, (value) => ObjectModelError.invalid(`code evaluates to ${typeof value}, not a body function`)()),
            );
            const answer = yield* step(Effect.try({ try: (): unknown => Reflect.apply(body, undefined, []), catch: thrown }));
            const result = yield* Effect.tryPromise({ try: (): Promise<unknown> => Promise.resolve(answer), catch: thrown });
            return Option.fromUndefinedOr(yield* Effect.try({ try: () => encode(result, { describe: (object) => this.reference(object).pipe(Option.flatMap(Specifier.encodeReference), Option.getOrUndefined) }), catch: ObjectModelError.refused('result') }));
        }).pipe(Effect.scoped);
    }

    #steps(path: Array.NonEmptyReadonlyArray<object>): Option.Option<typeof Specifier.fields.steps.Type> {
        const [value] = path;
        const typeName = String.uncapitalize(readTypeName(value));
        return value === this.#root
            ? Option.some([])
            : Array.findFirst(Record.toEntries(this.kinds), ([kind, { is, owner = () => this.#root, property, select = () => Option.some({}) }]) =>
                  Option.gen(this, function* () {
                      const holder = yield* Option.filter(Option.liftThrowable(() => (is?.(value) ?? (property !== undefined || kind === typeName)) && owner(value))(), (held): held is object => Predicate.isObjectKeyword(held) && !path.includes(held));
                      yield* Option.filter(Option.liftThrowable(() => is !== undefined || property === undefined || property(holder) === value)(), Predicate.isTruthy);
                      const steps = yield* this.#steps([holder, ...path]);
                      return [...steps, { separator: '/' as const, kind, ...(yield* select(holder, value)) }];
                  }),
              );
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const isCallable = Schema.is(HostObject.Callable);
const decodeKeySelector = Schema.decodeUnknownOption(Specifier.Selector.cases.Key);

const readProperty = UndefinedOr.liftThrowable((value: unknown, key: PropertyKey): unknown => (Predicate.isObjectKeyword(value) ? Reflect.get(value, key) : undefined));
const formatKey = (value: unknown): Option.Option<string> => Option.fromNullishOr(value).pipe(Option.flatMap(Option.liftThrowable((held): unknown => Reflect.apply(held.toString, held, []))), Option.filter(Predicate.isString));
const readTypeName = (value: object): string =>
    Option.getOrElse(
        Array.findFirst([['typename'], ['constructor', 'name']], (path) => Option.liftPredicate(Array.reduce(path, value, readProperty), Predicate.isString)),
        () => '',
    );

// --- [EXPORTS] -------------------------------------------------------------------------

export { Containment };
