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
    ancestors(link: 'basedOn' | 'parent' = 'parent'): readonly InDesignDOMObject<unknown>[] {
        return Array.unfold(Reflect.get(this.object, link), (above: unknown) =>
            Option.map(
                Option.liftPredicate(above, (value): value is InDesignDOMObject<unknown> => InDesign.is.Object(value) && !InDesign.is.Application(value)),
                (at) => [at, Reflect.get(at, link)] as const,
            ),
        );
    }

    // --- [READS]

    unavailable(field: string, access: 'read' | 'write') {
        return crashes({ object: this.object, field, access });
    }
    read<S extends Schema.Top>(schema: S, computed: () => Record.ReadonlyRecord<string, unknown> = Record.empty) {
        return Fields.read(
            schema,
            this.object.toSpecifier(),
            flow(computed, (given) => ({ ...Fields.pick(schema, this.object, Record.keys(given)), ...given })),
        );
    }
    properties() {
        const { object } = this;
        const specifier = object.toSpecifier();
        return Effect.flatMap(InDesign.declaration(object.constructorName), ({ fields }) =>
            Option.match(this.unavailable(PROPERTIES, 'read'), {
                onNone: () => Effect.try({ try: (): Record.ReadonlyRecord<string, unknown> => object.properties, catch: ObjectModelError.refused(`${specifier} ${PROPERTIES}`) }),
                onSome: () =>
                    Effect.all(Record.filterMap(fields, ({ collection }, name) => (Option.isSome(collection) || Option.isSome(this.unavailable(name, 'read')) ? Result.failVoid : Result.succeed(Effect.try({ try: (): unknown => Reflect.get(object, name), catch: ObjectModelError.refused(`${specifier} ${name}`) }))))),
            }),
        );
    }
    snapshot() {
        return Effect.map(
            InDesign.declaration(this.object.constructorName),
            flow(
                Struct.get('fields'),
                Record.filterMap(({ setter }, name) => (Option.isSome(setter) && name !== PROPERTIES && Option.isNone(this.unavailable(name, 'read')) ? Result.try((): unknown => Reflect.get(this.object, name)).pipe(Result.filterOrFail(Predicate.not(InDesign.isNothing), Function.constVoid)) : Result.failVoid)),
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
        return Effect.map(decodeWrites(this, values), (writes) => accumulate(writes, ([name, written]) => Effect.as(written, name)));
    }
    write(values: Record.ReadonlyRecord<string, unknown>) {
        return Effect.flatten(this.prepare(values));
    }
    decode(value: unknown, classes: readonly string[]): Effect.Effect<unknown, SearchError, InDesign> {
        return Match.value(value).pipe(
            Match.when(
                (held: unknown): held is string => Predicate.isString(held) && Array.isReadonlyArrayNonEmpty(classes),
                (text) =>
                    Effect.partition(classes, (kind) => this.#named(kind, text)).pipe(
                        Effect.flatMap(([[native], missed]) => (native === undefined ? SearchError.from({ _tag: 'Missing' }, missed.map(({ subject }) => subject).join(' or '), { query: text, candidates: missed.flatMap(({ candidates }) => candidates) })() : Effect.succeed(native))),
                    ),
            ),
            Match.when(Array.isArray, (items: readonly unknown[]): Effect.Effect<unknown, SearchError, InDesign> => Effect.forEach(items, (item) => this.decode(item, classes))),
            Match.when(Fields.isPlain, (values): Effect.Effect<unknown, SearchError, InDesign> => Effect.all(Record.map(values, (each) => this.decode(each, [])))),
            Match.orElse((held): Effect.Effect<unknown, SearchError, InDesign> => Effect.succeed(held)),
        );
    }

    #named(kind: string, text: string): Effect.Effect<unknown, SearchError, InDesign> {
        const holder = Option.match(this.document, { onNone: () => Effect.option(InDesign.currentDocument), onSome: Effect.succeedSome });
        const findHeld = (document: Document) =>
            Effect.map(InDesign.declaration(document.constructorName), ({ fields }) => Option.orElse(
                Record.findFirst(fields, ({ array }) => Option.exists(array, (classes) => classes.length === 1 && classes.includes(kind))),
                () => Record.findFirst(fields, ({ collection }) => Option.contains(collection, kind)),
            ).pipe(Option.map(([key]): unknown => Reflect.get(document, key))));
        const findNamed = holder.pipe(
            Effect.flatMap(flow(Option.map(findHeld), Effect.transposeOption)),
            Effect.flatMap(
                flow(
                    Option.flatten,
                    Option.match({
                        onNone: (): Effect.Effect<unknown, SearchError> => Effect.succeed(text),
                        onSome: (held) => lookup((InDesign.is.Collection(held) ? held.everyItem().getElements() : Array.ensure(held)).filter(InDesign.is.Named), { subject: kind, name: text, names: (each) => [each.toSpecifier(), each.name] }),
                    }),
                ),
            ),
        );
        return Effect.flatMap(InDesign.use(Struct.get('model')), ({ enumerations }): Effect.Effect<unknown, SearchError, InDesign> => (Record.has(enumerations, kind) ? InDesign.enumerator(kind, text) : findNamed));
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const crashes = Match.type<{ readonly object: InDesignDOMObject<unknown>; readonly field: string; readonly access: 'read' | 'write' }>().pipe(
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
const accumulate = <A, B, E, R>(items: Iterable<A>, run: (item: A) => Effect.Effect<B, E, R>) => Effect.validate(items, flow(run, Effect.sandbox)).pipe(Effect.catch((error) => Effect.failCause(Cause.fromReasons(error.flatMap(Struct.get('reasons'))))));
const decodeWrites = Effect.fnUntraced(function* (target: InDesignObject, values: Record.ReadonlyRecord<string, unknown>): Effect.fn.Return<readonly (readonly [string, Effect.Effect<unknown, ObjectModelError>])[], ObjectModelError | SearchError, InDesign> {
    const { object } = target;
    const { fields } = yield* InDesign.declaration(object.constructorName);
    const specifier = object.toSpecifier();
    return yield* accumulate(
        Record.toEntries(values),
        Effect.fnUntraced(function* ([field, value]: readonly [string, unknown]) {
            const refused = ObjectModelError.refused(`${specifier} ${field}`);
            yield* Predicate.hasProperty(object, field) ? Effect.void : SearchError.from({ _tag: 'Missing' }, `field of ${specifier}`, { query: field, candidates: Record.keys(fields) })();
            yield* target.unavailable(field, Fields.isPlain(value) ? 'read' : 'write').pipe(Option.map(refused), Effect.transposeOption);
            const held: unknown = Fields.isPlain(value) ? yield* Effect.try({ try: (): unknown => Reflect.get(object, field), catch: refused }) : undefined;
            return yield* Fields.isPlain(value) && InDesign.is.Object(held)
                ? Effect.map(
                      decodeWrites(new InDesignObject({ object: held }), value),
                      Array.map(([name, write]) => [`${field}.${name}`, write] as const),
                  )
                : Effect.map(target.decode(value, Record.get(fields, field).pipe(Option.flatMap(Struct.get('setter')), Option.getOrElse(Array.empty<string>))), (native) => [[field, Effect.try({ try: () => Object.assign(object, { [field]: native }), catch: refused })] as const]);
        }),
    ).pipe(Effect.map(Array.flatten));
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { InDesignObject };
