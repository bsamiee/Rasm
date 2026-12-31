import { ObjectModelError } from '@rasm/object-model/errors';
import { Specifier } from '@rasm/object-model/specifier';
import { SearchError } from '@rasm/search/errors';
import { Array, Effect, flow, Match, Option, Predicate, Record, Schema, Struct } from 'effect';
import { Tool, Toolkit } from 'effect/ai';
import { InDesign } from '#/application';
import { Fields } from '#/fields';
import { findChange } from '#/find-change';
import { InDesignInspection } from '#/inspection';
import { InDesignObject } from '#/object';
import { PreflightProcess } from '#/preflight-process';
import { InDesignText } from '#/text';

// --- [TYPES] ---------------------------------------------------------------------------

// --- [NATIVE_VALUES]

type Value<Leaf = typeof EnumeratorValue.Type | typeof ObjectValue.Type> = Leaf | string | number | boolean | null | readonly Value<Leaf>[] | { readonly [field: string]: Value<Leaf> };

const EnumeratorValue = Schema.Struct({ type: Schema.String, member: Schema.String });
const ObjectValue = Schema.Struct({ specifier: Specifier.FromString });
const Nested = Schema.suspend(() => Value);

const Value: Schema.Codec<Value, Value<typeof EnumeratorValue.Encoded | typeof ObjectValue.Encoded>> = Schema.Union([EnumeratorValue, ObjectValue, Schema.String, Schema.Finite, Schema.Boolean, Schema.Null, Schema.Array(Nested), Schema.Record(Schema.String, Nested)]).annotate({
    description: 'Enumerator or object name, {type, member} enumerator, {specifier} object, points or unit string, nested preference record',
});

const Values = Schema.Record(Schema.String, Value);

// --- [TOOLKIT]

const Failure = Schema.Union([SearchError, ObjectModelError, Schema.ErrorInstance()]);
const slice = Schema.Struct({ offset: Schema.Natural.pipe(Schema.withDecodingDefaultKey(Effect.succeed(0))), limit: Schema.optionalKey(Schema.Int.check(Schema.isGreaterThan(0))) }).pipe(Schema.withDecodingDefaultKey(Effect.succeed({})));
const WriteResult = Specifier.Reference.mapFields(Struct.assign({ written: Schema.Array(Schema.String) }));

class InDesignTools extends Toolkit.make(
    Tool.make('read', {
        description: 'Reads an object view with named fields, or collection members with named fields. With no fields, a viewed object reads its collections, another object every field, and a member none. slice cuts members and style runs of text',
        parameters: Schema.Struct({ target: Specifier.FromString, fields: Schema.String.pipe(Schema.NonEmptyArray, Schema.OptionFromOptionalKey), slice }),
        success: InDesignInspection,
        failure: Failure,
    }).annotate(Tool.Readonly, true),
    Tool.make('change', { description: 'Writes object fields in one undo step. One refused field rolls back the step, and the failure names each refused field by path', parameters: Schema.Struct({ target: Specifier.FromString, values: Values }), success: WriteResult, failure: Failure }),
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
    Tool.make('adjust_text', {
        description: 'Adds kerning, tracking, baseline shift, or mark offsets in one undo step. Text defaults refuse kerning',
        parameters: Schema.Struct({ target: Specifier.FromString.annotate({ description: 'Text or text container specifier, / for text defaults' }), adjustment: InDesignText.Adjustment.check(Schema.isMinProperties(1)) }),
        success: WriteResult,
        failure: Failure,
    }),
    Tool.make('proofread', {
        description: 'Lists the grammar issues of a text or text container, after it applies the given corrections in one undo step. A correction names an issue as listed, and takes its first suggestion when suggestion is absent',
        parameters: Schema.Struct({ target: Specifier.FromString, corrections: Schema.Array(InDesignText.Correction).pipe(Schema.withDecodingDefaultKey(Effect.succeed([]))) }),
        success: Schema.Struct({ issues: Schema.Array(InDesignText.GrammarIssue) }),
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
                read: ({ target, fields, slice: range }) => provide(InDesignInspection.read(target, { fields: Option.getOrUndefined(fields), ...range })),
                change: flow(change, provide),
                call: flow(call, provide),
                find_change: flow(handleFindChange, provide),
                adjust_text: flow(adjustText, provide),
                proofread: flow(proofread, provide),
                preflight: flow(preflight, provide),
            };
        }),
    );
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [HANDLERS]

const change = Effect.fn('InDesignTools.change')(function* (request: Tool.Parameters<typeof InDesignTools.tools.change>) {
    const [target, values] = yield* Effect.all([InDesign.resolve(request.target), resolveFields(request.values)]);
    const object = new InDesignObject({ object: target });
    const fieldPaths = yield* InDesign.commit(`Change ${Record.keys(request.values).join(', ')} of ${request.target.leaf}`, yield* object.prepare(values));
    return InDesignTools.tools.change.successSchema.make({ ...(yield* object.reference), written: fieldPaths });
});

const call = Effect.fn('InDesignTools.call')(function* (request: Tool.Parameters<typeof InDesignTools.tools.call>) {
    const target = yield* InDesign.resolve(request.target);
    const object = new InDesignObject({ object: target });
    const before = yield* object.reference;
    const args = yield* Effect.forEach(request.arguments, resolveValue);
    const work = yield* object.prepareCall(request.method, args, { collection: Option.getOrUndefined(request.collection), properties: yield* resolveOptional(request.properties) });
    const label = `Call ${[...Option.toArray(request.collection), request.method].join(' ')} of ${request.target.leaf}`;
    return yield* InDesign.commit(
        label,
        Effect.flatMap(work, (returned) => Fields.read(InDesignTools.tools.call.successSchema, label, () => ({ ...before, result: Option.fromUndefinedOr(returned), valid: target.isValid }))),
    );
});

const handleFindChange = Effect.fn('InDesignTools.find_change')(function* (request: Tool.Parameters<typeof InDesignTools.tools.find_change>) {
    const query = yield* Effect.all(Record.map(Struct.pick(request, ['find', 'change', 'options']), resolveOptional));
    const scopes = yield* request.scope.pipe(Option.map(InDesign.resolveAll), Effect.transposeOption);
    const { matchCount, changeCount, matches } = yield* findChange(request.mode, { ...query, ...request.slice, targets: Option.getOrUndefined(scopes) });
    return { count: { matches: matchCount, changes: changeCount }, matches };
});

const adjustText = Effect.fn('InDesignTools.adjust_text')(function* ({ target, adjustment }: Tool.Parameters<typeof InDesignTools.tools.adjust_text>) {
    const text = yield* target.isRoot ? InDesign.useSync(({ app }) => new InDesignText({ text: app.textDefaults })) : Effect.flatMap(InDesign.resolve(target), InDesignText.of);
    const fieldPaths = yield* text.adjust(adjustment);
    return InDesignTools.tools.adjust_text.successSchema.make({ ...(yield* new InDesignObject({ object: text.text }).reference), written: fieldPaths });
});

const proofread = Effect.fn('InDesignTools.proofread')(function* ({ target, corrections }: Tool.Parameters<typeof InDesignTools.tools.proofread>) {
    const text = yield* Effect.flatMap(InDesign.resolve(target), InDesignText.of);
    return { issues: yield* text.grammar(corrections) };
});

const preflight = Effect.fn('InDesignTools.preflight')(function* ({ document, profile }: Tool.Parameters<typeof InDesignTools.tools.preflight>) {
    const target = yield* document.pipe(Option.map(InDesign.document), Effect.transposeOption);
    return yield* PreflightProcess.run({ document: Option.getOrUndefined(target), profile: Option.getOrUndefined(profile) });
});

// --- [RESOLUTION]

const isSpecifier = Schema.is(Specifier);

const resolveValue = (value: Tool.Parameters<typeof InDesignTools.tools.call>['arguments'][number]): Effect.Effect<unknown, SearchError, InDesign> =>
    Match.value(value).pipe(
        Match.when({ specifier: isSpecifier }, ({ specifier }) => Effect.map(InDesign.resolveAll(specifier), (objects): unknown => (objects.length === 1 && !specifier.isCollection ? objects[0] : objects))),
        Match.when({ type: Predicate.isString, member: Predicate.isString }, ({ type, member }) => InDesign.enumerator(type, member)),
        Match.when(Array.isArray, Effect.forEach(resolveValue)),
        Match.when(Predicate.isObject, resolveFields),
        Match.orElse(Effect.succeed),
    );

const resolveFields = (values: Tool.Parameters<typeof InDesignTools.tools.change>['values']) => Effect.all(Record.map(values, resolveValue));
const resolveOptional = (values: Option.Option<Tool.Parameters<typeof InDesignTools.tools.change>['values']>) => values.pipe(Option.map(resolveFields), Effect.transposeOption, Effect.map(Option.getOrUndefined));

// --- [EXPORTS] -------------------------------------------------------------------------

export { InDesignTools };
