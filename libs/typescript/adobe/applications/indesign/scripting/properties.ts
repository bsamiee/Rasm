import { encode } from '@rasm/object-model/encoding';
import { HostError } from '@rasm/object-model/host-error';
import { Specifier } from '@rasm/object-model/specifier';
import { Unmatched } from '@rasm/search/errors';
import { TextStyle } from '@rasm/typography/style/text';
import { UxpHost } from '@rasm/uxp/host';
import type { EventListener, FindChangeDropShadowSetting, FindChangeInnerShadowSetting, InDesignDOMObject, MenuAction } from 'adobe:indesign';
import { Array, Cause, Effect, Function, flow, identity, Match, Number, Option, Predicate, Record, Result, Schema, SchemaAST, Struct } from 'effect';
import { collection, enumerator, InDesign, nothing, owning } from '#/scripting/application';
import { collect, referenceUnsafe } from '#/scripting/specifiers';
import { STYLISTIC_SETS } from '#/text/features';

// --- [TYPES] ---------------------------------------------------------------------------

type Failure = HostError | Unmatched | Schema.SchemaError;

// --- [CONSTANTS] -----------------------------------------------------------------------

const PROPERTIES = 'properties' satisfies keyof InDesignDOMObject<unknown>;
const STYLISTIC_SET_ACTIONS = { minimum: 26_996, maximum: 26_996 + STYLISTIC_SETS - 1 };

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [ENCODING]

const isPlain = (value: unknown): value is Record.ReadonlyRecord<string, unknown> => Predicate.isObject(value) && Object.prototype.toString.call(value) === '[object Object]' && (Object.getPrototypeOf(value) ?? Object.prototype) === Object.prototype;
const domObject = owning('toSpecifier');
const readTag = ({ propertySignatures }: SchemaAST.Objects) => Array.findFirst(propertySignatures, ({ name, type }) => (name === '_tag' && SchemaAST.isLiteral(type) ? Option.some(type.literal) : Option.none()));
const entry = (node: SchemaAST.Arrays, index: number): SchemaAST.AST =>
    Array.get(node.elements, index).pipe(
        Option.orElse(() => Array.head(node.rest)),
        Option.getOrElse(() => Schema.Unknown.ast),
    );
const encoding: Parameters<typeof encode>[1] = {
    describe: Match.type<object>().pipe(
        Match.when(enumerator, String),
        Match.when(collection, (value) => {
            const { specifier, ...held } = collect(value);
            return { ...held, ...Record.getSomes({ specifier }) };
        }),
        Match.when(domObject, flow(referenceUnsafe, Schema.encodeOption(Specifier.Reference), Option.getOrUndefined)),
        Match.orElse(Function.constUndefined),
    ),
    replace: Match.type<object>().pipe(
        Match.when(Option.isOption, Option.getOrUndefined),
        Match.when(Result.isResult, Result.match({ onSuccess: (success) => ({ _tag: 'Success', success }), onFailure: (failure) => ({ _tag: 'Failure', failure }) })),
        Match.when(Predicate.isPromise, () => {
            throw new Cause.IllegalArgumentError('Promise value: reads are synchronous');
        }),
        Match.when(Schema.is(UxpHost.Entry), ({ url }) => String(url)),
        Match.when(Schema.is(TextStyle), flow(Schema.encodeOption(Schema.toCodecJson(TextStyle)), Option.getOrUndefined)),
        Match.when(Predicate.isError, flow(Schema.encodeOption(Schema.Defect()), Option.getOrUndefined)),
        Match.when(
            Predicate.isMap,
            Record.fromIterableWith(([name, value]) => [String(name), value] as const),
        ),
        Match.when(Predicate.isSet, Array.fromIterable),
        Match.orElse(identity),
    ),
};
const encodeText = (value: unknown): string | undefined => JSON.stringify(encode(value, encoding));
const fits =
    (value: unknown) =>
    (member: SchemaAST.AST): boolean =>
        SchemaAST.isObjects(member) ? Predicate.isObject(value) && !Array.isArray(value) && Option.match(readTag(member), { onNone: () => true, onSome: (tag) => domObject(value) && value.constructorName === tag }) : SchemaAST.isArrays(member) && (Array.isArray(value) || collection(value));
const record = (node: SchemaAST.Objects, value: object, skipped: readonly PropertyKey[]) => {
    const isReferenced = domObject(value) && node.propertySignatures.some(({ name }) => name === ('specifier' satisfies keyof typeof Specifier.Reference.fields));
    const read = ({ name, type }: SchemaAST.PropertySignature) =>
        name === '_tag' && SchemaAST.isLiteral(type)
            ? Option.some([name, type.literal] as const)
            : Option.liftPredicate(name, (field) => !(skipped.includes(field) || (isReferenced && Object.hasOwn(Specifier.Reference.fields, field)))).pipe(
                  Option.flatMap(Option.liftThrowable((field): unknown => Reflect.get(value, field))),
                  Option.filter((property) => !(Predicate.isNullish(property) || nothing(property))),
                  Option.map((property) => [name, pickValue(type, property)] as const),
              );
    return { ...(isReferenced ? referenceUnsafe(value) : {}), ...Object.fromEntries(Array.getSomes(Array.map(node.propertySignatures, read))) };
};
const list = (node: SchemaAST.Arrays, value: unknown) => {
    const items: unknown = collection(value) ? value.everyItem().getElements() : value;
    return Array.isArray(items) ? items.map((item: unknown, index) => pickValue(entry(node, index), item)) : value;
};
const pickValue = (ast: SchemaAST.AST, value: unknown, skipped: readonly PropertyKey[] = []): unknown =>
    Match.value(ast).pipe(
        Match.when(SchemaAST.isSuspend, (node) => pickValue(node.thunk(), value)),
        Match.when(SchemaAST.isUnion, (node) => Option.match(Array.findFirst(node.types, fits(value)), { onNone: () => value, onSome: (member) => pickValue(member, value) })),
        Match.when(SchemaAST.isArrays, (node) => list(node, value)),
        Match.when(SchemaAST.isObjects, (node) => (Predicate.isObjectOrArray(value) && !collection(value) && Array.isReadonlyArrayNonEmpty(node.propertySignatures) ? record(node, value, skipped) : value)),
        Match.orElse(() => value),
    );
const picked = (schema: Schema.Top, value: object, skipped: readonly PropertyKey[] = []): Record.ReadonlyRecord<string, unknown> => Option.getOrElse(Option.liftPredicate(pickValue(SchemaAST.toEncoded(schema.ast), value, skipped), isPlain), Record.empty);
const read = <S extends Schema.Top>(schema: S, subject: string, value: () => unknown) =>
    Effect.try({ try: () => encode(value(), encoding), catch: (cause) => (Cause.isIllegalArgumentError(cause) ? cause : HostError.refused(subject)(cause)) }).pipe(Effect.flatMap(flow(Schema.decodeUnknownEffect(Schema.toCodecJson(schema)), Effect.orDie)));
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
        Match.when({ object: owning('handler'), field: Match.is('handler' satisfies keyof EventListener, PROPERTIES), writing: false }, () => 'InDesign crashes reading it once the script that added the listener ended'),
        Match.when(
            { object: (each: InDesignDOMObject<unknown>) => owning('invoke')(each) && Number.between(each.id, STYLISTIC_SET_ACTIONS), field: Match.is(...(['enabled', 'checked', PROPERTIES] as const satisfies readonly (keyof MenuAction)[])), writing: false },
            () => 'InDesign crashes reading it on a Stylistic Set menu action',
        ),
        Match.option,
    );
const properties = Effect.fnUntraced(function* (object: InDesignDOMObject<unknown>) {
    const [{ fields }, specifier] = [(yield* InDesign).declaration(object.constructorName), object.toSpecifier()];
    return yield* Option.match(unavailable(object, PROPERTIES, false), {
        onNone: () => Effect.try({ try: (): Record.ReadonlyRecord<string, unknown> => object.properties, catch: HostError.refused(`${specifier} ${PROPERTIES}`) }),
        onSome: () => Effect.all(Record.filterMap(fields, ({ collection: held }, name) => (Option.isSome(held) || Option.isSome(unavailable(object, name, false)) ? Result.failVoid : Result.succeed(Effect.try({ try: (): unknown => Reflect.get(object, name), catch: HostError.refused(`${specifier} ${name}`) }))))),
    });
});
const saved = (object: InDesignDOMObject<unknown>) =>
    InDesign.useSync(({ declaration }) =>
        Record.filterMap(declaration(object.constructorName).fields, ({ settable }, name) =>
            settable && name !== PROPERTIES && Option.isNone(unavailable(object, name, false)) ? Option.liftThrowable((): unknown => Reflect.get(object, name))().pipe(Option.filter(Predicate.not(nothing)), Result.fromOption(Function.constVoid)) : Result.failVoid,
        ),
    );
const file = (owner: InDesignDOMObject<unknown>, field: string) =>
    InDesign.use(({ app, ScriptLanguage }) => Effect.try({ try: (): unknown => app.doScript('var value = resolve(arguments[0])[arguments[1]]; value === null ? null : value.fsName', ScriptLanguage.JAVASCRIPT, [owner.toSpecifier(), field]), catch: HostError.refused(`${owner.toSpecifier()} ${field}`) })).pipe(
        Effect.flatMap(flow(Schema.decodeUnknownEffect(Schema.OptionFromNullOr(Schema.String)), Effect.orDie)),
    );

// --- [WRITES]

const member = Effect.fnUntraced(function* (kind: string, name: string) {
    const { members, isEnumeration, declared } = yield* InDesign;
    const known = yield* Effect.fromOption(Option.liftPredicate(kind, isEnumeration), () => Unmatched.of({ subject: 'enumeration', query: Option.some(kind), candidates: Record.keys(declared.enumerations) }));
    return yield* Unmatched.single(members(known), { subject: `${kind} member`, query: Option.some(name), names: (each) => [each.toString()] });
});
const object = Effect.fnUntraced(function* (kind: string, name: string, target: unknown) {
    const host = yield* InDesign;
    const document = yield* Option.match(host.owner(target), { onSome: Effect.succeedSome, onNone: () => Effect.option(InDesign.current) });
    const fields = Option.match(document, { onNone: Record.empty, onSome: ({ constructorName }) => host.declaration(constructorName).fields });
    const field = Record.findFirst(fields, ({ array }) => Option.contains(array, kind)).pipe(Option.orElse(() => Record.findFirst(fields, ({ collection: held }) => Option.contains(held, kind))));
    const held = Option.zipWith(document, field, (owner, [named]): unknown => Reflect.get(owner, named));
    const listed = Option.map(held, (items): readonly unknown[] => (collection(items) ? items.everyItem().getElements() : Array.ensure(items)));
    return yield* Option.match(listed, { onNone: () => Effect.succeed<unknown>(name), onSome: (items) => Unmatched.single(items.filter(host.named), { subject: kind, query: Option.some(name), names: (each) => [each.toSpecifier(), each.name] }) });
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
                            Effect.fnUntraced(function* (kind: string) {
                                const { isEnumeration } = yield* InDesign;
                                return yield* (isEnumeration(kind) ? member(kind, text) : object(kind, text, target)).pipe(Effect.map(Array.of), Effect.flip);
                            }),
                        ).pipe(
                            Effect.map((missed) => Unmatched.of({ subject: missed.map(({ subject }) => subject).join(' or '), query: Option.some(text), candidates: missed.flatMap(({ candidates }) => candidates) })),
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
const decodeWrites = Effect.fnUntraced(function* (target: InDesignDOMObject<unknown>, values: Record.ReadonlyRecord<string, unknown>): Effect.fn.Return<readonly (readonly [string, Effect.Effect<unknown, HostError>])[], Failure, InDesign> {
    const [{ declaration }, specifier] = [yield* InDesign, target.toSpecifier()];
    const { fields } = declaration(target.constructorName);
    return yield* Effect.validate(
        Object.entries(values),
        Effect.fnUntraced(function* ([field, value]: readonly [string, unknown]) {
            const refused = HostError.refused(`${specifier} ${field}`);
            yield* Predicate.hasProperty(target, field) ? Effect.void : Unmatched.of({ subject: `field of ${specifier}`, query: Option.some(field), candidates: Record.keys(fields) });
            yield* unavailable(target, field, !isPlain(value)).pipe(Option.map(refused), Effect.transposeOption);
            const inner: unknown = isPlain(value) ? yield* Effect.try({ try: (): unknown => Reflect.get(target, field), catch: refused }) : undefined;
            if (isPlain(value) && domObject(inner)) {
                return Array.map(yield* decodeWrites(inner, value), ([name, write]) => [`${field}.${name}`, write] as const);
            }
            const native = yield* decode(target, Option.match(Record.get(fields, field), { onNone: Array.empty<string>, onSome: Struct.get('classes') }))(value);
            return [[field, Effect.try({ try: () => Object.assign(target, { [field]: native }), catch: refused })] as const];
        }, Effect.sandbox),
    ).pipe(Effect.map(Array.flatten), Effect.catch(failAll));
});
const write: {
    (values: Record.ReadonlyRecord<string, unknown>): (target: InDesignDOMObject<unknown>) => Effect.Effect<Effect.Effect<readonly string[], HostError>, Failure, InDesign>;
    (target: InDesignDOMObject<unknown>, values: Record.ReadonlyRecord<string, unknown>): Effect.Effect<Effect.Effect<readonly string[], HostError>, Failure, InDesign>;
} = Function.dual(2, (target: InDesignDOMObject<unknown>, values: Record.ReadonlyRecord<string, unknown>) => Effect.map(decodeWrites(target, values), (writes) => Effect.validate(writes, ([name, written]) => written.pipe(Effect.as(name), Effect.sandbox)).pipe(Effect.catch(failAll))));

// --- [EXPORTS] -------------------------------------------------------------------------

export { decode, encodeText, file, type Failure, member, pick, picked, properties, read, saved, unavailable, write };
