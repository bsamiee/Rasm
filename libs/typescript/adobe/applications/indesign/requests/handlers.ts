import { HostError } from '@rasm/object-model/errors';
import { Specifier } from '@rasm/object-model/specifier';
import { Unmatched } from '@rasm/search/errors';
import type { InDesignDOMObject } from 'adobe:indesign';
import { Array, Cause, Effect, Function, flow, Match, Option, Predicate, Record, Schema, Struct } from 'effect';
import { Adjust, Call, Change, Enumerated, type FindChange, Located } from '#/requests/records.shared';
import { InDesign } from '#/scripting/application';
import { Properties } from '#/scripting/properties';
import { findChange } from '#/search/find-change';
import { adjust } from '#/text/kerning';
import { textOf } from '#/text/runs';

// --- [OPERATIONS] ----------------------------------------------------------------------

const native = (value: unknown): ReturnType<ReturnType<typeof Properties.decode>> =>
    Match.value(value).pipe(
        Match.when(Schema.is(Located), ({ specifier }) => InDesign.resolve(specifier)),
        Match.when(Schema.is(Enumerated), ({ type, member }) => Properties.member(type, member)),
        Match.when(Array.isArray, Effect.forEach(native)),
        Match.when(Predicate.isObject, (values) => Effect.all(Record.map(values, native))),
        Match.orElse(Effect.succeed),
    );
const nativeFields = (values: Record.ReadonlyRecord<string, unknown>) => Effect.all(Record.map(values, native));

// --- [COMPOSITION] ---------------------------------------------------------------------

const Handlers = {
    change: Effect.fn('change')(function* (request: Change) {
        const [located, values] = yield* Effect.all([InDesign.locate(request.target), nativeFields(request.values)]);
        const written = yield* InDesign.commit(request.label, yield* Properties.write(located, values));
        return Change.Result.make({ ...(yield* InDesign.reference(located)), written });
    }),
    call: Effect.fn('call')(function* (request: Call) {
        const [host, found] = yield* Effect.all([InDesign, InDesign.locate(request.target)]);
        const before = yield* InDesign.reference(found);
        const { method } = request;
        const { receiver, kind } = yield* Option.match(request.collection, {
            onNone: () => Effect.succeed({ receiver: found, kind: before.type }),
            onSome: (field) =>
                Effect.try({ try: (): unknown => Reflect.get(found, field), catch: HostError.refused(`${before.specifier} ${field}`) }).pipe(
                    Effect.filterOrFail(InDesign.collection, () => Unmatched.of({ subject: `collection of ${before.specifier}`, query: Option.some(field), candidates: Record.keys(Record.filter(host.declaration(before.type).fields, ({ collection }) => Option.isSome(collection))) })),
                    Effect.map((held) => ({ receiver: held, kind: held.constructorName })),
                ),
        });
        const { methods } = host.declaration(kind);
        const refused = HostError.refused(`${kind} ${method}`);
        const invoked = yield* Effect.try({ try: (): unknown => Reflect.get(receiver, method), catch: refused }).pipe(Effect.filterOrFail(Predicate.isFunction, () => Unmatched.of({ subject: `method of ${kind}`, query: Option.some(method), candidates: Record.keys(methods) })));
        const parameters = Option.getOrElse(Record.get(methods, method), Array.empty<readonly string[]>);
        const positioned = yield* Effect.forEach(request.arguments, (value, index) => Effect.flatMap(native(value), Properties.decode(found, Option.getOrElse(Array.get(parameters, index), Array.empty<string>))));
        const supplied = yield* request.properties.pipe(Option.map(nativeFields), Effect.transposeOption);
        const properties = Option.map(supplied, (values) =>
            flow(
                Array.ensure<unknown>,
                Array.findFirst(InDesign.domObject),
                Effect.fromOption(Function.constant(new Cause.IllegalArgumentError(`${kind} ${method} returned no object for properties`))),
                Effect.flatMap((returned: InDesignDOMObject<unknown>) => Effect.flatten(Properties.write(returned, values))),
            ),
        );
        return yield* InDesign.commit(
            request.label,
            Effect.try({ try: (): unknown => Reflect.apply(invoked, receiver, positioned), catch: refused }).pipe(
                Effect.tap((returned) => properties.pipe(Option.map(Function.apply(returned)), Effect.transposeOption)),
                Effect.flatMap((returned) => Properties.read(Call.Result, request.label, () => ({ ...before, result: Option.fromUndefinedOr(returned), valid: found.isValid }))),
            ),
        );
    }),
    findChange: Effect.fn('findChange')(function* (request: FindChange) {
        const found: InDesignDOMObject<unknown> | readonly InDesignDOMObject<unknown>[] = yield* Option.match(request.scope, { onSome: InDesign.resolve, onNone: () => InDesign.current });
        const values = yield* Effect.all(Record.map(Struct.pick(request, ['find', 'change', 'options']), (fields) => fields.pipe(Option.map(nativeFields), Effect.transposeOption)));
        const { count, matches } = yield* findChange({ mode: request.mode, ...values }, Array.ensure(found));
        return { count, matches: request.slice.of(matches) };
    }),
    adjust: Effect.fn('adjust')(function* ({ target, deltas }: Adjust) {
        const [{ app }, specifier] = yield* Effect.all([InDesign, Schema.decodeEffect(Specifier.FromString)(target)]);
        const text = yield* specifier.root ? Effect.succeed(app.textDefaults) : Effect.flatMap(InDesign.locate(specifier), textOf);
        const written = yield* adjust(text, deltas);
        return Adjust.Result.make({ ...(yield* InDesign.reference(text)), written });
    }),
} as const;

// --- [EXPORTS] -------------------------------------------------------------------------

export { Handlers };
