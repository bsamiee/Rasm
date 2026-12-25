import { ObjectModelError } from '@rasm/object-model/errors';
import { Specifier } from '@rasm/object-model/specifier';
import { SearchError } from '@rasm/search/errors';
import { CharacterStyle } from '@rasm/typography/style/character';
import { Array, Effect, flow, Match, Option, Predicate, Record, Schema, Struct } from 'effect';
import { Tool, Toolkit } from 'effect/ai';
import { InDesign } from '#/application';
import { Fields } from '#/fields';
import { findChange } from '#/find-change';
import { inspect } from '#/inspect';
import { Inspection } from '#/inspection';
import { InDesignObject } from '#/object';
import { PreflightProcess } from '#/preflight-process';
import { InDesignText } from '#/text';

// --- [TYPES] ---------------------------------------------------------------------------

type Value<Leaf = typeof Enumerated.Type | typeof Located.Type> = Leaf | string | number | boolean | null | readonly Value<Leaf>[] | { readonly [field: string]: Value<Leaf> };

// --- [NATIVE_VALUES]

const Enumerated = Schema.Struct({ type: Schema.String, member: Schema.String });
const Located = Schema.Struct({ specifier: Specifier.FromString });
const Nested = Schema.suspend(() => Value);
const Value: Schema.Codec<Value, Value<typeof Enumerated.Encoded | typeof Located.Encoded>> = Schema.Union([Enumerated, Located, Schema.String, Schema.Finite, Schema.Boolean, Schema.Null, Schema.Array(Nested), Schema.Record(Schema.String, Nested)]).annotate({
    description: 'Enumerator or object name, {type, member} enumerator, {specifier} object, points or unit string, nested preference record',
});
const Values = Schema.Record(Schema.String, Value);

// --- [REQUESTS]

const slice = Schema.Struct({ offset: Schema.Natural.pipe(Schema.withDecodingDefaultKey(Effect.succeed(0))), limit: Schema.optionalKey(Schema.Int.check(Schema.isGreaterThan(0))) }).pipe(Schema.withDecodingDefaultKey(Effect.succeed({})));
const Failure = Schema.Union([SearchError, ObjectModelError, Schema.ErrorInstance()]);
const Written = Specifier.Reference.mapFields(Struct.assign({ written: Schema.Array(Schema.String) }));

class InDesignTools extends Toolkit.make(
    Tool.make('read', {
        description: 'Reads an object view with named fields, or collection members with named fields. With no fields, a viewed object reads its collections, another object every field, and a member none. slice cuts members and style runs of text',
        parameters: Schema.Struct({ target: Specifier.FromString, fields: Schema.String.pipe(Schema.NonEmptyArray, Schema.OptionFromOptionalKey), slice }),
        success: Schema.Union([Inspection.cases.Object, Inspection.cases.Items]),
        failure: Failure,
    }).annotate(Tool.Readonly, true),
    Tool.make('change', { description: 'Writes object fields in one undo step. One refused field rolls back the step, and the failure names each refused field by path', parameters: Schema.Struct({ target: Specifier.FromString, values: Values }), success: Written, failure: Failure }),
    Tool.make('call', {
        description: 'Calls an object or collection method (add, remove, place, exportFile) in one undo step.',
        parameters: Schema.Struct({
            target: Specifier.FromString,
            collection: Schema.OptionFromOptionalKey(Schema.String.annotate({ description: 'Collection field of target that holds method' })),
            method: Schema.String,
            arguments: Schema.Array(Value).pipe(Schema.withDecodingDefaultKey(Effect.succeed([]))),
            properties: Schema.OptionFromOptionalKey(Values.annotate({ description: 'Fields written onto the returned object' })),
        }),
        success: Specifier.Reference.mapFields(Struct.assign({ result: Schema.OptionFromOptionalKey(Schema.Json) })),
        failure: Failure,
    }),
    Tool.make('find_change', {
        description: 'Finds matches and, when change is given, changes each in one undo step, with preferences reset before and restored after. scope takes a document, story, text, or page item, the current document when absent. slice cuts listed matches',
        parameters: Schema.Struct({
            mode: Schema.Literals(['Text', 'Grep', 'Glyph', 'Object', 'Color', 'Transliterate']),
            find: Schema.OptionFromOptionalKey(Values.annotate({ description: 'Find preference fields of mode' })),
            change: Schema.OptionFromOptionalKey(Values.annotate({ description: 'Change preference fields of mode' })),
            options: Schema.OptionFromOptionalKey(Values.annotate({ description: 'Find/change option fields of mode' })),
            scope: Schema.OptionFromOptionalKey(Specifier.FromString),
            slice,
        }),
        success: Schema.Struct({ count: Schema.Struct({ matches: Schema.Int, changes: Schema.OptionFromOptionalKey(Schema.Int) }), matches: Schema.Array(Schema.Struct({ specifier: Schema.String, text: Schema.OptionFromOptionalKey(Schema.String), page: Schema.OptionFromOptionalKey(Schema.String) })) }),
        failure: Failure,
    }),
    Tool.make('adjust', {
        description: 'Adds kerning, tracking, baseline shift, or mark offsets in one undo step. Text defaults refuse kerning',
        parameters: Schema.Struct({
            target: Schema.String.annotate({ description: 'Text or text container specifier, / for text defaults' }),
            deltas: Schema.Struct({
                kerning: Schema.optionalKey(Schema.Finite.annotate({ description: 'Em added to kerning of the gap after text, negative tightens' })),
                tracking: Schema.optionalKey(Schema.Finite.annotate({ description: 'Em added to each style run, negative tightens' })),
                baselineShift: Schema.optionalKey(Schema.Finite.annotate({ description: 'Em of point size added to each style run, up positive' })),
                marks: Schema.optionalKey(CharacterStyle.fields.marks.schema),
            }).check(Schema.isMinProperties(1)),
        }),
        success: Written,
        failure: Failure,
    }),
    Tool.make('preflight', {
        description: 'Reads preflight issues per document, every open one with live preflight on when document is absent. With no profile, finished live results return at once, else a run under the live or working profile waits for its end',
        parameters: Schema.Struct({ document: Schema.OptionFromOptionalKey(Specifier.FromString), profile: Schema.OptionFromOptionalKey(Schema.String.annotate({ description: 'Name in any case' })) }),
        success: Schema.Array(PreflightProcess.Result),
        failure: Failure,
    }).annotate(Tool.Readonly, true),
) {
    static readonly layer = InDesignTools.toLayer(
        InDesign.useSync((indesign) => {
            const provide = Effect.provideService(InDesign, indesign);
            return {
                read: ({ target, fields, slice: { offset, limit } }) => provide(inspect(target, { fields: Option.getOrUndefined(fields), offset, limit })),
                change: flow(change, provide),
                call: flow(call, provide),
                find_change: flow(searchAndChange, provide),
                adjust: flow(adjustText, provide),
                preflight: flow(preflight, provide),
            };
        }),
    );
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const isSpecifier = Schema.is(Specifier);
const resolveValue = (value: Tool.Parameters<typeof InDesignTools.tools.call>['arguments'][number]): Effect.Effect<unknown, SearchError, InDesign> =>
    Match.value(value).pipe(
        Match.when({ specifier: isSpecifier }, ({ specifier }) => Effect.map(InDesign.resolveAll(specifier), (found): unknown => (found.length === 1 && !specifier.isCollection ? found[0] : found))),
        Match.when({ type: Predicate.isString, member: Predicate.isString }, ({ type, member }) => InDesign.enumerator(type, member)),
        Match.when(Array.isArray, Effect.forEach(resolveValue)),
        Match.when(Predicate.isObject, resolveFields),
        Match.orElse(Effect.succeed),
    );
const resolveFields = (values: Tool.Parameters<typeof InDesignTools.tools.change>['values']) => Effect.all(Record.map(values, resolveValue));
const resolveOptional = (values: Option.Option<Tool.Parameters<typeof InDesignTools.tools.change>['values']>) => values.pipe(Option.map(resolveFields), Effect.transposeOption, Effect.map(Option.getOrUndefined));

const change = Effect.fn('InDesignTools.change')(function* (request: Tool.Parameters<typeof InDesignTools.tools.change>) {
    const [located, values] = yield* Effect.all([InDesign.resolve(request.target), resolveFields(request.values)]);
    const object = new InDesignObject({ object: located });
    const written = yield* InDesign.commit(`Change ${Record.keys(request.values).join(', ')} of ${request.target.leaf}`, yield* object.prepare(values));
    return InDesignTools.tools.change.successSchema.make({ ...(yield* object.reference), written });
});
const call = Effect.fn('InDesignTools.call')(function* (request: Tool.Parameters<typeof InDesignTools.tools.call>) {
    const found = yield* InDesign.resolve(request.target);
    const object = new InDesignObject({ object: found });
    const before = yield* object.reference;
    const { fields } = yield* InDesign.declaration(before.type);
    const { method } = request;
    const { receiver, kind } = yield* Option.match(request.collection, {
        onNone: () => Effect.succeed({ receiver: found, kind: before.type }),
        onSome: (field) =>
            Effect.try({ try: (): unknown => Reflect.get(found, field), catch: ObjectModelError.refused(`${before.specifier} ${field}`) }).pipe(
                Effect.filterOrFail(InDesign.is.Collection, () => SearchError.from({ _tag: 'Missing' }, `collection of ${before.specifier}`, { query: field, candidates: Record.keys(Record.filter(fields, ({ collection }) => Option.isSome(collection))) })()),
                Effect.map((held) => ({ receiver: held, kind: held.constructorName })),
            ),
    });
    const { methods } = yield* InDesign.declaration(kind);
    const refused = ObjectModelError.refused(`${kind} ${method}`);
    const invoked = yield* Effect.try({ try: (): unknown => Reflect.get(receiver, method), catch: refused }).pipe(Effect.filterOrFail(Predicate.isFunction, () => SearchError.from({ _tag: 'Missing' }, `method of ${kind}`, { query: method, candidates: Record.keys(methods) })()));
    const parameters = Option.getOrElse(Record.get(methods, method), Array.empty<readonly string[]>);
    const positioned = yield* Effect.forEach(request.arguments, (value, index) => Effect.flatMap(resolveValue(value), (held) => object.decode(held, Option.getOrElse(Array.get(parameters, index), Array.empty<string>))));
    const properties = yield* resolveOptional(request.properties);
    const writeReturned = flow(
        Array.ensure<unknown>,
        Array.findFirst(InDesign.is.Object),
        Effect.fromOption(() => ObjectModelError.invalid(`${kind} ${method} returned no object for properties`)()),
        Effect.flatMap((returned) => new InDesignObject({ object: returned }).write(properties ?? {})),
    );
    const label = `Call ${[...Option.toArray(request.collection), method].join(' ')} of ${request.target.leaf}`;
    return yield* InDesign.commit(
        label,
        Effect.try({ try: (): unknown => Reflect.apply(invoked, receiver, positioned), catch: refused }).pipe(
            Effect.tap((returned) => (properties === undefined ? Effect.void : writeReturned(returned))),
            Effect.flatMap((returned) => Fields.read(InDesignTools.tools.call.successSchema, label, () => ({ ...before, result: Option.fromUndefinedOr(returned), valid: found.isValid }))),
        ),
    );
});
const searchAndChange = Effect.fn('InDesignTools.find_change')(function* (request: Tool.Parameters<typeof InDesignTools.tools.find_change>) {
    const {
        mode,
        slice: { offset, limit = Number.POSITIVE_INFINITY },
    } = request;
    const query = yield* Effect.all(Record.map(Struct.pick(request, ['find', 'change', 'options']), resolveOptional));
    const within = yield* request.scope.pipe(Option.map(InDesign.resolveAll), Effect.transposeOption);
    const { found, changed, matches } = yield* findChange(mode, { ...query, within: Option.getOrUndefined(within) });
    return { count: { matches: found, changes: changed }, matches: matches.slice(offset, offset + limit) };
});
const adjustText = Effect.fn('InDesignTools.adjust')(function* ({ target, deltas }: Tool.Parameters<typeof InDesignTools.tools.adjust>) {
    const [{ app }, specifier] = yield* Effect.all([InDesign, Specifier.parse(target)]);
    const text = yield* specifier.isRoot ? Effect.succeed(new InDesignText({ text: app.textDefaults })) : Effect.flatMap(InDesign.resolve(specifier), InDesignText.of);
    const written = yield* text.adjust(deltas);
    return InDesignTools.tools.adjust.successSchema.make({ ...(yield* new InDesignObject({ object: text.text }).reference), written });
});
const preflight = Effect.fn('InDesignTools.preflight')(function* ({ document, profile }: Tool.Parameters<typeof InDesignTools.tools.preflight>) {
    const target = yield* document.pipe(
        Option.map((specifier) => InDesign.resolve(specifier).pipe(Effect.filterOrFail(InDesign.is.Document, () => SearchError.from({ _tag: 'Missing' }, 'open document', { query: specifier.path })()))),
        Effect.transposeOption,
    );
    return yield* PreflightProcess.run({ document: Option.getOrUndefined(target), profile: Option.getOrUndefined(profile) });
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { InDesignTools };
