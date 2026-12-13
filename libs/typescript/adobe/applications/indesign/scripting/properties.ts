import { encode } from '@rasm/object-model/encode.es5';
import { ObjectModelError } from '@rasm/object-model/errors';
import { Specifier } from '@rasm/object-model/specifier';
import { SearchError } from '@rasm/search/errors';
import { UxpHost } from '@rasm/uxp/host';
import type { EventListener, FindChangeDropShadowSetting, FindChangeInnerShadowSetting, InDesignDOMObject, MenuAction } from 'adobe:indesign';
import { Array, Cause, Effect, Function, flow, identity, Match, Option, Predicate, Record, Result, Schema, SchemaAST, Struct } from 'effect';
import { InDesign } from '#/scripting/application';

// --- [TYPES] ---------------------------------------------------------------------------

type Properties<Host, Computed extends string = never> = Partial<Record.ReadonlyRecord<Extract<keyof Host, string> | Computed, unknown>>;

// --- [CONSTANTS] -----------------------------------------------------------------------

const PROPERTIES = 'properties' satisfies keyof InDesignDOMObject<unknown>;

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [ENCODING]

const isPlain = (value: unknown): value is Record.ReadonlyRecord<string, unknown> => Predicate.isObject(value) && Object.prototype.toString.call(value) === '[object Object]' && (Object.getPrototypeOf(value) ?? Object.prototype) === Object.prototype;
const encoding: Parameters<typeof encode>[1] = {
    describe: Match.type<object>().pipe(
        Match.when(InDesign.enumerator, String),
        Match.when(
            InDesign.collection,
            flow(InDesign.collect, ({ specifier, ...held }) => ({ ...held, ...Record.getSomes({ specifier }) })),
        ),
        Match.when(InDesign.domObject, flow(InDesign.referenceUnsafe, Schema.encodeOption(Specifier.Reference), Option.getOrUndefined)),
        Match.orElse(Function.constUndefined),
    ),
    replace: Match.type<object>().pipe(
        Match.when(Option.isOption, Option.getOrUndefined),
        Match.when(Result.isResult, Result.match({ onSuccess: (success) => ({ _tag: 'Success', success }), onFailure: (failure) => ({ _tag: 'Failure', failure }) })),
        Match.when(Predicate.isPromise, () => {
            throw ObjectModelError.invalid('Promise value: reads are synchronous')();
        }),
        Match.when(Schema.is(UxpHost.Entry), ({ url }) => String(url)),
        Match.when(Predicate.isError, flow(Schema.encodeOption(Schema.Defect()), Option.getOrUndefined)),
        Match.when(
            Predicate.isMap,
            Record.fromIterableWith(([name, value]) => [String(name), value] as const),
        ),
        Match.when(Predicate.isSet, Array.fromIterable),
        Match.orElse(identity),
    ),
};
const encoded = (value: unknown): unknown => encode(value, encoding);
const pickValue: (ast: SchemaAST.AST, value: unknown, skipped?: readonly PropertyKey[]) => unknown = Match.fn((...[ast, value]: Parameters<typeof pickValue>) => ({ ast, value })).pipe(
    Match.when({ ast: SchemaAST.isSuspend }, ({ ast, value }) => pickValue(ast.thunk(), value)),
    Match.when({ ast: SchemaAST.isUnion }, ({ ast, value }) =>
        pickValue(
            ast.types.find((member) =>
                SchemaAST.isObjects(member)
                    ? Predicate.isObject(value) && member.propertySignatures.every(({ name, type }) => name !== '_tag' || !SchemaAST.isLiteral(type) || (InDesign.domObject(value) && value.constructorName === type.literal))
                    : SchemaAST.isArrays(member) && (Array.isArray(value) || InDesign.collection(value)),
            ) ?? SchemaAST.unknown,
            value,
        ),
    ),
    Match.when({ ast: SchemaAST.isArrays, value: InDesign.collection }, ({ ast, value }) => pickValue(ast, value.everyItem().getElements())),
    Match.when({ ast: SchemaAST.isArrays, value: (items: unknown): items is readonly unknown[] => Array.isArray(items) }, ({ ast, value }) => Array.map(value, (item, index) => pickValue(ast.elements[index] ?? ast.rest[0] ?? SchemaAST.unknown, item))),
    Match.when({ value: InDesign.collection }, ({ value }) => value),
    Match.when({ ast: SchemaAST.isObjects, value: Predicate.isObjectOrArray }, ({ ast, value }, _ast, _value, skipped = []) =>
        Array.match(ast.propertySignatures, {
            onEmpty: () => value,
            onNonEmpty: (signatures) => {
                const reference: Record.ReadonlyRecord<string, unknown> = InDesign.domObject(value) && signatures.some(({ name }) => name === ('specifier' satisfies keyof typeof Specifier.Reference.fields)) ? InDesign.referenceUnsafe(value) : {};
                const fields = Array.filterMap(signatures, ({ name, type }) =>
                    Predicate.isString(name) && !skipped.includes(name) && !Record.has(reference, name)
                        ? Result.try((): unknown => (name === '_tag' && SchemaAST.isLiteral(type) ? type.literal : Reflect.get(value, name))).pipe(
                              Result.filterOrFail((property) => !(Predicate.isNullish(property) || InDesign.nothing(property)), Function.constVoid),
                              Result.map((property) => [name, pickValue(type, property)] as const),
                          )
                        : Result.failVoid,
                );
                return { ...reference, ...Record.fromEntries(fields) };
            },
        }),
    ),
    Match.orElse(({ value }) => value),
);
const picked = (schema: Schema.Top, value: object, skipped: readonly PropertyKey[] = []): Record.ReadonlyRecord<string, unknown> => Option.getOrElse(Option.liftPredicate(pickValue(SchemaAST.toEncoded(schema.ast), value, skipped), isPlain), Record.empty);
const isObjectModelError = Schema.is(ObjectModelError);
const read = <S extends Schema.Top>(schema: S, subject: string, value: () => unknown) =>
    Effect.try({ try: () => encoded(value()), catch: (cause) => (isObjectModelError(cause) ? cause : ObjectModelError.refused(subject)(cause)) }).pipe(Effect.flatMap(flow(Schema.decodeUnknownEffect(Schema.toCodecJson(schema)), Effect.orDie)));

// --- [READS]

const unavailable = Match.fn((object: InDesignDOMObject<unknown>, field: string, access: 'read' | 'write') => ({ object, field, access })).pipe(
    Match.when(
        {
            object: { constructorName: Match.is(...(['FindChangeDropShadowSetting', 'FindChangeInnerShadowSetting'] as const satisfies readonly (FindChangeDropShadowSetting | FindChangeInnerShadowSetting)['constructorName'][])) },
            field: Match.is(...(['angle', 'distance', 'xOffset', 'yOffset', PROPERTIES] as const satisfies readonly (keyof FindChangeDropShadowSetting & keyof FindChangeInnerShadowSetting)[])),
        },
        () => 'InDesign crashes on any read or write of it in a Find/Change shadow setting',
    ),
    Match.when({ object: InDesign.owning('handler'), field: Match.is('handler' satisfies keyof EventListener, PROPERTIES), access: 'read' }, () => 'InDesign crashes reading it once the script that added the listener ended'),
    Match.when(
        { object: (each: InDesignDOMObject<unknown>) => InDesign.owning('invoke')(each) && each.id - 26_996 in InDesign.stylisticSets, field: Match.is(...(['enabled', 'checked', PROPERTIES] as const satisfies readonly (keyof MenuAction)[])), access: 'read' },
        () => 'InDesign crashes reading it on a Stylistic Set menu action',
    ),
    Match.option,
);

// --- [WRITES]

const member = Effect.fnUntraced(function* (kind: string, name: string) {
    const { members, isEnumeration, declared } = yield* InDesign;
    const known = yield* Effect.fromOption(Option.liftPredicate(kind, isEnumeration), () => SearchError.of({ subject: 'enumeration', query: Option.some(kind), candidates: Record.keys(declared.enumerations) }));
    return yield* SearchError.single(members(known), { subject: `${kind} member`, query: Option.some(name), names: (each) => [each.toString()] });
});
const decode = (target: unknown, named: readonly string[]): ((value: unknown) => Effect.Effect<unknown, SearchError, InDesign>) =>
    Match.type<unknown>().pipe(
        Match.when(
            (value: unknown): value is string => Predicate.isString(value) && Array.isReadonlyArrayNonEmpty(named),
            (text) =>
                Effect.forEach(
                    named,
                    Effect.fnUntraced(function* (kind: string) {
                        const host = yield* InDesign;
                        return yield* host.isEnumeration(kind)
                            ? member(kind, text)
                            : Effect.fromOption(InDesign.owner(target)).pipe(
                                  Effect.catch(() => InDesign.current),
                                  Effect.option,
                                  Effect.map(Option.flatMap((owner) => Array.findFirst(['array', 'collection'] as const, (holder) => Record.findFirst(host.declaration(owner.constructorName).fields, (field) => Option.contains(field[holder], kind))).pipe(Option.map(([key]): unknown => Reflect.get(owner, key))))),
                                  Effect.map(Option.map((held) => SearchError.single((InDesign.collection(held) ? held.everyItem().getElements() : Array.ensure(held)).filter(InDesign.named), { subject: kind, query: Option.some(text), names: (each) => [each.toSpecifier(), each.name] }))),
                                  Effect.flatMap(Effect.transposeOption),
                                  Effect.map(Option.getOrElse(Function.constant(text))),
                              );
                    }, Effect.flip),
                ).pipe(
                    Effect.map((missed) => SearchError.of({ subject: missed.map(({ subject }) => subject).join(' or '), query: Option.some(text), candidates: missed.flatMap(({ candidates }) => candidates) })),
                    Effect.flip,
                ),
        ),
        Match.when(Array.isArray, (items) => Effect.forEach(items, decode(target, named))),
        Match.when(isPlain, (values) => Effect.all(Record.map(values, decode(target, [])))),
        Match.orElse(Effect.succeed),
    );
const accumulate = <A, B, E, R>(items: Iterable<A>, run: (item: A) => Effect.Effect<B, E, R>) => Effect.validate(items, flow(run, Effect.sandbox)).pipe(Effect.catch((error) => Effect.failCause(Cause.fromReasons(error.flatMap(Struct.get('reasons'))))));
const decodeWrites = Effect.fnUntraced(function* (target: InDesignDOMObject<unknown>, values: Record.ReadonlyRecord<string, unknown>): Effect.fn.Return<readonly (readonly [string, Effect.Effect<unknown, ObjectModelError>])[], ObjectModelError | SearchError, InDesign> {
    const { fields } = (yield* InDesign).declaration(target.constructorName);
    const specifier = target.toSpecifier();
    return yield* accumulate(
        Record.toEntries(values),
        Effect.fnUntraced(function* ([field, value]: readonly [string, unknown]) {
            const refused = ObjectModelError.refused(`${specifier} ${field}`);
            yield* Predicate.hasProperty(target, field) ? Effect.void : SearchError.of({ subject: `field of ${specifier}`, query: Option.some(field), candidates: Record.keys(fields) });
            yield* unavailable(target, field, isPlain(value) ? 'read' : 'write').pipe(Option.map(refused), Effect.transposeOption);
            const held: unknown = isPlain(value) ? yield* Effect.try({ try: (): unknown => Reflect.get(target, field), catch: refused }) : undefined;
            return yield* isPlain(value) && InDesign.domObject(held)
                ? Effect.map(
                      decodeWrites(held, value),
                      Array.map(([name, write]) => [`${field}.${name}`, write] as const),
                  )
                : Effect.map(decode(target, Option.match(Record.get(fields, field), { onNone: Array.empty<string>, onSome: Struct.get('classes') }))(value), (native) => [[field, Effect.try({ try: () => Object.assign(target, { [field]: native }), catch: refused })] as const]);
        }),
    ).pipe(Effect.map(Array.flatten));
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const decodeOptionalString = Schema.decodeUnknownEffect(Schema.OptionFromNullOr(Schema.String));
const Properties = {
    encoded,
    read,
    pick: <S extends Schema.Top>(schema: S, object: InDesignDOMObject<unknown>, supplied: () => Record.ReadonlyRecord<string, unknown> = Record.empty) =>
        read(
            schema,
            object.toSpecifier(),
            flow(supplied, (given) => ({ ...picked(schema, object, Record.keys(given)), ...given })),
        ),
    picked,
    all: Effect.fnUntraced(function* (object: InDesignDOMObject<unknown>) {
        const { fields } = (yield* InDesign).declaration(object.constructorName);
        const specifier = object.toSpecifier();
        return yield* Option.match(unavailable(object, PROPERTIES, 'read'), {
            onNone: () => Effect.try({ try: (): Record.ReadonlyRecord<string, unknown> => object.properties, catch: ObjectModelError.refused(`${specifier} ${PROPERTIES}`) }),
            onSome: () =>
                Effect.all(Record.filterMap(fields, ({ collection }, name) => (Option.isSome(collection) || Option.isSome(unavailable(object, name, 'read')) ? Result.failVoid : Result.succeed(Effect.try({ try: (): unknown => Reflect.get(object, name), catch: ObjectModelError.refused(`${specifier} ${name}`) }))))),
        });
    }),
    saved: (object: InDesignDOMObject<unknown>) =>
        InDesign.useSync(({ declaration }) =>
            Record.filterMap(declaration(object.constructorName).fields, ({ settable }, name) =>
                settable && name !== PROPERTIES && Option.isNone(unavailable(object, name, 'read')) ? Result.try((): unknown => Reflect.get(object, name)).pipe(Result.filterOrFail(Predicate.not(InDesign.nothing), Function.constVoid)) : Result.failVoid,
            ),
        ),
    file: (owner: InDesignDOMObject<unknown>, field: string) =>
        InDesign.use(({ app, ScriptLanguage }) => Effect.try({ try: (): unknown => app.doScript('var value = resolve(arguments[0])[arguments[1]]; value === null ? null : value.fsName', ScriptLanguage.JAVASCRIPT, [owner.toSpecifier(), field]), catch: ObjectModelError.refused(`${owner.toSpecifier()} ${field}`) })).pipe(
            Effect.flatMap(flow(decodeOptionalString, Effect.orDie)),
        ),
    unavailable,
    member,
    decode,
    write: Function.dual<
        (values: Record.ReadonlyRecord<string, unknown>) => (target: InDesignDOMObject<unknown>) => Effect.Effect<Effect.Effect<readonly string[], ObjectModelError>, ObjectModelError | SearchError, InDesign>,
        (target: InDesignDOMObject<unknown>, values: Record.ReadonlyRecord<string, unknown>) => Effect.Effect<Effect.Effect<readonly string[], ObjectModelError>, ObjectModelError | SearchError, InDesign>
    >(2, (target, values) => Effect.map(decodeWrites(target, values), (writes) => accumulate(writes, ([name, written]) => Effect.as(written, name)))),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Properties };
