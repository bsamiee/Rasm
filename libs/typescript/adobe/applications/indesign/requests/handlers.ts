import { ObjectModelError } from '@rasm/object-model/errors';
import { Specifier } from '@rasm/object-model/specifier';
import { SearchError } from '@rasm/search/errors';
import type { InDesignDOMObject } from 'adobe:indesign';
import { Array, Effect, Function, flow, Match, Option, Predicate, Record, Schema, Struct } from 'effect';
import type { Tool } from 'effect/ai';
import { Requests } from '#/requests/payloads';
import { InDesign } from '#/scripting/application';
import { Properties } from '#/scripting/properties';
import { findChange } from '#/search/find-change';
import { adjust } from '#/text/adjust';

// --- [OPERATIONS] ----------------------------------------------------------------------

const { tools } = Requests;
const isSpecifier = Schema.is(Specifier);
const native = (value: Tool.Parameters<typeof tools.call>['arguments'][number]): ReturnType<ReturnType<typeof Properties.decode>> =>
    Match.value(value).pipe(
        Match.when({ specifier: isSpecifier }, ({ specifier }) => InDesign.resolve(specifier)),
        Match.when({ type: Predicate.isString, member: Predicate.isString }, ({ type, member }) => Properties.member(type, member)),
        Match.when(Array.isArray, Effect.forEach(native)),
        Match.when(Predicate.isObject, nativeFields),
        Match.orElse(Effect.succeed),
    );
const nativeFields = (values: Tool.Parameters<typeof tools.change>['values']) => Effect.all(Record.map(values, native));

const Handlers = {
    change: Effect.fn('change')(function* (request: Tool.Parameters<typeof tools.change>) {
        const [located, values] = yield* Effect.all([InDesign.locate(request.target), nativeFields(request.values)]);
        const written = yield* InDesign.commit(`Change ${Record.keys(request.values).join(', ')} of ${request.target.leaf}`, yield* Properties.write(located, values));
        return tools.change.successSchema.make({ ...(yield* InDesign.reference(located)), written });
    }),
    call: Effect.fn('call')(function* (request: Tool.Parameters<typeof tools.call>) {
        const [host, found] = yield* Effect.all([InDesign, InDesign.locate(request.target)]);
        const before = yield* InDesign.reference(found);
        const { method } = request;
        const { receiver, kind } = yield* Option.match(request.collection, {
            onNone: () => Effect.succeed({ receiver: found, kind: before.type }),
            onSome: (field) =>
                Effect.try({ try: (): unknown => Reflect.get(found, field), catch: ObjectModelError.refused(`${before.specifier} ${field}`) }).pipe(
                    Effect.filterOrFail(InDesign.collection, () => SearchError.of({ subject: `collection of ${before.specifier}`, query: Option.some(field), candidates: Record.keys(Record.filter(host.declaration(before.type).fields, ({ collection }) => Option.isSome(collection))) })),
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
                Array.findFirst(InDesign.domObject),
                Effect.fromOption(() => ObjectModelError.invalid(`${kind} ${method} returned no object for properties`)()),
                Effect.flatMap((returned: InDesignDOMObject<unknown>) => Effect.flatten(Properties.write(returned, values))),
            ),
        );
        const label = `Call ${[...Option.toArray(request.collection), method].join(' ')} of ${request.target.leaf}`;
        return yield* InDesign.commit(
            label,
            Effect.try({ try: (): unknown => Reflect.apply(invoked, receiver, positioned), catch: refused }).pipe(
                Effect.tap((returned) => properties.pipe(Option.map(Function.apply(returned)), Effect.transposeOption)),
                Effect.flatMap((returned) => Properties.read(tools.call.successSchema, label, () => ({ ...before, result: Option.fromUndefinedOr(returned), valid: found.isValid }))),
            ),
        );
    }),
    findChange: Effect.fn('findChange')(function* (request: Tool.Parameters<typeof tools.find_change>) {
        const found: InDesignDOMObject<unknown> | readonly InDesignDOMObject<unknown>[] = yield* Option.match(request.scope, { onSome: InDesign.resolve, onNone: () => InDesign.current });
        const values = yield* Effect.all(Record.map(Struct.pick(request, ['find', 'change', 'options']), (fields) => fields.pipe(Option.map(nativeFields), Effect.transposeOption)));
        const { count, matches } = yield* findChange({ mode: request.mode, ...values }, Array.ensure(found));
        return { count, matches: request.slice.of(matches) };
    }),
    adjust: Effect.fn('adjust')(function* ({ target, deltas }: Tool.Parameters<typeof tools.adjust>) {
        const [{ app }, specifier] = yield* Effect.all([InDesign, Specifier.parse(target)]);
        const text = yield* specifier.root ? Effect.succeed(app.textDefaults) : Effect.flatMap(InDesign.locate(specifier), InDesign.textOf);
        const written = yield* adjust(text, deltas);
        return tools.adjust.successSchema.make({ ...(yield* InDesign.reference(text)), written });
    }),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Handlers };
