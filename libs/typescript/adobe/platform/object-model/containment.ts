import { SearchError } from '@rasm/search/errors';
import { Array, Effect, Exit, Fiber, Function, flow, Inspectable, Iterable, Option, Predicate, Random, Record, Scheduler, Schema, String, Struct, UndefinedOr } from 'effect';
import { encode } from '#/encode.es5';
import { ObjectModelError } from '#/errors';
import { Specifier } from '#/specifier';

// --- [TYPES] ---------------------------------------------------------------------------

type Selector = typeof Specifier.Selector.Type;
type Kind = { is?(value: object): boolean; owner?(value: object): unknown; property?(owner: object): unknown; find?(owner: object, selector: Selector, kind: string): Effect.Effect<object, Miss>; select?(owner: object, value: object): Option.Option<Selector> };

interface Collection<O extends object, T extends object, K extends string> {
    items(owner: O): ArrayLike<T> | { readonly length: number } | null | undefined | PromiseLike<ArrayLike<T> | null | undefined>;
    readonly key?: Readonly<Record<K, (value: T) => unknown>>;
    readonly by?: Readonly<Partial<Record<NoInfer<K>, (owner: O, value: number | string) => unknown>>>;
    readonly base?: number;
    readonly nested?: boolean;
}

interface Miss {
    readonly subject: string;
    readonly candidates?: readonly string[];
}

class Containment<const Name extends string = string> {
    static readonly kind = <O extends object, T extends object, K extends string = never>(definition: { readonly is?: (value: object) => value is T; owner?(value: NoInfer<T>): unknown } & (Collection<O, T, K> | { property(owner: O): T | null | undefined | PromiseLike<T | null | undefined> })): Kind =>
        'items' in definition ? { ...definition, ...selectFrom(definition) } : definition;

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
            const toThrownError = (cause: unknown): ObjectModelError => {
                const [, line = ''] = Predicate.hasProperty(cause, 'stack') && Predicate.isString(cause.stack) ? cause.stack.split(`${url}:`) : [];
                return ObjectModelError.thrown(Inspectable.toStringUnknown(Predicate.hasProperty(cause, 'message') ? cause.message : cause, 0), Option.liftPredicate(Number.parseInt(line, 10), Number.isInteger))(cause);
            };
            const compile = new globalThis.Function('with (arguments[0]) { return (function () { return eval(arguments[0]); })(arguments[1]); }');
            const globals = { __proto__: null, ...scope, resolve: flow(Specifier.parse, Effect.flatMap(this.resolve), runNow) };
            const body = yield* Effect.try({ try: (): unknown => Reflect.apply(compile, undefined, [globals, `${code}\n//# sourceURL=${url}`]), catch: toThrownError }).pipe(Effect.filterOrFail(Predicate.isFunction, (value) => ObjectModelError.invalid(`code evaluates to ${typeof value}, not a body function`)()));
            const returnValue = yield* step(Effect.try({ try: (): unknown => Reflect.apply(body, undefined, []), catch: toThrownError }));
            const result = yield* Effect.tryPromise({ try: (): Promise<unknown> => Promise.resolve(returnValue), catch: toThrownError });
            return Option.fromUndefinedOr(yield* Effect.try({ try: () => encode(result, { describe: (object) => this.reference(object).pipe(Option.flatMap(Specifier.encodeReference), Option.getOrUndefined) }), catch: ObjectModelError.refused('result') }));
        });
    }

    #enter(owner: object, { kind, selector }: (typeof Specifier.fields.steps.Type)[number]) {
        const definition = Record.get<string, Kind>(this.kinds, kind);
        const unknownKind = { subject: kind, candidates: Option.isNone(definition) ? Record.keys(this.kinds) : [] };
        const { property = (value: object) => readProperty(value, kind.replace(/^@/v, '')), find = () => Effect.fail(unknownKind) } = Option.getOrElse(definition, (): Kind => ({}));
        return Effect.filterOrFail(selector === undefined ? readHost(() => property(owner)) : find(owner, selector, kind), Predicate.isObjectKeyword, () => unknownKind);
    }

    #steps(path: Array.NonEmptyReadonlyArray<object>): Option.Option<typeof Specifier.fields.steps.Type> {
        const [value] = path;
        const typeName = String.uncapitalize(readTypeName(value));
        const stepsThrough = (kind: string, { is, owner: ownerOf = () => this.#root, property, select }: Kind) =>
            Option.gen(this, function* () {
                const ownerValue = Option.liftThrowable(() => (is?.(value) ?? (property !== undefined || kind === typeName)) && ownerOf(value))();
                const owner = yield* Option.filter(ownerValue, (candidate): candidate is object => Predicate.isObjectKeyword(candidate) && !path.includes(candidate));
                yield* Option.filter(Option.liftThrowable(() => is !== undefined || property === undefined || property(owner) === value)(), Predicate.isTruthy);
                const steps = yield* this.#steps([owner, ...path]);
                const selectorField = select === undefined ? {} : { selector: yield* select(owner, value) };
                return [...steps, { separator: '/' as const, kind, ...selectorField }];
            });
        return value === this.#root ? Option.some([]) : Array.findFirst(Record.toEntries(this.kinds), ([kind, definition]) => stepsThrough(kind, definition));
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const readProperty = UndefinedOr.liftThrowable((value: unknown, key: PropertyKey): unknown => (Predicate.isObjectKeyword(value) ? Reflect.get(value, key) : undefined));

const readTypeName = (value: object): string =>
    Option.getOrElse(
        Array.findFirst([['typename'], ['constructor', 'name']], (path) => Option.liftPredicate(Array.reduce(path, value, readProperty), Predicate.isString)),
        () => '',
    );

const readHost = <A>(read: () => A | PromiseLike<A>): Effect.Effect<A | undefined> =>
    Effect.suspend(() => {
        const value = UndefinedOr.liftThrowable(read)();
        return Predicate.isPromiseLike(value) ? Effect.orElseSucceed(Effect.tryPromise({ try: () => value, catch: ObjectModelError.refused('host promise') }), Function.constUndefined) : Effect.succeed(value);
    });

const runNow = <A, E>(effect: Effect.Effect<A, E>): A | Promise<A> => {
    const fiber = Effect.runFork(effect, { scheduler: new Scheduler.MixedScheduler('sync') });
    fiber.currentDispatcher.flush();
    return UndefinedOr.match(fiber.pollUnsafe(), { onDefined: (exit): A | Promise<A> => Effect.runSync(exit), onUndefined: () => Effect.runPromise(Fiber.join(fiber)) });
};

const decodeKey = Schema.decodeUnknownOption(Specifier.Selector.cases.Key);
const formatKey = (value: unknown): Option.Option<string> => Option.fromNullishOr(value).pipe(Option.flatMap(Option.liftThrowable((present): unknown => Reflect.apply(present.toString, present, []))), Option.filter(Predicate.isString));

const selectFrom = <O extends object, T extends object, K extends string>({ items, key, by, base = 0, nested = false }: Collection<O, T, K>) => {
    const readers: Record.ReadonlyRecord<string, (value: T) => unknown> = { ...key };
    const lookups: Record.ReadonlyRecord<string, ((owner: O, value: number | string) => unknown) | undefined> = { ...by };
    const list = (owner: O) =>
        Effect.map(
            readHost(() => items(owner)),
            (collection) => {
                const elements: ArrayLike<T> = collection ?? [];
                const size = UndefinedOr.liftThrowable(() => elements.length)() ?? 0;
                const length = Number.isSafeInteger(size) && size > 0 ? size : 0;
                const at = UndefinedOr.liftThrowable((index: number) => elements[index + base]);
                const item = (index: number) => (index >= 0 && index < length ? at(index) : undefined);
                return { length, item, all: Iterable.take(Iterable.makeBy(item), length) };
            },
        );
    const findByKey = (owner: O, field: string, value: number | string, subject: string) => {
        const read = UndefinedOr.liftThrowable(Option.getOrElse(Record.get(readers, field), () => (item: T) => readProperty(item, field)));
        const lookup = Option.getOrUndefined(Record.get(lookups, field));
        const text = `${value}`;
        const scan = (path: Array.NonEmptyReadonlyArray<O>): Effect.Effect<object, Miss> =>
            Effect.flatMap(list(path[0]), ({ length, item }) => {
                const rows = Array.unfold(0, (next) =>
                    Option.map(
                        Option.liftPredicate(next, (index) => index < length),
                        (index) => {
                            const candidate = item(index);
                            const name = formatKey(UndefinedOr.map(candidate, read));
                            const found = lookup === undefined && Option.contains(name, text);
                            return [{ candidate, name, found }, found ? length : index + 1] as const;
                        },
                    ),
                );
                const last = rows.at(-1);
                const owners = nested && lookup === undefined ? Iterable.filter(Iterable.map(rows, Struct.get('candidate')), (each): each is O & T => Predicate.isObjectKeyword(each) && path.every((ancestor) => !Object.is(ancestor, each))) : [];
                return last?.found === true && last.candidate !== undefined
                    ? Effect.succeed(last.candidate)
                    : Effect.findFirstFilter(owners, (child) => Effect.result(scan([child, ...path]))).pipe(Effect.flatMap(Effect.fromOption(() => ({ subject, candidates: path.length === 1 ? Array.getSomes(Iterable.map(rows, Struct.get('name'))) : [] }))));
            });
        return lookup === undefined
            ? scan([owner])
            : Effect.filterOrElse(
                  readHost(() => lookup(owner, value)),
                  Predicate.isObjectKeyword,
                  () => scan([owner]),
              );
    };
    return {
        find: (owner: O, selector: Selector, kind: string): Effect.Effect<object, Miss> =>
            Specifier.Selector.match(selector, {
                Index: ({ index }): Effect.Effect<object, Miss> => Effect.flatMap(list(owner), ({ length, item }) => Effect.fromOption(Option.fromNullishOr(item(index < 0 ? length + index : index)), () => ({ subject: length > 0 ? `${kind} among indexes 0 to ${length - 1}` : kind }))),
                Key: ({ key: field, value }) => findByKey(owner, field, value, kind),
            }),
        select: (owner: O, value: T): Option.Option<Selector> =>
            Array.findFirst(Record.toEntries(readers), ([field, read]) => {
                const fieldValue = UndefinedOr.liftThrowable(read)(value);
                return Option.filter(decodeKey({ _tag: 'Key', key: field, value: Predicate.isObjectKeyword(fieldValue) ? Option.getOrUndefined(formatKey(fieldValue)) : fieldValue }), (selector) => selector.value !== '');
            }).pipe(
                Option.orElse(() =>
                    Exit.getSuccess(Effect.runSyncExit(list(owner))).pipe(
                        Option.flatMap(({ all }) => Array.findFirstIndex(all, (each) => each === value)),
                        Option.map((index) => Specifier.Selector.cases.Index.make({ index })),
                    ),
                ),
            ),
    };
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Containment };
