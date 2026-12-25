import { ObjectModelError } from '@rasm/object-model/errors';
import { Specifier } from '@rasm/object-model/specifier';
import { SearchError } from '@rasm/search/errors';
import { CharacterStyle } from '@rasm/typography/style/character';
import { UxpPeer } from '@rasm/uxp/peer';
import type { InDesignDOMObject } from 'adobe:indesign';
import { Array, type Brand, Effect, Function, flow, Match, Option, Predicate, Record, Schema, Struct } from 'effect';
import { Tool, Toolkit } from 'effect/ai';
import { InDesign } from '#/application';
import { FindChange } from '#/find-change';
import { inspect } from '#/inspection/inspect';
import { Inspection } from '#/inspection/views';
import { PreflightProcess } from '#/preflight';
import { Properties } from '#/properties';
import { adjust } from '#/text/adjust';

// --- [TYPES] ---------------------------------------------------------------------------

type Value<Leaf = typeof Enumerated.Type | typeof Located.Type> = Leaf | string | number | boolean | null | readonly Value<Leaf>[] | { readonly [field: string]: Value<Leaf> };

// --- [NATIVE_VALUES]

const Enumerated = Schema.Struct({ type: Schema.String, member: Schema.String });
const Located = Schema.Struct({ specifier: Specifier.FromString });
const Nested = Schema.suspend(() => Codec);
const Codec: Schema.Codec<Value, Value<typeof Enumerated.Encoded | typeof Located.Encoded>> = Schema.Union([Enumerated, Located, Schema.String, Schema.Finite, Schema.Boolean, Schema.Null, Schema.Array(Nested), Schema.Record(Schema.String, Nested)]).annotate({
    description: 'Enumerator or object name, {type, member} enumerator, {specifier} object, points or unit string, nested preference record',
});
const Fields = Schema.Record(Schema.String, Codec);

// --- [REQUESTS]

class RequestSlice extends Schema.Class<RequestSlice, Brand.Brand<'Slice'>>('Slice')({ offset: Schema.Natural.pipe(Schema.withDecodingDefaultKey(Effect.succeed(0))), limit: Schema.OptionFromOptionalKey(Schema.Int.check(Schema.isGreaterThan(0))) }) {
    of<A>(items: readonly A[]): readonly A[] {
        return items.slice(this.offset, Option.match(this.limit, { onNone: () => undefined, onSome: (limit) => this.offset + limit }));
    }
}
const slice = RequestSlice.pipe(Schema.withDecodingDefaultKey(Effect.succeed({})));
const Written = Specifier.Reference.mapFields(Struct.assign({ written: Schema.Array(Schema.String) }));

const toolkit = Toolkit.make(
    Tool.make('read', {
        description: 'Reads an object view with named fields, or collection members with named fields. With no fields, a viewed object reads its collections, another object every field, and a member none. slice cuts members and style runs of text',
        parameters: Schema.Struct({ target: Specifier.FromString, fields: Schema.String.pipe(Schema.NonEmptyArray, Schema.OptionFromOptionalKey), slice }),
        success: Schema.Union([Inspection.cases.Object, Inspection.cases.Items]),
        failure: UxpPeer.Failure,
    }).annotate(Tool.Readonly, true),
    Tool.make('change', { description: 'Writes object fields in one undo step. One refused field rolls back the step, and the failure names each refused field by path', parameters: Schema.Struct({ target: Specifier.FromString, values: Fields }), success: Written, failure: UxpPeer.Failure }),
    Tool.make('call', {
        description: 'Calls an object or collection method (add, remove, place, exportFile) in one undo step.',
        parameters: Schema.Struct({
            target: Specifier.FromString,
            collection: Schema.OptionFromOptionalKey(Schema.String.annotate({ description: 'Collection field of target that holds method' })),
            method: Schema.String,
            arguments: Schema.Array(Codec).pipe(Schema.withDecodingDefaultKey(Effect.succeed([]))),
            properties: Schema.OptionFromOptionalKey(Fields.annotate({ description: 'Fields written onto the returned object' })),
        }),
        success: Specifier.Reference.mapFields(Struct.assign({ result: Schema.OptionFromOptionalKey(Schema.Json) })),
        failure: UxpPeer.Failure,
    }),
    Tool.make('find_change', {
        description: 'Finds matches and, when change is given, changes each in one undo step, with preferences reset before and restored after. scope takes a document, story, text, or page item, the current document when absent. slice cuts listed matches',
        parameters: Schema.Struct({
            mode: FindChange.fields.mode,
            find: Schema.OptionFromOptionalKey(Fields.annotate({ description: 'Find preference fields of mode' })),
            change: Schema.OptionFromOptionalKey(Fields.annotate({ description: 'Change preference fields of mode' })),
            options: Schema.OptionFromOptionalKey(Fields.annotate({ description: 'Find/change option fields of mode' })),
            scope: Schema.OptionFromOptionalKey(Specifier.FromString),
            slice,
        }),
        success: Schema.Struct({ count: Schema.Struct({ matches: Schema.Int, changes: Schema.OptionFromOptionalKey(Schema.Int) }), matches: Schema.Array(Schema.Struct({ specifier: Schema.String, text: Schema.OptionFromOptionalKey(Schema.String), page: Schema.OptionFromOptionalKey(Schema.String) })) }),
        failure: UxpPeer.Failure,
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
        failure: UxpPeer.Failure,
    }),
    Tool.make('preflight', {
        description: 'Reads preflight issues per document, every open one with live preflight on when document is absent. With no profile, finished live results return at once, else a run under the live or working profile waits for its end',
        parameters: Schema.Struct({ document: Schema.OptionFromOptionalKey(Specifier.FromString), profile: Schema.OptionFromOptionalKey(Schema.String.annotate({ description: 'Name in any case' })) }),
        success: Schema.Array(PreflightProcess.Run),
        failure: UxpPeer.Failure,
    }).annotate(Tool.Readonly, true),
);

// --- [OPERATIONS] ----------------------------------------------------------------------

const isSpecifier = Schema.is(Specifier);
const native = (value: Tool.Parameters<typeof toolkit.tools.call>['arguments'][number]): ReturnType<ReturnType<typeof Properties.decode>> =>
    Match.value(value).pipe(
        Match.when({ specifier: isSpecifier }, ({ specifier }) => InDesign.resolve(specifier)),
        Match.when({ type: Predicate.isString, member: Predicate.isString }, ({ type, member }) => Properties.member(type, member)),
        Match.when(Array.isArray, Effect.forEach(native)),
        Match.when(Predicate.isObject, nativeFields),
        Match.orElse(Effect.succeed),
    );
const nativeFields = (values: Tool.Parameters<typeof toolkit.tools.change>['values']) => Effect.all(Record.map(values, native));

const change = Effect.fn('InDesignTools.change')(function* (request: Tool.Parameters<typeof toolkit.tools.change>) {
    const [located, values] = yield* Effect.all([InDesign.locate(request.target), nativeFields(request.values)]);
    const written = yield* InDesign.commit(`Change ${Record.keys(request.values).join(', ')} of ${request.target.leaf}`, yield* Properties.write(located, values));
    return toolkit.tools.change.successSchema.make({ ...(yield* InDesign.reference(located)), written });
});
const call = Effect.fn('InDesignTools.call')(function* (request: Tool.Parameters<typeof toolkit.tools.call>) {
    const [host, found] = yield* Effect.all([InDesign, InDesign.locate(request.target)]);
    const before = yield* InDesign.reference(found);
    const { method } = request;
    const { receiver, kind } = yield* Option.match(request.collection, {
        onNone: () => Effect.succeed({ receiver: found, kind: before.type }),
        onSome: (field) =>
            Effect.try({ try: (): unknown => Reflect.get(found, field), catch: ObjectModelError.refused(`${before.specifier} ${field}`) }).pipe(
                Effect.filterOrFail(InDesign.isCollection, () => SearchError.of({ subject: `collection of ${before.specifier}`, query: Option.some(field), candidates: Record.keys(Record.filter(host.declaration(before.type).fields, ({ collection }) => Option.isSome(collection))) })),
                Effect.map((held) => ({ receiver: held, kind: held.constructorName })),
            ),
    });
    const { methods } = host.declaration(kind);
    const refused = ObjectModelError.refused(`${kind} ${method}`);
    const invoked = yield* Effect.try({ try: (): unknown => Reflect.get(receiver, method), catch: refused }).pipe(Effect.filterOrFail(Predicate.isFunction, () => SearchError.of({ subject: `method of ${kind}`, query: Option.some(method), candidates: Record.keys(methods) })));
    const parameters = Option.getOrElse(Record.get(methods, method), Array.empty<readonly string[]>);
    const positioned = yield* Effect.forEach(request.arguments, (value, index) => Effect.flatMap(native(value), Properties.decode(found, Option.getOrElse(Array.get(parameters, index), Array.empty<string>))));
    const supplied = yield* request.properties.pipe(Option.map(nativeFields), Effect.transposeOption);
    const properties = Option.map(supplied, (values) =>
        flow(
            Array.ensure<unknown>,
            Array.findFirst(InDesign.isDomObject),
            Effect.fromOption(() => ObjectModelError.invalid(`${kind} ${method} returned no object for properties`)()),
            Effect.flatMap((returned: InDesignDOMObject<unknown>) => Effect.flatten(Properties.write(returned, values))),
        ),
    );
    const label = `Call ${[...Option.toArray(request.collection), method].join(' ')} of ${request.target.leaf}`;
    return yield* InDesign.commit(
        label,
        Effect.try({ try: (): unknown => Reflect.apply(invoked, receiver, positioned), catch: refused }).pipe(
            Effect.tap((returned) => properties.pipe(Option.map(Function.apply(returned)), Effect.transposeOption)),
            Effect.flatMap((returned) => Properties.read(toolkit.tools.call.successSchema, label, () => ({ ...before, result: Option.fromUndefinedOr(returned), valid: found.isValid }))),
        ),
    );
});
const searchAndChange = Effect.fn('InDesignTools.find_change')(function* (request: Tool.Parameters<typeof toolkit.tools.find_change>) {
    const found: InDesignDOMObject<unknown> | readonly InDesignDOMObject<unknown>[] = yield* Option.match(request.scope, { onSome: InDesign.resolve, onNone: () => InDesign.current });
    const values = yield* Effect.all(Record.map(Struct.pick(request, ['find', 'change', 'options']), (fields) => fields.pipe(Option.map(nativeFields), Effect.transposeOption)));
    const { count, matches } = yield* FindChange.run({ mode: request.mode, ...values }, Array.ensure(found));
    return { count, matches: request.slice.of(matches) };
});
const adjustText = Effect.fn('InDesignTools.adjust')(function* ({ target, deltas }: Tool.Parameters<typeof toolkit.tools.adjust>) {
    const [{ app }, specifier] = yield* Effect.all([InDesign, Specifier.parse(target)]);
    const text = yield* specifier.root ? Effect.succeed(app.textDefaults) : Effect.flatMap(InDesign.locate(specifier), InDesign.textOf);
    const written = yield* adjust(text, deltas);
    return toolkit.tools.adjust.successSchema.make({ ...(yield* InDesign.reference(text)), written });
});

// --- [COMPOSITION] ---------------------------------------------------------------------

const InDesignTools = Object.assign(toolkit, {
    layer: toolkit.toLayer(
        InDesign.useSync((indesign) => {
            const provide = Effect.provideService(InDesign, indesign);
            return { read: flow(inspect, provide), change: flow(change, provide), call: flow(call, provide), find_change: flow(searchAndChange, provide), adjust: flow(adjustText, provide), preflight: flow(PreflightProcess.run, provide) };
        }),
    ),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { InDesignTools };
