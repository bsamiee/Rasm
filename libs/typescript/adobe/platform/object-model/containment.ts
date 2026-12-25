import { SearchError } from '@rasm/search/errors';
import { Array, Effect, Function, flow, Inspectable, Iterable, Option, Predicate, Random, Record, Result, Schema, String, UndefinedOr } from 'effect';
import { encode } from '#/encode.es5';
import { ObjectModelError } from '#/errors';
import { Specifier } from '#/specifier';

// --- [TYPES] ---------------------------------------------------------------------------

type Selected = typeof Specifier.Selector.Type;
type Kind = {
    is?(value: object): boolean;
    owner?(value: object): unknown;
    property?(owner: object): unknown;
    find?(owner: object, selector: Selected, kind: string): Result.Result<unknown, { readonly subject: string; readonly candidates?: readonly string[] }>;
    select?(owner: object, value: object): Option.Option<Selected>;
};
interface Collected<O extends object, T extends object, F> {
    items(owner: O): ArrayLike<T> | { readonly length: number } | null | undefined;
    readonly key?: { readonly fields: F };
    readonly by?: { readonly [K in keyof NoInfer<F>]?: (owner: O, value: number | string) => unknown };
    readonly base?: number;
    readonly nested?: boolean;
}

class Containment<const Name extends string = string> {
    static readonly kind = <O extends object, T extends object, const F extends { readonly [K in keyof F]: K extends keyof T ? (F[K] extends Schema.Top ? (T[K] extends F[K]['Type'] | undefined ? F[K] : never) : never) : never } = Record<never, never>>(
        definition: { readonly is?: (value: object) => value is T; owner?(value: NoInfer<T>): unknown } & (Collected<O, T, F> | { property(owner: O): T | null | undefined }),
    ): Kind => ('items' in definition ? { ...definition, ...selecting(definition) } : definition);

    readonly #root: object;
    readonly kinds: Readonly<Record<Name, Kind>>;

    constructor(root: object, kinds: Containment<Name>['kinds']) {
        this.#root = root;
        this.kinds = kinds;
    }

    readonly resolve = (specifier: Specifier): Effect.Effect<object, SearchError> =>
        specifier.end === undefined
            ? Effect.reduce(
                  specifier.steps,
                  () => this.#root,
                  (owner, step) => Effect.mapError(this.#enter(owner, step), ({ subject, candidates = [] }) => SearchError.of({ _tag: 'Missing' }, subject, undefined, { query: specifier.path, candidates })),
              )
            : SearchError.from({ _tag: 'Missing' }, 'range', { query: specifier.path })();

    reference(value: object): Option.Option<typeof Specifier.Reference.Type> {
        return Option.map(this.#steps([value]), (steps) => Specifier.Reference.make({ type: readTypeName(value), specifier: Specifier.make({ steps }).path, name: Option.liftPredicate(readProperty(value, 'name'), Predicate.isString), valid: true }));
    }

    evaluate<E = never, R = never>(
        code: string,
        { step = Function.identity, scope = {} }: { readonly step?: ((call: Effect.Effect<unknown, ObjectModelError>) => Effect.Effect<unknown, ObjectModelError | E, R>) | undefined; readonly scope?: Record.ReadonlyRecord<string, unknown> | undefined } = {},
    ): Effect.Effect<Option.Option<Schema.Json>, ObjectModelError | E, R> {
        return Effect.gen({ self: this }, function* () {
            const url = `body-${yield* Random.nextIntBetween(0, Number.MAX_SAFE_INTEGER)}.js`;
            const thrown = (cause: unknown): ObjectModelError => {
                const [, at = ''] = Predicate.hasProperty(cause, 'stack') && Predicate.isString(cause.stack) ? cause.stack.split(`${url}:`) : [];
                return ObjectModelError.thrown(Inspectable.toStringUnknown(Predicate.hasProperty(cause, 'message') ? cause.message : cause, 0), Option.liftPredicate(Number.parseInt(at, 10), Number.isInteger))(cause);
            };
            const compile = new globalThis.Function('with (arguments[0]) { return (function () { return eval(arguments[0]); })(arguments[1]); }');
            const reachable = { __proto__: null, ...scope, resolve: flow(Specifier.parse, Effect.flatMap(this.resolve), Effect.runSync) };
            const body = yield* Effect.try({ try: (): unknown => Reflect.apply(compile, undefined, [reachable, `${code}\n//# sourceURL=${url}`]), catch: thrown }).pipe(Effect.filterOrFail(Predicate.isFunction, (value) => ObjectModelError.invalid(`code evaluates to ${typeof value}, not a body function`)()));
            const answer = yield* step(Effect.try({ try: (): unknown => Reflect.apply(body, undefined, []), catch: thrown }));
            const result = yield* Effect.tryPromise({ try: (): Promise<unknown> => Promise.resolve(answer), catch: thrown });
            return Option.fromUndefinedOr(yield* Effect.try({ try: () => encode(result, { describe: (object) => this.reference(object).pipe(Option.flatMap(Specifier.encodeReference), Option.getOrUndefined) }), catch: ObjectModelError.refused('result') }));
        });
    }

    #enter(owner: object, { kind, selector }: (typeof Specifier.fields.steps.Type)[number]) {
        const defined = Record.get<string, Kind>(this.kinds, kind);
        const unknown = { subject: kind, candidates: Option.isNone(defined) ? Record.keys(this.kinds) : [] };
        const { property = (held: object) => readProperty(held, kind.replace(/^@/v, '')), find = () => Result.fail(unknown) } = Option.getOrElse(defined, (): Kind => ({}));
        const found = selector === undefined ? Result.succeed(UndefinedOr.liftThrowable(property)(owner)) : find(owner, selector, kind);
        return Effect.fromResult(Result.filterOrFail(found, Predicate.isObjectKeyword, () => unknown));
    }

    #steps(path: Array.NonEmptyReadonlyArray<object>): Option.Option<typeof Specifier.fields.steps.Type> {
        const [value] = path;
        const typeName = String.uncapitalize(readTypeName(value));
        const held = (kind: string, { is, owner = () => this.#root, property, select = Option.none }: Kind) =>
            Option.gen(this, function* () {
                const matched = Option.liftThrowable(() => (is?.(value) ?? (property !== undefined || kind === typeName)) && owner(value))();
                const holder = yield* Option.filter(matched, (each): each is object => Predicate.isObjectKeyword(each) && !path.includes(each));
                yield* Option.filter(Option.liftThrowable(() => is !== undefined || property === undefined || property(holder) === value)(), Predicate.isTruthy);
                const steps = yield* this.#steps([holder, ...path]);
                return [...steps, { separator: '/' as const, kind, ...Record.getSomes({ selector: select(holder, value) }) }];
            });
        return value === this.#root ? Option.some([]) : Array.findFirst(Record.toEntries(this.kinds), ([kind, defined]) => held(kind, defined));
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeKey = Schema.decodeUnknownOption(Specifier.Selector.cases.Key);

const readProperty = UndefinedOr.liftThrowable((value: unknown, key: PropertyKey): unknown => (Predicate.isObjectKeyword(value) ? Reflect.get(value, key) : undefined));
const formatKey = (value: unknown): Option.Option<string> => Option.fromNullishOr(value).pipe(Option.flatMap(Option.liftThrowable((held): unknown => Reflect.apply(held.toString, held, []))), Option.filter(Predicate.isString));
const readTypeName = (value: object): string =>
    Option.getOrElse(
        Array.findFirst([['typename'], ['constructor', 'name']], (path) => Option.liftPredicate(Array.reduce(path, value, readProperty), Predicate.isString)),
        () => '',
    );

const selecting = <O extends object, T extends object, F>({ items, key, by = {}, base = 0, nested = false }: Collected<O, T, F>) => {
    const lookups: Record.ReadonlyRecord<string, ((owner: O, value: number | string) => unknown) | undefined> = by;
    const read = flow(UndefinedOr.liftThrowable(items), (collection) => {
        const count = readProperty(collection, 'length');
        const length = typeof count === 'number' && Number.isSafeInteger(count) ? count : 0;
        const item = (index: number) => (index >= 0 && index < length ? readProperty(collection, index + base) : undefined);
        return { length, item, all: Iterable.take(Iterable.makeBy(item), length) };
    });
    const scan = (path: Array.NonEmptyReadonlyArray<O>, field: string, text: string): Option.Option<unknown> =>
        Iterable.findFirst(read(path[0]).all, (each) => {
            const inner = Option.liftPredicate(each, (held): held is O => nested && Predicate.isObjectKeyword(held) && path.every((owner) => owner !== held));
            return Option.contains(formatKey(readProperty(each, field)), text) ? Option.some(each) : Option.flatMap(inner, (held) => scan([held, ...path], field, text));
        });
    return {
        find: (owner: O, selector: Selected, kind: string) =>
            Specifier.Selector.match(selector, {
                Index: ({ index }) => {
                    const { length, item } = read(owner);
                    return Result.fromNullishOr(item(index < 0 ? length + index : index), () => ({ subject: length > 0 ? `${kind} among indexes 0 to ${length - 1}` : kind }));
                },
                Key: ({ key: field, value }) => {
                    const lookup = lookups[field];
                    const found = lookup === undefined ? scan([owner], field, `${value}`) : Option.fromNullishOr(UndefinedOr.liftThrowable(lookup)(owner, value));
                    return Result.fromOption(found, () => ({ subject: kind, candidates: Array.getSomes(Iterable.map(read(owner).all, (each) => formatKey(readProperty(each, field)))) }));
                },
            }),
        select: (owner: O, value: object): Option.Option<Selected> =>
            Array.findFirst(Record.keys({ ...key?.fields }), (field) => {
                const held = readProperty(value, field);
                return Option.filter(decodeKey({ _tag: 'Key', key: field, value: Predicate.isObjectKeyword(held) ? Option.getOrUndefined(formatKey(held)) : held }), (selector) => selector.value !== '');
            }).pipe(
                Option.orElse(() =>
                    Option.map(
                        Array.findFirstIndex(read(owner).all, (each) => each === value),
                        (index) => Specifier.Selector.cases.Index.make({ index }),
                    ),
                ),
            ),
    };
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Containment };
