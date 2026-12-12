import { Declaration } from '@rasm/object-model/declaration';
import { ObjectModelError } from '@rasm/object-model/errors';
import { Specifier } from '@rasm/object-model/specifier';
import { SearchError } from '@rasm/search/errors';
import { UxpHost } from '@rasm/uxp/host';
import indesign, {
    type AnySwatch,
    type Application,
    type BaseCollection,
    type CellStyle,
    type CharacterStyle,
    type Document,
    type Enumeration,
    type Enumerator,
    type Event,
    type EventListener,
    type EventTargetDOMObject,
    type Font,
    type InDesignDOMObject,
    type InDesignEventMap,
    type Layer,
    type Link,
    type MasterSpread,
    type MenuAction,
    type ObjectStyle,
    type Page,
    type PageItem,
    type ParagraphStyle,
    type PreflightProcess,
    type ReadonlyNamedDOMObject,
    type Spread,
    type Story,
    type TableStyle,
    type Text,
    type TextDefault,
    type TextFrame,
    type TextPath,
    type XmlStory,
} from 'adobe:indesign';
import { Array, Context, Deferred, Effect, Equal, Function, flow, MutableHashSet, Option, Predicate, PubSub, Record, Result, Schema, Struct } from 'effect';
import { readModel } from '#/scripting/model.node' with { type: 'macro' };
import { runInUndoStep } from '#/scripting/undo';
import type { FindChangeMode } from '#/search/mode';

// --- [TYPES] ---------------------------------------------------------------------------

type Listened = { readonly specifier: string; readonly type: keyof InDesignEventMap };
type Member<E extends Enumeration> = [Extract<E[keyof E], Enumerator>] extends [never] ? Enumerator : Extract<E[keyof E], Enumerator>;
type EnumerationName = { readonly [K in keyof typeof indesign]: (typeof indesign)[K] extends typeof indesign.Enumeration ? K : never }[keyof typeof indesign];
type Owns<T extends { readonly [K in keyof T]: Record<K, unknown> }> = T;
type Owned = Owns<
    {
        readonly toSpecifier: InDesignDOMObject<unknown>;
        readonly createTOC: Document;
        readonly everyItem: BaseCollection<unknown, unknown, InDesignDOMObject<unknown, 'plural'> & { readonly getElements: () => InDesignDOMObject<unknown>[] }> & Pick<InDesignDOMObject<unknown>, 'constructorName'>;
        readonly name: ReadonlyNamedDOMObject<unknown>;
        readonly menuActions: Application;
        readonly invoke: MenuAction;
        readonly handler: EventListener;
        readonly documentOffset: Page;
        readonly spreadHidden: Spread;
        readonly namePrefix: MasterSpread;
        readonly layerColor: Layer;
        readonly linkResourceURI: Link;
        readonly parentColorGroup: AnySwatch;
        readonly itemLayer: PageItem;
        readonly textContainers: Story | XmlStory;
        readonly texts: InDesignDOMObject<unknown> & Pick<Text, 'texts'>;
        readonly parentTextFrames: Text;
        readonly textFrameIndex: TextFrame | TextPath;
        readonly basedOn: ParagraphStyle | CharacterStyle | ObjectStyle | TableStyle | CellStyle;
        readonly nestedGrepStyles: ParagraphStyle;
        readonly textHasOverrides: InDesignDOMObject<unknown> & Pick<Text, 'textHasOverrides'>;
        readonly parentStory: InDesignDOMObject<unknown> & Pick<Text, 'parentStory'>;
        readonly textStyleRanges: InDesignDOMObject<unknown> & Pick<Text, 'textStyleRanges'>;
        readonly postscriptName: Font;
        readonly aggregatedResults: PreflightProcess;
    } & Readonly<Record<`change${typeof FindChangeMode.Type}`, InDesignDOMObject<unknown> & Pick<Document, `${'find' | 'change'}${typeof FindChangeMode.Type}`>>>
>;

// --- [SERVICES] ------------------------------------------------------------------------

class InDesign extends Context.Service<InDesign>()('@rasm/indesign/scripting/application/InDesign', {
    make: Effect.zipWith(Schema.decodeEffect(Declaration.ModelJson)(readModel()).pipe(Effect.orDie), PubSub.unbounded<readonly [Listened, Event]>(), (declared, hub) => {
        const inherit: <T extends object>(prototype: T) => T = Object.create;
        const attached = MutableHashSet.empty<Listened>();
        return Object.assign(inherit(indesign), {
            subscribe: PubSub.subscribe(hub),
            listen: (target: EventTargetDOMObject<unknown>, type: keyof InDesignEventMap, plugin: string) => {
                const name = `${plugin}:${type}`;
                const key = { specifier: target.toSpecifier(), type };
                if (MutableHashSet.has(attached, key)) {
                    return key;
                }
                const stale = target.eventListeners.itemByName(name);
                if (stale.isValid) {
                    stale.remove();
                }
                target.eventListeners.add(
                    type,
                    (event: Event) => {
                        PubSub.publishUnsafe(hub, [key, event]);
                    },
                    false,
                    { name },
                );
                MutableHashSet.add(attached, key);
                return key;
            },
            declared,
            declaration: (kind: string) => Option.getOrElse(Record.get(declared.classes, kind), () => Declaration.Model.fields.classes.value.make({ fields: {}, methods: {} })),
            isEnumeration: (kind: string): kind is EnumerationName => Record.has(declared.enumerations, kind),
            members: <K extends EnumerationName>(name: K) =>
                Record.get(declared.enumerations, name).pipe(
                    Option.getOrElse(Array.empty<string>),
                    Array.filterMap((key) => Result.liftPredicate<unknown, void, Member<(typeof indesign)[K]>>(Reflect.get(indesign[name], key), (member): member is Member<(typeof indesign)[K]> => member instanceof indesign.Enumerator, Function.constVoid)),
                ),
        });
    }),
}) {
    // --- [PREDICATES]

    static readonly owning =
        <K extends keyof Owned>(member: K) =>
        (value: unknown): value is Owned[K] =>
            Predicate.hasProperty(value, 'toSpecifier') && Predicate.hasProperty(value, member);
    static readonly domObject = InDesign.owning('toSpecifier');
    static readonly collection = (value: unknown): value is Owned['everyItem'] => Predicate.hasProperty(value, 'everyItem');
    static readonly named = InDesign.owning('name');
    static readonly application = InDesign.owning('menuActions');
    static readonly document = InDesign.owning('createTOC');
    static readonly page = InDesign.owning('documentOffset');
    static readonly spread = InDesign.owning('spreadHidden');
    static readonly masterSpread = InDesign.owning('namePrefix');
    static readonly layer = InDesign.owning('layerColor');
    static readonly link = InDesign.owning('linkResourceURI');
    static readonly swatch = InDesign.owning('parentColorGroup');
    static readonly item = InDesign.owning('itemLayer');
    static readonly story = InDesign.owning('textContainers');
    static readonly textContainer = InDesign.owning('texts');
    static readonly text = InDesign.owning('parentTextFrames');
    static readonly textDefault = (value: unknown): value is TextDefault => InDesign.domObject(value) && value.constructorName === ('TextDefault' satisfies TextDefault['constructorName']);
    static readonly frame = InDesign.owning('textFrameIndex');
    static readonly style = InDesign.owning('basedOn');
    static readonly paragraphStyle = InDesign.owning('nestedGrepStyles');
    static readonly overridable = InDesign.owning('textHasOverrides');
    static readonly storied = InDesign.owning('parentStory');
    static readonly font = InDesign.owning('postscriptName');
    static readonly preflightProcess = InDesign.owning('aggregatedResults');
    static readonly enumerator = (value: unknown): value is Enumerator => value instanceof indesign.Enumerator;
    static readonly nothing = (value: unknown): boolean => InDesign.enumerator(value) && indesign.NothingEnum.NOTHING.equals(value);

    // --- [TYPOGRAPHY]

    static readonly stylisticSets = Array.makeBy(20, (index) => `ss${String(index + 1).padStart(2, '0')}`);

    // --- [OBJECTS]

    static readonly ancestors = (object: unknown, link: keyof Pick<Owned['basedOn'], 'parent' | 'basedOn'> = 'parent'): readonly InDesignDOMObject<unknown>[] =>
        Array.unfold(object, (above: unknown) => (InDesign.domObject(above) && !InDesign.application(above) ? Option.some([above, Reflect.get(above, link)] as const) : Option.none()));
    static readonly owner = (object: unknown): Option.Option<Document> => Array.findFirst(InDesign.ancestors(object), InDesign.document);
    static readonly current = InDesign.use(({ app }) => {
        const open = app.documents.everyItem().getElements();
        return Option.filter(Array.head(open), () => open.length === 1).pipe(
            Option.orElse(() => Option.flatMap(Option.liftThrowable((): unknown => app.activeWindow.parent)(), Option.liftPredicate(InDesign.document))),
            Effect.fromOption(() => SearchError.of({ subject: 'document', candidates: Array.map(open, (each) => each.toSpecifier()) })),
        );
    });
    static readonly selection = InDesign.use(({ app }) => Effect.try({ try: () => (app.windows.length === 0 ? [] : app.selection), catch: ObjectModelError.refused('selection') }).pipe(Effect.flatMap((selected) => SearchError.single(selected, { subject: 'selection', names: (item) => [item.toSpecifier()] }))));
    static readonly textOf = (found: unknown) => {
        const target: unknown = InDesign.text(found) || InDesign.textDefault(found) || !InDesign.textContainer(found) ? found : found.texts.item(0);
        return InDesign.text(target) || InDesign.textDefault(target) ? Effect.succeed(target) : SearchError.of({ subject: 'text', query: Option.map(Option.liftPredicate(found, InDesign.domObject), (each) => each.toSpecifier()) });
    };
    static readonly resolve = Effect.fn('resolve')(function* (specifier: Specifier) {
        const host = yield* InDesign;
        const query = Option.some(specifier.path);
        const resolvePath = (path: string): Option.Option<InDesignDOMObject<unknown> | readonly InDesignDOMObject<unknown>[]> => {
            const requested = readIdKind(path);
            const valid = (each: unknown): each is InDesignDOMObject<unknown> => InDesign.domObject(each) && each.isValid && (Option.isNone(requested) || Equal.equals(readIdKind(each.toSpecifier()), requested));
            return Option.filter(Option.liftThrowable((): unknown => host.app.doScript('resolve(arguments[0])', host.ScriptLanguage.JAVASCRIPT, [path]))(), (resolved): resolved is InDesignDOMObject<unknown> | readonly InDesignDOMObject<unknown>[] => (Array.isArray(resolved) ? resolved.every(valid) : valid(resolved)));
        };
        const listResolved = flow(resolvePath, Option.toArray, Array.flatMap(Array.ensure));
        return yield* Option.match(resolvePath(specifier.path), {
            onSome: (resolved) => Effect.succeed(specifier.root || Option.isSome(specifier.selector) || specifier.isProperty ? resolved : Array.ensure(resolved)),
            onNone: (): Effect.Effect<readonly InDesignDOMObject<unknown>[], SearchError> => {
                if (specifier.end !== undefined) {
                    return SearchError.of({ subject: 'range', query });
                }
                const container = Array.head(listResolved(specifier.parent));
                const fields = Option.match(container, { onNone: Array.empty, onSome: (at) => Record.toEntries(host.declaration(at.constructorName).fields) });
                const read = (field: string): unknown => Option.match(container, { onNone: Function.constUndefined, onSome: (at): unknown => Reflect.get(at, field) });
                return Option.match(specifier.selector, {
                    onNone: () => {
                        const held = Array.filterMap(fields, ([field, { collection }]) => (Option.isSome(collection) ? Result.succeed(read(field)) : Result.failVoid)).filter(InDesign.collection);
                        const collections = Array.flatMapNullishOr(held, (items) => items.everyItem());
                        return Array.findFirst(collections, (every) => (every.toSpecifier() === specifier.path ? Option.some(every.getElements()) : Option.none())).pipe(
                            Effect.fromOption(() => SearchError.of({ subject: 'object', query, candidates: specifier.isProperty ? [] : Array.map(collections, (every) => every.toSpecifier()) })),
                        );
                    },
                    onSome: (selector) => {
                        const siblings = listResolved(specifier.withoutSelector);
                        const sibling = Option.map(Array.head(siblings), (each) => each.constructorName);
                        return Specifier.Selector.match(selector, {
                            Index: () => SearchError.of({ subject: Array.isReadonlyArrayNonEmpty(siblings) ? `object among indexes 0 to ${siblings.length - 1}` : 'object', query }),
                            Key: () => {
                                const related = fields.flatMap(([field, { array }]) => (Option.isSome(sibling) && Equal.equals(array, sibling) ? Array.ensure<unknown>(read(field)) : [])).filter(InDesign.named);
                                return SearchError.of({ subject: 'object', query, candidates: Array.dedupe(Array.map([...siblings, ...related.filter((each) => Option.contains(specifier.name, each.name))], (each) => each.toSpecifier())) });
                            },
                        });
                    },
                });
            },
        });
    });
    static readonly locate = Effect.fnUntraced(function* (specifier: Specifier) {
        const found = yield* InDesign.resolve(specifier);
        return InDesign.domObject(found) ? found : yield* SearchError.of({ subject: 'object', query: Option.some(specifier.path) });
    });
    static readonly referenceUnsafe = (object: InDesignDOMObject<unknown>) => {
        const valid = object.isValid;
        const name: unknown = valid && InDesign.named(object) ? object.name : undefined;
        return Specifier.Reference.make({ type: object.constructorName, specifier: object.toSpecifier(), name: Option.liftPredicate(name, Predicate.isString), valid });
    };
    static readonly reference = (object: InDesignDOMObject<unknown>) => Effect.try({ try: () => InDesign.referenceUnsafe(object), catch: ObjectModelError.refused('object reference') });
    static readonly collect = (items: Owned['everyItem']) => ({ type: items.constructorName, length: items.length, specifier: Option.map(Option.fromNullishOr(items.everyItem()), (every) => every.toSpecifier()) });

    // --- [UNDO]

    static readonly suppressDialogs = InDesign.use(({ app, MeasurementUnits, UserInteractionLevels }) => UxpHost.preserve(app.scriptPreferences, { enableRedraw: false, measurementUnit: MeasurementUnits.POINTS, userInteractionLevel: UserInteractionLevels.NEVER_INTERACT }));
    static readonly commit = <A, E, R>(label: string, body: Effect.Effect<A, E, R>): Effect.Effect<A, E | ObjectModelError, R | InDesign> =>
        Effect.gen(function* () {
            const host = yield* InDesign;
            const { app, SaveOptions } = host;
            const opened = app.documents.everyItem().id;
            const outcome = yield* Deferred.make<A, E | ObjectModelError>();
            const sync = Effect.runSyncWith(yield* Effect.context<R>());
            yield* Effect.try({ try: () => runInUndoStep(host, () => sync(body.pipe(Deferred.into(outcome), Effect.andThen(Deferred.await(outcome)))), label), catch: ObjectModelError.refused(label) }).pipe(Effect.catch((error) => Deferred.fail(outcome, error)));
            return yield* Deferred.await(outcome).pipe(Effect.onError(() => Effect.forEach(Array.difference(app.documents.everyItem().id, opened), (id) => Effect.sync(() => app.documents.itemByID(id).close(SaveOptions.NO)), { discard: true })));
        });
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const readIdKind = (path: string) =>
    Schema.decodeOption(Specifier.FromString)(path).pipe(
        Option.filter(({ end, selector }) => end === undefined && Option.exists(selector, (step) => Specifier.Selector.guards.Key(step) && step.key === 'id')),
        Option.flatMap(({ steps }) => Array.last(steps)),
        Option.map(Struct.get('kind')),
    );

// --- [EXPORTS] -------------------------------------------------------------------------

export { InDesign };
