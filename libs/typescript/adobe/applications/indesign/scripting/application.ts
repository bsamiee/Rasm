import { Declaration } from '@rasm/object-model/declaration';
import { HostError } from '@rasm/object-model/host-error';
import { Unmatched } from '@rasm/search/errors';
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
import { Array, Context, Effect, Function, Option, Predicate, PubSub, Record, Result, Schema } from 'effect';
import { readModel } from '#/scripting/declarations.node' with { type: 'macro' };
import { undoStep } from '#/scripting/undo.shared';
import type { FindChangeMode } from '#/search/records.shared';

// --- [TYPES] ---------------------------------------------------------------------------

type Member<E extends Enumeration> = [Extract<E[keyof E], Enumerator>] extends [never] ? Enumerator : Extract<E[keyof E], Enumerator>;
type MemberName<E> = Extract<keyof E, Uppercase<string>>;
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

// --- [MODELS] --------------------------------------------------------------------------

const DeclarationJson = Schema.fromJsonString(Declaration.Model);

// --- [SERVICES] ------------------------------------------------------------------------

class InDesign extends Context.Service<InDesign>()('@rasm/indesign/scripting/application/InDesign', {
    make: Effect.zipWith(Schema.decodeEffect(DeclarationJson)(readModel()).pipe(Effect.orDie), PubSub.unbounded<readonly [string, Event]>(), (declared, hub) => {
        const inherit: <T extends object>(prototype: T) => T = Object.create;
        const domObject = owning('toSpecifier');
        const application = owning('menuActions');
        const ancestors = (object: unknown, link: keyof Pick<Owned['basedOn'], 'parent' | 'basedOn'> = 'parent'): readonly InDesignDOMObject<unknown>[] => Array.unfold(object, (above: unknown) => (domObject(above) && !application(above) ? Option.some([above, Reflect.get(above, link)] as const) : Option.none()));
        const attached = new Set<string>();
        return Object.assign(inherit(indesign), {
            subscribe: PubSub.subscribe(hub),
            listen: (target: EventTargetDOMObject<unknown>, type: keyof InDesignEventMap, plugin: string) => {
                const name = `${plugin}:${type}`;
                const key = `${target.toSpecifier()} ${name}`;
                if (attached.has(key)) {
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
                attached.add(key);
                return key;
            },
            owning,
            domObject,
            collection,
            named: owning('name'),
            application,
            document: owning('createTOC'),
            page: owning('documentOffset'),
            spread: owning('spreadHidden'),
            masterSpread: owning('namePrefix'),
            layer: owning('layerColor'),
            link: owning('linkResourceURI'),
            swatch: owning('parentColorGroup'),
            item: owning('itemLayer'),
            story: owning('textContainers'),
            textContainer: owning('texts'),
            text: owning('parentTextFrames'),
            textDefault: (value: unknown): value is TextDefault => domObject(value) && value.constructorName === ('TextDefault' satisfies TextDefault['constructorName']),
            frame: owning('textFrameIndex'),
            style: owning('basedOn'),
            paragraphStyle: owning('nestedGrepStyles'),
            overridable: owning('textHasOverrides'),
            storied: owning('parentStory'),
            font: owning('postscriptName'),
            preflightProcess: owning('aggregatedResults'),
            ancestors,
            owner: (object: unknown): Option.Option<Document> => Array.findFirst(ancestors(object), owning('createTOC')),
            declared,
            declaration: (kind: string) => Option.getOrElse(Record.get(declared.classes, kind), () => Declaration.Model.fields.classes.value.make({ fields: {}, methods: {} })),
            isEnumeration: (kind: string): kind is EnumerationName => Record.has(declared.enumerations, kind),
            enumerator,
            nothing,
            members: <K extends EnumerationName>(name: K) => members(indesign[name], Option.getOrElse(Record.get(declared.enumerations, name), Array.empty<string>)),
        });
    }),
}) {
    static readonly current = InDesign.use(({ app, document }) => {
        const open = app.documents.everyItem().getElements();
        return Option.filter(Array.head(open), () => open.length === 1).pipe(
            Option.orElse(() => Option.flatMap(Option.liftThrowable((): unknown => app.activeWindow.parent)(), Option.liftPredicate(document))),
            Effect.fromOption(() => Unmatched.of({ subject: 'document', candidates: Array.map(open, (each) => each.toSpecifier()) })),
        );
    });
    static readonly selection = InDesign.use(({ app }) => Effect.try({ try: () => (app.windows.length === 0 ? [] : app.selection), catch: HostError.refused('selection') }).pipe(Effect.flatMap((selected) => Unmatched.single(selected, { subject: 'selection', names: (item) => [item.toSpecifier()] }))));
    static readonly commit = <A, E, R>(label: string, body: Effect.Effect<A, E, R>): Effect.Effect<A, E | HostError, R | InDesign> => InDesign.use((host) => undoStep(host, label, body));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const owning =
    <K extends keyof Owned>(member: K) =>
    (value: unknown): value is Owned[K] =>
        Predicate.hasProperty(value, 'toSpecifier') && Predicate.hasProperty(value, member);
const collection = (value: unknown): value is Owned['everyItem'] => Predicate.hasProperty(value, 'everyItem');
const enumerator = (value: unknown): value is Enumerator => value instanceof indesign.Enumerator;
const members = <E extends Enumeration>(found: E, named: readonly string[]) => Array.filterMap(named, (key) => Result.liftPredicate<unknown, void, Member<E>>(Reflect.get(found, key), (member): member is Member<E> => enumerator(member), Function.constVoid));
const nothing = (value: unknown): boolean => enumerator(value) && indesign.NothingEnum.NOTHING.equals(value);

// --- [EXPORTS] -------------------------------------------------------------------------

export { collection, enumerator, InDesign, type MemberName, nothing, type Owned, owning };
