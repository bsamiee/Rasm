import { encode } from '@rasm/object-model/encode.es5';
import { ObjectModelError } from '@rasm/object-model/errors';
import { Specifier } from '@rasm/object-model/specifier';
import { SearchError } from '@rasm/search/errors';
import { UxpHost } from '@rasm/uxp/host';
import type { EventListener, FindChangeDropShadowSetting, FindChangeInnerShadowSetting, InDesignDOMObject, MenuAction } from 'adobe:indesign';
import { Array, Cause, Effect, Function, flow, identity, Match, Number, Option, Predicate, Record, Result, Schema, SchemaAST, Struct } from 'effect';
import { InDesign } from '#/scripting/application';

// --- [TYPES] ---------------------------------------------------------------------------

type Properties<Host, Computed extends string = never> = Partial<Record.ReadonlyRecord<Extract<keyof Host, string> | Computed, unknown>>;
type Failure = ObjectModelError | SearchError | Schema.SchemaError;

// --- [CONSTANTS] -----------------------------------------------------------------------

const PROPERTIES = 'properties' satisfies keyof InDesignDOMObject<unknown>;
const STYLISTIC_SET_ACTIONS = { minimum: 26_996, maximum: 26_996 + InDesign.stylisticSets.length - 1 };

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [ENCODING]

const isPlain = (value: unknown): value is Record.ReadonlyRecord<string, unknown> => Predicate.isObject(value) && Object.prototype.toString.call(value) === '[object Object]' && (Object.getPrototypeOf(value) ?? Object.prototype) === Object.prototype;
const encoding: Parameters<typeof encode>[1] = {
    describe: Match.type<object>().pipe(
        Match.when(InDesign.enumerator, String),
        Match.when(InDesign.collection, (value) => {
            const { specifier, ...held } = InDesign.collect(value);
            return { ...held, ...Record.getSomes({ specifier }) };
        }),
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
const pickValue = (ast: SchemaAST.AST, value: unknown, skipped: readonly PropertyKey[] = []): unknown =>
    Match.value(ast).pipe(
        Match.when(SchemaAST.isSuspend, (node) => pickValue(node.thunk(), value)),
        Match.when(SchemaAST.isUnion, (node) =>
            Option.match(
                Array.findFirst(node.types, (member) =>
                    SchemaAST.isObjects(member)
                        ? Predicate.isObject(value) &&
                          !Array.isArray(value) &&
                          Option.match(
                              Array.findFirst(member.propertySignatures, ({ name, type }) => (name === '_tag' && SchemaAST.isLiteral(type) ? Option.some(type.literal) : Option.none())),
                              { onNone: () => true, onSome: (tag) => InDesign.domObject(value) && value.constructorName === tag },
                          )
                        : SchemaAST.isArrays(member) && (Array.isArray(value) || InDesign.collection(value)),
                ),
                { onNone: () => value, onSome: (member) => pickValue(member, value) },
            ),
        ),
        Match.when(SchemaAST.isArrays, (node) => {
            const items: unknown = InDesign.collection(value) ? value.everyItem().getElements() : value;
            return Array.isArray(items)
                ? items.map((item: unknown, index) =>
                      pickValue(
                          Array.get(node.elements, index).pipe(
                              Option.orElse(() => Array.head(node.rest)),
                              Option.getOrElse(() => Schema.Unknown.ast),
                          ),
                          item,
                      ),
                  )
                : value;
        }),
        Match.when(SchemaAST.isObjects, (node) => {
            if (!(Predicate.isObjectOrArray(value) && !InDesign.collection(value) && Array.isReadonlyArrayNonEmpty(node.propertySignatures))) {
                return value;
            }
            const isReferenced = InDesign.domObject(value) && node.propertySignatures.some(({ name }) => name === ('specifier' satisfies keyof typeof Specifier.Reference.fields));
            const fields = Array.map(node.propertySignatures, ({ name, type }) =>
                name === '_tag' && SchemaAST.isLiteral(type)
                    ? Option.some(['_tag', type.literal] as const)
                    : Option.liftPredicate(name, (field): field is string => Predicate.isString(field) && !(skipped.includes(field) || (isReferenced && Array.contains(Struct.keys(Specifier.Reference.fields), field)))).pipe(
                          Option.bindTo('field'),
                          Option.bind('property', ({ field }) => Option.liftThrowable(Reflect.get)(value, field)),
                          Option.filter(({ property }) => !(Predicate.isNullish(property) || InDesign.nothing(property))),
                          Option.map(({ field, property }) => [field, pickValue(type, property)] as const),
                      ),
            );
            return { ...(isReferenced ? InDesign.referenceUnsafe(value) : {}), ...Record.fromEntries(Array.getSomes(fields)) };
        }),
        Match.orElse(() => value),
    );
const picked = (schema: Schema.Top, value: object, skipped: readonly PropertyKey[] = []): Record.ReadonlyRecord<string, unknown> => Option.getOrElse(Option.liftPredicate(pickValue(SchemaAST.toEncoded(schema.ast), value, skipped), isPlain), Record.empty);
const read = <S extends Schema.Top>(schema: S, subject: string, value: () => unknown) =>
    Effect.try({ try: () => encoded(value()), catch: (cause) => (Schema.is(ObjectModelError)(cause) ? cause : ObjectModelError.refused(subject)(cause)) }).pipe(Effect.flatMap(flow(Schema.decodeUnknownEffect(Schema.toCodecJson(schema)), Effect.orDie)));
const pick = <S extends Schema.Top>(schema: S, object: InDesignDOMObject<unknown>, supplied: () => Record.ReadonlyRecord<string, unknown> = Record.empty) =>
    read(schema, object.toSpecifier(), () => {
        const given = supplied();
        return { ...picked(schema, object, Record.keys(given)), ...given };
    });

// --- [READS]

const unavailable = (object: InDesignDOMObject<unknown>, field: string, writing: boolean): Option.Option<string> =>
    Match.value({ object, field, writing }).pipe(
        Match.when(
            {
                object: { constructorName: Match.is(...(['FindChangeDropShadowSetting', 'FindChangeInnerShadowSetting'] as const satisfies readonly (FindChangeDropShadowSetting | FindChangeInnerShadowSetting)['constructorName'][])) },
                field: Match.is(...(['angle', 'distance', 'xOffset', 'yOffset', PROPERTIES] as const satisfies readonly (keyof FindChangeDropShadowSetting & keyof FindChangeInnerShadowSetting)[])),
            },
            () => 'InDesign crashes on any read or write of it in a Find/Change shadow setting',
        ),
        Match.when({ object: InDesign.owning('handler'), field: Match.is('handler' satisfies keyof EventListener, PROPERTIES), writing: false }, () => 'InDesign crashes reading it once the script that added the listener ended'),
        Match.when(
            { object: (each: InDesignDOMObject<unknown>) => InDesign.owning('invoke')(each) && Number.between(each.id, STYLISTIC_SET_ACTIONS), field: Match.is(...(['enabled', 'checked', PROPERTIES] as const satisfies readonly (keyof MenuAction)[])), writing: false },
            () => 'InDesign crashes reading it on a Stylistic Set menu action',
        ),
        Match.option,
    );
const all = Effect.fnUntraced(function* (object: InDesignDOMObject<unknown>) {
    const [{ fields }, specifier] = [(yield* InDesign).declaration(object.constructorName), object.toSpecifier()];
    return yield* Option.match(unavailable(object, PROPERTIES, false), {
        onNone: () => Effect.try({ try: (): Record.ReadonlyRecord<string, unknown> => object.properties, catch: ObjectModelError.refused(`${specifier} ${PROPERTIES}`) }),
        onSome: () => Effect.all(Record.filterMap(fields, ({ collection }, name) => (Option.isSome(collection) || Option.isSome(unavailable(object, name, false)) ? Result.failVoid : Result.succeed(Effect.try({ try: (): unknown => Reflect.get(object, name), catch: ObjectModelError.refused(`${specifier} ${name}`) }))))),
    });
});
const saved = (object: InDesignDOMObject<unknown>) =>
    InDesign.useSync(({ declaration }) =>
        Record.filterMap(declaration(object.constructorName).fields, ({ settable }, name) =>
            settable && name !== PROPERTIES && Option.isNone(unavailable(object, name, false)) ? Option.liftThrowable((): unknown => Reflect.get(object, name))().pipe(Option.filter(Predicate.not(InDesign.nothing)), Result.fromOption(Function.constVoid)) : Result.failVoid,
        ),
    );
const file = (owner: InDesignDOMObject<unknown>, field: string) =>
    InDesign.use(({ app, ScriptLanguage }) => Effect.try({ try: (): unknown => app.doScript('var value = resolve(arguments[0])[arguments[1]]; value === null ? null : value.fsName', ScriptLanguage.JAVASCRIPT, [owner.toSpecifier(), field]), catch: ObjectModelError.refused(`${owner.toSpecifier()} ${field}`) })).pipe(
        Effect.flatMap(flow(Schema.decodeUnknownEffect(Schema.OptionFromNullOr(Schema.String)), Effect.orDie)),
    );

// --- [WRITES]

const member = Effect.fnUntraced(function* (kind: string, name: string) {
    const { members, isEnumeration, declared } = yield* InDesign;
    const known = yield* Effect.fromOption(Option.liftPredicate(kind, isEnumeration), () => SearchError.of({ subject: 'enumeration', query: Option.some(kind), candidates: Record.keys(declared.enumerations) }));
    return yield* SearchError.single(members(known), { subject: `${kind} member`, query: Option.some(name), names: (each) => [each.toString()] });
});
const decode =
    (target: unknown, named: readonly string[]) =>
    (value: unknown): Effect.Effect<unknown, Failure, InDesign> =>
        Match.value(value).pipe(
            Match.when(Predicate.isString, (text) =>
                Array.match(named, {
                    onEmpty: () => Effect.succeed<unknown>(text),
                    onNonEmpty: (kinds) =>
                        Effect.forEach(
                            kinds,
                            Effect.fnUntraced(
                                function* (kind: string) {
                                    const host = yield* InDesign;
                                    if (host.isEnumeration(kind)) {
                                        return yield* member(kind, text);
                                    }
                                    const document = yield* Option.match(InDesign.owner(target), { onSome: Effect.succeedSome, onNone: () => Effect.option(InDesign.current) });
                                    const fields = Option.match(document, { onNone: Record.empty, onSome: ({ constructorName }) => host.declaration(constructorName).fields });
                                    const field = Option.firstSomeOf([Record.findFirst(fields, ({ array }) => Option.contains(array, kind)), Record.findFirst(fields, ({ collection }) => Option.contains(collection, kind))]);
                                    const held = Option.zipWith(document, field, (owner, [key]): unknown => Reflect.get(owner, key));
                                    const listed = Option.map(held, (items): readonly unknown[] => (InDesign.collection(items) ? items.everyItem().getElements() : Array.ensure(items)));
                                    return yield* Option.match(listed, { onNone: () => Effect.succeed<unknown>(text), onSome: (items) => SearchError.single(items.filter(InDesign.named), { subject: kind, query: Option.some(text), names: (each) => [each.toSpecifier(), each.name] }) });
                                },
                                Effect.map(Array.of),
                                Effect.flip,
                            ),
                        ).pipe(
                            Effect.map((missed) => SearchError.of({ subject: missed.map(({ subject }) => subject).join(' or '), query: Option.some(text), candidates: missed.flatMap(({ candidates }) => candidates) })),
                            Effect.flip,
                            Effect.map(Array.headNonEmpty),
                        ),
                }),
            ),
            Match.when(Array.isArray, Effect.forEach(decode(target, named))),
            Match.when(isPlain, (values) => Effect.all(Record.map(values, decode(target, [])))),
            Match.orElse(Effect.succeed),
        );
const failAll = <E>(causes: readonly Cause.Cause<E>[]) => Effect.failCause(Cause.fromReasons(causes.flatMap(Struct.get('reasons'))));
const decodeWrites = Effect.fnUntraced(function* (target: InDesignDOMObject<unknown>, values: Record.ReadonlyRecord<string, unknown>): Effect.fn.Return<readonly (readonly [string, Effect.Effect<unknown, ObjectModelError>])[], Failure, InDesign> {
    const [{ declaration }, specifier] = [yield* InDesign, target.toSpecifier()];
    const { fields } = declaration(target.constructorName);
    return yield* Effect.validate(
        Record.toEntries(values),
        Effect.fnUntraced(function* ([field, value]: readonly [string, unknown]) {
            const refused = ObjectModelError.refused(`${specifier} ${field}`);
            yield* Option.liftPredicate(field, (name) => !Predicate.hasProperty(target, name)).pipe(
                Option.map((name) => SearchError.of({ subject: `field of ${specifier}`, query: Option.some(name), candidates: Record.keys(fields) })),
                Effect.transposeOption,
            );
            yield* unavailable(target, field, !isPlain(value)).pipe(Option.map(refused), Effect.transposeOption);
            const inner: unknown = isPlain(value) ? yield* Effect.try({ try: (): unknown => Reflect.get(target, field), catch: refused }) : undefined;
            if (isPlain(value) && InDesign.domObject(inner)) {
                return Array.map(yield* decodeWrites(inner, value), ([name, write]) => [`${field}.${name}`, write] as const);
            }
            const native = yield* decode(target, Option.match(Record.get(fields, field), { onNone: Array.empty<string>, onSome: Struct.get('classes') }))(value);
            return [[field, Effect.try({ try: () => Object.assign(target, { [field]: native }), catch: refused })] as const];
        }, Effect.sandbox),
    ).pipe(Effect.map(Array.flatten), Effect.catch(failAll));
});
const write: {
    (values: Record.ReadonlyRecord<string, unknown>): (target: InDesignDOMObject<unknown>) => Effect.Effect<Effect.Effect<readonly string[], ObjectModelError>, Failure, InDesign>;
    (target: InDesignDOMObject<unknown>, values: Record.ReadonlyRecord<string, unknown>): Effect.Effect<Effect.Effect<readonly string[], ObjectModelError>, Failure, InDesign>;
} = Function.dual(2, (target: InDesignDOMObject<unknown>, values: Record.ReadonlyRecord<string, unknown>) => Effect.map(decodeWrites(target, values), (writes) => Effect.validate(writes, ([name, written]) => written.pipe(Effect.as(name), Effect.sandbox)).pipe(Effect.catch(failAll))));

// --- [COMPOSITION] ---------------------------------------------------------------------

const Properties = { encoded, read, pick, picked, all, saved, file, unavailable, member, decode, write } as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Properties };
