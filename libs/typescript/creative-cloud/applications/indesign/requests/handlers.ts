import { isPlain } from '@rasm/object-model/encoding.es5';
import { HostError } from '@rasm/object-model/host-object';
import { Specifier } from '@rasm/object-model/specifier';
import { Unmatched } from '@rasm/search/unmatched';
import type { InDesignDOMObject } from 'adobe:indesign';
import { Array, Cause, Effect, Function, flow, Match, Option, Predicate, Record, Schema, Struct } from 'effect';
import { exportable, exportPng } from '#/export/png';
import { inspectObject, readItems } from '#/inspection/readings';
import { Inspection } from '#/inspection/records.shared';
import { livePreflight, preflight as runPreflight } from '#/preflight/preflight';
import { Adjust, Call, Change, type FindChange, type FontName, type FontSource, type Inspect, Kerns, type Preflight, type Runs, type Typeset, Value } from '#/requests/records.shared';
import { InDesign } from '#/scripting/application';
import { decode, type Failure, member, read, write } from '#/scripting/properties';
import { locate, reference, resolve } from '#/scripting/specifiers';
import { findChange as runFindChange } from '#/search/find-change';
import { findFont, fontFile, fontRecord } from '#/text/fonts';
import { adjust as adjustText, kern } from '#/text/kerning';
import { runs as styleRuns, textOf, textRange } from '#/text/runs';
import { TextSettings } from '#/text/settings';

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [VALUES]

const native = (value: unknown): Effect.Effect<unknown, Failure, InDesign> =>
    Match.value(value).pipe(
        Match.when(Schema.is(Value.Located), ({ specifier }) => resolve(specifier)),
        Match.when(Schema.is(Value.Enumerated), ({ type, member: name }) => member(type, name)),
        Match.when(Array.isArray, Effect.forEach(native)),
        Match.when(isPlain, (values) => Effect.all(Record.map(values, native))),
        Match.orElse(Effect.succeed),
    );
const nativeFields = (values: Record.ReadonlyRecord<string, unknown>) => Effect.all(Record.map(values, native));
const textTarget = Effect.fnUntraced(function* (path: string) {
    const [{ app }, specifier] = yield* Effect.all([InDesign, Schema.decodeEffect(Specifier.FromString)(path)]);
    return yield* specifier.root ? Effect.succeed(app.textDefaults) : Effect.flatMap(locate(specifier), textOf);
});

// --- [OBJECTS]

const inspect = Effect.fn('inspect')(function* ({ target, fields, slice }: Inspect) {
    const [found, host] = yield* Effect.all([resolve(target), InDesign]);
    if (!host.domObject(found)) {
        const items = yield* readItems(slice.of(found), fields);
        return yield* read(Inspection.Items, target.path, () => ({ _tag: 'Items', specifier: target.path, total: found.length, items }));
    }
    return yield* inspectObject(found, fields, slice);
});
const change = Effect.fn('change')(function* (request: Change) {
    const [located, values] = yield* Effect.all([locate(request.target), nativeFields(request.values)]);
    const written = yield* InDesign.commit(request.label, yield* write(located, values));
    return Change.Result.make({ ...(yield* reference(located)), written });
});
const call = Effect.fn('call')(function* (request: Call) {
    const [host, found] = yield* Effect.all([InDesign, locate(request.target)]);
    const before = yield* reference(found);
    const { method } = request;
    const { receiver, kind } = yield* Option.match(request.collection, {
        onNone: () => Effect.succeed({ receiver: found, kind: before.type }),
        onSome: (field) =>
            Effect.try({ try: (): unknown => Reflect.get(found, field), catch: HostError.refused(`${before.specifier} ${field}`) }).pipe(
                Effect.filterOrFail(host.collection, () => Unmatched.of({ subject: `collection of ${before.specifier}`, query: Option.some(field), candidates: Record.keys(Record.filter(host.declaration(before.type).fields, ({ collection }) => Option.isSome(collection))) })),
                Effect.map((held) => ({ receiver: held, kind: held.constructor.name })),
            ),
    });
    const { methods } = host.declaration(kind);
    const refused = HostError.refused(`${kind} ${method}`);
    const invoked = yield* Effect.try({ try: (): unknown => Reflect.get(receiver, method), catch: refused }).pipe(Effect.filterOrFail(Predicate.isFunction, () => Unmatched.of({ subject: `method of ${kind}`, query: Option.some(method), candidates: Record.keys(methods) })));
    const parameters = Option.getOrElse(Record.get(methods, method), Array.empty<readonly string[]>);
    const positioned = yield* Effect.forEach(request.arguments, (value, index) => Effect.flatMap(native(value), decode(found, Option.getOrElse(Array.get(parameters, index), Array.empty<string>))));
    const supplied = yield* Effect.transposeOption(Option.map(request.properties, nativeFields));
    const properties = Option.map(supplied, (values) =>
        flow(
            Array.ensure<unknown>,
            Array.findFirst(host.domObject),
            Effect.fromOption(Function.constant(new Cause.IllegalArgumentError(`${kind} ${method} returned no object for properties`))),
            Effect.flatMap((returned: InDesignDOMObject<unknown>) => Effect.flatten(write(returned, values))),
        ),
    );
    return yield* InDesign.commit(
        request.label,
        Effect.try({ try: (): unknown => Reflect.apply(invoked, receiver, positioned), catch: refused }).pipe(
            Effect.tap((returned) => Effect.transposeOption(Option.map(properties, Function.apply(returned)))),
            Effect.flatMap((returned) => read(Call.Result, request.label, () => ({ ...before, result: Option.fromUndefinedOr(returned), valid: found.isValid }))),
        ),
    );
});

// --- [SEARCH]

const findChange = Effect.fn('findChange')(function* (request: FindChange) {
    const found: InDesignDOMObject<unknown> | readonly InDesignDOMObject<unknown>[] = yield* Option.match(request.scope, { onSome: resolve, onNone: () => InDesign.current });
    const values = yield* Effect.all(Record.map(Struct.pick(request, ['find', 'change', 'options']), (fields) => Effect.transposeOption(Option.map(fields, nativeFields))));
    const { count, matches } = yield* runFindChange({ mode: request.mode, ...values }, Array.ensure(found));
    return { count, matches: request.slice.of(matches) };
});
const preflight = Effect.fn('preflight')(function* ({ document, profile }: Preflight) {
    const host = yield* InDesign;
    const targets = yield* Option.match(document, {
        onNone: () => livePreflight,
        onSome: (specifier) =>
            Effect.map(
                Effect.filterOrElse(resolve(specifier), host.document, () => Unmatched.of({ subject: 'open document', query: Option.some(specifier.path), candidates: Array.map(host.app.documents.everyItem().getElements(), (each) => each.toSpecifier()) })),
                Array.of,
            ),
    });
    return yield* runPreflight(targets, profile);
});
const render = Effect.fn('render')(function* (target: Specifier, path: string) {
    const host = yield* InDesign;
    const found = yield* Effect.filterOrFail(resolve(target), exportable(host), () => Unmatched.of({ subject: 'document, document page, spread, or page item', query: Option.some(target.path) }));
    return yield* exportPng(found, path);
});

// --- [TYPESETTING]

const adjust = Effect.fn('adjust')(function* ({ target, deltas }: Adjust) {
    const text = yield* textTarget(target);
    const written = yield* adjustText(text, deltas);
    return Adjust.Result.make({ ...(yield* reference(text)), written });
});
const kerns = Effect.fn('kerns')(function* ({ target, restore, kerns: rows }: Kerns) {
    const text = yield* Effect.flatMap(textTarget(target), textRange);
    const written = yield* kern(text, restore, rows);
    return Kerns.Result.make({ ...(yield* reference(text)), written });
});
const runs = ({ target }: Runs) => Effect.flatMap(textTarget(target), styleRuns);
const typeset = ({ target, settings }: Typeset) => Effect.flatMap(textTarget(target), (text) => Option.match(settings, { onNone: () => TextSettings.read(text), onSome: (requested) => TextSettings.change(text, requested) }));
const font = ({ name }: FontName) => Effect.flatMap(findFont(name), fontRecord);
const fontSource = ({ name, text, file }: FontSource) => Effect.flatMap(findFont(name), (face) => fontFile(face, text, file));

// --- [EXPORTS] -------------------------------------------------------------------------

export { adjust, call, change, findChange, font, fontSource, inspect, kerns, preflight, render, runs, typeset };
