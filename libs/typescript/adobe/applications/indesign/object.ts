import { ObjectModelError } from '@rasm/object-model/errors';
import { SearchError } from '@rasm/search/errors';
import { lookup } from '@rasm/search/lookup';
import type { Document, EventListener, FindChangeDropShadowSetting, FindChangeInnerShadowSetting, InDesignDOMObject, MenuAction } from 'adobe:indesign';
import { Array, Cause, Data, Effect, Function, flow, Match, Option, Predicate, Record, Result, Schema, Struct } from 'effect';
import { InDesign } from '#/application';
import { Fields } from '#/fields';

// --- [VALUES] --------------------------------------------------------------------------

const PROPERTIES = 'properties' satisfies keyof InDesignDOMObject<unknown>;

// --- [TYPES] ---------------------------------------------------------------------------

class InDesignObject extends Data.Class<{ readonly object: InDesignDOMObject<unknown> }> {
    get reference() {
        return Effect.try({ try: () => Fields.reference(this.object), catch: ObjectModelError.refused('object reference') });
    }

    get document() {
        return Array.findFirst([this.object, ...this.ancestors()], InDesign.is.Document);
    }

    // --- [READS]

    ancestors(link: 'basedOn' | 'parent' = 'parent'): readonly InDesignDOMObject<unknown>[] {
        return Array.unfold(Reflect.get(this.object, link), (ancestor: unknown) =>
            Option.map(
                Option.liftPredicate(ancestor, (value): value is InDesignDOMObject<unknown> => InDesign.is.Object(value) && !InDesign.is.Application(value)),
                (object) => [object, Reflect.get(object, link)] as const,
            ),
        );
    }

    crashReason(field: string, access: 'read' | 'write') {
        return findCrash({ object: this.object, field, access });
    }

    read<S extends Schema.Top, E = never, R = never>(schema: S, compute?: (object: InDesignDOMObject<unknown>) => Record.ReadonlyRecord<string, Effect.Effect<unknown, E, R>>) {
        return Fields.read(schema, this.object.toSpecifier(), () => this.object, compute);
    }

    property(field: string) {
        const refusal = (cause: unknown) => ObjectModelError.refused(`${this.object.toSpecifier()} ${field}`)(cause);
        return Option.match(this.crashReason(field, 'read'), { onSome: (reason) => Effect.fail(refusal(reason)), onNone: () => Effect.try({ try: (): unknown => Reflect.get(this.object, field), catch: refusal }) });
    }

    properties() {
        const { object } = this;
        const specifier = object.toSpecifier();
        return Option.match(this.crashReason(PROPERTIES, 'read'), {
            onNone: () => Effect.try({ try: (): Record.ReadonlyRecord<string, unknown> => object.properties, catch: ObjectModelError.refused(`${specifier} ${PROPERTIES}`) }),
            onSome: () =>
                Effect.flatMap(InDesign.declaration(object.constructorName), ({ fields }) =>
                    Effect.all(Record.filterMap(fields, ({ collection }, name) => (Option.isSome(collection) || Option.isSome(this.crashReason(name, 'read')) ? Result.failVoid : Result.succeed(Effect.try({ try: (): unknown => Reflect.get(object, name), catch: ObjectModelError.refused(`${specifier} ${name}`) }))))),
                ),
        });
    }

    snapshot() {
        return Effect.map(
            InDesign.declaration(this.object.constructorName),
            flow(
                Struct.get('fields'),
                Record.filterMap(({ setter }, name) => (Option.isSome(setter) && name !== PROPERTIES && Option.isNone(this.crashReason(name, 'read')) ? Result.try((): unknown => Reflect.get(this.object, name)).pipe(Result.filterOrFail(Predicate.not(InDesign.isNothing), Function.constVoid)) : Result.failVoid)),
            ),
        );
    }

    filePath(field: string) {
        const specifier = this.object.toSpecifier();
        return InDesign.use(({ app, ScriptLanguage }) => Effect.try({ try: (): unknown => app.doScript('var value = resolve(arguments[0])[arguments[1]]; value === null ? null : value.fsName', ScriptLanguage.JAVASCRIPT, [specifier, field]), catch: ObjectModelError.refused(`${specifier} ${field}`) })).pipe(
            Effect.flatMap(flow(decodeOptionalString, Effect.orDie)),
        );
    }

    // --- [WRITES]

    prepare(values: Record.ReadonlyRecord<string, unknown>) {
        return Effect.map(planWrites(this, values), (writes) => validateAll(writes, ([name, write]) => Effect.as(write, name)));
    }

    write(values: Record.ReadonlyRecord<string, unknown>) {
        return Effect.flatten(this.prepare(values));
    }

    prepareCall(method: string, args: readonly unknown[] = [], { collection, properties }: { readonly collection?: string | undefined; readonly properties?: Record.ReadonlyRecord<string, unknown> | undefined } = {}) {
        const preparation = Effect.gen({ self: this }, function* () {
            const receiver = collection === undefined ? this.object : yield* this.#collection(collection);
            const kind = receiver.constructorName;
            const { methods } = yield* InDesign.declaration(kind);
            const refusal = ObjectModelError.refused(`${kind} ${method}`);
            const callable = yield* Effect.try({ try: (): unknown => Reflect.get(receiver, method), catch: refusal }).pipe(Effect.filterOrFail(Predicate.isFunction, () => SearchError.from({ _tag: 'Missing' }, `method of ${kind}`, { query: method, candidates: Record.keys(methods) })()));
            const parameters = Option.getOrElse(Record.get(methods, method), Array.empty<readonly string[]>);
            const decoded = yield* Effect.forEach(args, (value, index) => this.decode(value, parameters[index] ?? []));
            return { callable, receiver, decoded, refusal, kind };
        });
        return Effect.map(preparation, ({ callable, receiver, decoded, refusal, kind }) => {
            const call = Effect.try({ try: (): unknown => Reflect.apply(callable, receiver, decoded), catch: refusal });
            return properties === undefined
                ? call
                : Effect.tap(
                      call,
                      flow(
                          Array.ensure<unknown>,
                          Array.findFirst(InDesign.is.Object),
                          Effect.fromOption(() => ObjectModelError.invalid(`${kind} ${method} returned no object for properties`)()),
                          Effect.flatMap((returned) => new InDesignObject({ object: returned }).write(properties)),
                      ),
                  );
        });
    }

    decode(value: unknown, classes: readonly string[]): Effect.Effect<unknown, SearchError, InDesign> {
        return Match.value(value).pipe(
            Match.when(
                (text: unknown): text is string => Predicate.isString(text) && Array.isReadonlyArrayNonEmpty(classes),
                (text) =>
                    Effect.partition(classes, (kind) => this.#resolveName(kind, text)).pipe(
                        Effect.flatMap(([[native], failures]) => (native === undefined ? SearchError.from({ _tag: 'Missing' }, failures.map(({ subject }) => subject).join(' or '), { query: text, candidates: failures.flatMap(({ candidates }) => candidates) })() : Effect.succeed(native))),
                    ),
            ),
            Match.when(Array.isArray, (items: readonly unknown[]): Effect.Effect<unknown, SearchError, InDesign> => Effect.forEach(items, (item) => this.decode(item, classes))),
            Match.when(Fields.isRecord, (values): Effect.Effect<unknown, SearchError, InDesign> => Effect.all(Record.map(values, (each) => this.decode(each, [])))),
            Match.orElse((native): Effect.Effect<unknown, SearchError, InDesign> => Effect.succeed(native)),
        );
    }

    #collection(field: string) {
        const { object } = this;
        const specifier = object.toSpecifier();
        return Effect.filterOrElse(this.property(field), InDesign.is.Collection, () =>
            Effect.flatMap(InDesign.declaration(object.constructorName), ({ fields }) => SearchError.from({ _tag: 'Missing' }, `collection of ${specifier}`, { query: field, candidates: Record.keys(Record.filter(fields, ({ collection }) => Option.isSome(collection))) })()),
        );
    }

    #resolveName(kind: string, text: string): Effect.Effect<unknown, SearchError, InDesign> {
        const document = Option.match(this.document, { onNone: () => Effect.option(InDesign.currentDocument), onSome: Effect.succeedSome });
        const lookupNamed = (items: readonly unknown[]) => lookup(items.filter(InDesign.is.Named), { subject: kind, name: text, names: (each) => [each.toSpecifier(), each.name] });
        const findIn = Effect.fnUntraced(function* (owner: Document) {
            const { fields } = yield* InDesign.declaration(owner.constructorName);
            const read = (field: string) => Option.match(Option.liftThrowable((): unknown => Reflect.get(owner, field))(), { onNone: Array.empty<unknown>, onSome: (items): readonly unknown[] => (InDesign.is.Collection(items) ? items.everyItem().getElements() : Array.ensure(items)) });
            const own = Record.findFirst(fields, ({ array, collection }) => Option.contains(collection, kind) || Option.exists(array, (classes) => classes.length === 1 && classes.includes(kind)));
            const mixed = Effect.sync(() =>
                Array.map(Record.keys(Record.filter(fields, ({ array }) => Option.exists(array, (classes) => classes.length > 1))), (field) => read(field).filter((item) => InDesign.is.Object(item) && item.constructorName === kind)).reduce(
                    (longest, list) => (list.length > longest.length ? list : longest),
                    Array.empty<unknown>(),
                ),
            );
            return yield* Option.match(own, { onNone: (): Effect.Effect<unknown, SearchError> => Effect.succeed(text), onSome: ([field]) => lookupNamed(read(field)).pipe(Effect.catch((error) => Effect.flatMap(mixed, Array.match({ onEmpty: () => Effect.fail(error), onNonEmpty: lookupNamed })))) });
        });
        const findNamed = Effect.flatMap(document, Option.match({ onNone: (): Effect.Effect<unknown, SearchError, InDesign> => Effect.succeed(text), onSome: findIn }));
        return Effect.flatMap(InDesign.use(Struct.get('model')), ({ enumerations }): Effect.Effect<unknown, SearchError, InDesign> => (Record.has(enumerations, kind) ? InDesign.enumerator(kind, text) : findNamed));
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const findCrash = Match.type<{ readonly object: InDesignDOMObject<unknown>; readonly field: string; readonly access: 'read' | 'write' }>().pipe(
    Match.when(
        {
            object: { constructorName: Match.is(...(['FindChangeDropShadowSetting', 'FindChangeInnerShadowSetting'] as const satisfies readonly (FindChangeDropShadowSetting | FindChangeInnerShadowSetting)['constructorName'][])) },
            field: Match.is(...(['angle', 'distance', 'xOffset', 'yOffset', PROPERTIES] as const satisfies readonly (keyof FindChangeDropShadowSetting & keyof FindChangeInnerShadowSetting)[])),
        },
        () => 'InDesign crashes on any read or write of it in a Find/Change shadow setting',
    ),
    Match.when({ object: InDesign.is.EventListener, field: Match.is('handler' satisfies keyof EventListener, PROPERTIES), access: 'read' }, () => 'InDesign crashes reading it once the script that added the listener ended'),
    Match.when(
        { object: (each: InDesignDOMObject<unknown>) => InDesign.is.MenuAction(each) && each.id >= 26_996 && each.id <= 27_015, field: Match.is(...(['enabled', 'checked', PROPERTIES] as const satisfies readonly (keyof MenuAction)[])), access: 'read' },
        () => 'InDesign crashes reading it on a Stylistic Set menu action',
    ),
    Match.option,
);

const decodeOptionalString = Schema.decodeUnknownEffect(Schema.OptionFromNullOr(Schema.String));

const validateAll = <A, B, E, R>(items: Iterable<A>, run: (item: A) => Effect.Effect<B, E, R>) => Effect.validate(items, flow(run, Effect.sandbox)).pipe(Effect.catch((error) => Effect.failCause(Cause.fromReasons(error.flatMap(Struct.get('reasons'))))));

const planWrites = Effect.fnUntraced(function* (target: InDesignObject, values: Record.ReadonlyRecord<string, unknown>): Effect.fn.Return<readonly (readonly [string, Effect.Effect<unknown, ObjectModelError>])[], ObjectModelError | SearchError, InDesign> {
    const { object } = target;
    const { fields } = yield* InDesign.declaration(object.constructorName);
    const specifier = object.toSpecifier();
    return yield* validateAll(
        Record.toEntries(values),
        Effect.fnUntraced(function* ([field, value]: readonly [string, unknown]) {
            const refusal = ObjectModelError.refused(`${specifier} ${field}`);
            yield* Predicate.hasProperty(object, field) ? Effect.void : SearchError.from({ _tag: 'Missing' }, `field of ${specifier}`, { query: field, candidates: Record.keys(fields) })();
            const nested = Fields.isRecord(value);
            const current = yield* nested ? target.property(field) : target.crashReason(field, 'write').pipe(Option.map(refusal), Effect.transposeOption, Effect.asVoid);
            return yield* nested && InDesign.is.Object(current)
                ? Effect.map(
                      planWrites(new InDesignObject({ object: current }), value),
                      Array.map(([name, write]) => [`${field}.${name}`, write] as const),
                  )
                : Effect.map(target.decode(value, Record.get(fields, field).pipe(Option.flatMap(Struct.get('setter')), Option.getOrElse(Array.empty<string>))), (decoded) => [[field, Effect.try({ try: () => Object.assign(object, { [field]: decoded }), catch: refusal })] as const]);
        }),
    ).pipe(Effect.map(Array.flatten));
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { InDesignObject };
