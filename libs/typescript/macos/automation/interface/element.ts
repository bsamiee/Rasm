import { Schema, Struct } from 'effect';
import { Shortcut } from '#/interface/shortcut';
import { omitDefault } from '#/omit-default';

// --- [TYPES] ---------------------------------------------------------------------------

// --- [VALUES]

const Point = Schema.Tuple([Schema.Finite, Schema.Finite]);
const Frame = Schema.Tuple([Point, Point]);
const Scalar = Schema.Union([Schema.Boolean, Schema.Finite, Schema.String, Frame]);
const scalars = [
    Schema.TaggedStruct('bool', { value: Schema.Boolean }),
    Schema.TaggedStruct('integer', { value: Schema.Finite }),
    Schema.TaggedStruct('real', { value: Schema.Finite }),
    Schema.TaggedStruct('text', { value: Schema.String }),
    Schema.TaggedStruct('date', { value: Schema.String }),
    Schema.TaggedStruct('url', { value: Schema.String }),
    Schema.TaggedStruct('point', { value: Point }),
    Schema.TaggedStruct('size', { value: Point }),
    Schema.TaggedStruct('rect', { value: Frame }),
    Schema.TaggedStruct('color', { red: Schema.Finite, green: Schema.Finite, blue: Schema.Finite, alpha: Schema.Finite }),
    Schema.TaggedStruct('range', { location: Schema.Finite, length: Schema.Finite }),
    Schema.TaggedStruct('refused', { error: Schema.Int }),
] as const;

type AttributeValue<Reference> =
    | (typeof scalars)[number]['Type']
    | { readonly _tag: 'element'; readonly id: Reference }
    | { readonly _tag: 'list'; readonly values: readonly AttributeValue<Reference>[] }
    | { readonly _tag: 'record'; readonly fields: Readonly<Record<string, AttributeValue<Reference>>> };

const attributeValue = <Reference>(reference: Schema.Codec<Reference>): Schema.Codec<AttributeValue<Reference>> => {
    const nested = Schema.suspend((): Schema.Codec<AttributeValue<Reference>> => value);
    const value: Schema.Codec<AttributeValue<Reference>> = Schema.Union([
        ...scalars,
        Schema.TaggedStruct('element', { id: reference }),
        Schema.TaggedStruct('list', { values: Schema.Array(nested) }),
        Schema.TaggedStruct('record', { fields: Schema.Record(Schema.String, nested) }),
    ]);
    return value;
};
const AttributeValue = attributeValue(Schema.Int);

// --- [ELEMENTS]

const Ref = Schema.Natural;
const Locator = Schema.String;
const TextRange = Schema.Struct({ location: Schema.Natural, length: Schema.Natural });
const WindowNumber = Schema.Finite.check(Schema.isUint32());
const runs = Schema.Struct({ range: TextRange, text: Schema.String, attributes: Schema.Record(Schema.String, AttributeValue), frame: Schema.optionalKey(Frame) }).pipe(Schema.Array, Schema.optionalKey);
const description = {
    label: Schema.Struct({ text: Schema.String, source: Schema.optionalKey(Schema.Literals(['value', 'roleDescription', 'recognized'])) }),
    labels: Schema.Array(Schema.String),
    section: Schema.String,
    help: Schema.String,
    range: Schema.Struct({ minimum: Schema.optionalKey(Schema.Finite), maximum: Schema.optionalKey(Schema.Finite), step: Schema.optionalKey(Schema.Finite), wraps: Schema.optionalKey(Schema.Boolean) }),
    mark: Schema.String,
    shortcut: Shortcut,
    separated: Schema.Boolean,
};
const control = {
    ref: Ref,
    locator: Locator,
    kind: Schema.Literals(['action', 'toggle', 'choice', 'collection', 'row', 'number', 'measure', 'text', 'color', 'date', 'item', 'region', 'label']),
    positional: omitDefault(Schema.Boolean, false),
    group: Schema.optionalKey(Schema.Boolean),
    ...Struct.map(description, Schema.optionalKey),
    value: Schema.optionalKey(AttributeValue),
    valueDescription: Schema.optionalKey(Schema.String),
    orientation: Schema.optionalKey(Schema.Literals(['horizontal', 'vertical'])),
    composing: Schema.optionalKey(TextRange),
    enabled: Schema.optionalKey(Schema.Boolean),
    focused: Schema.optionalKey(Schema.Boolean),
    selected: Schema.optionalKey(Schema.Literals(['attribute', 'marked'])),
    frame: Schema.optionalKey(Frame),
    opens: Schema.optionalKey(Ref),
    opensPopup: Schema.optionalKey(Schema.Boolean),
    popup: Schema.optionalKey(Schema.Literals(['menu', 'listbox', 'tree', 'grid', 'dialog'])),
    alternate: Schema.optionalKey(Ref),
    placeholder: Schema.optionalKey(Schema.String),
    level: Schema.optionalKey(Schema.Finite),
    index: Schema.optionalKey(Schema.Finite),
    expanded: Schema.optionalKey(Schema.Boolean),
    actions: Schema.String.pipe(Schema.Array, Schema.optionalKey),
    alternateUIVisible: Schema.optionalKey(Schema.Boolean),
    disclosedBy: Schema.optionalKey(Ref),
    total: Schema.optionalKey(Schema.Natural),
    sort: Schema.optionalKey(Schema.Literals(['ascending', 'descending'])),
    column: Schema.optionalKey(Schema.String),
    scroll: Schema.optionalKey(Schema.Struct({ contentSize: Schema.optionalKey(Point), horizontalScrollBar: Schema.optionalKey(Schema.Finite), verticalScrollBar: Schema.optionalKey(Schema.Finite) })),
    selectedTextRanges: TextRange.pipe(Schema.Array, Schema.optionalKey),
    numberOfCharacters: Schema.optionalKey(Schema.Finite),
    insertionPointLineNumber: Schema.optionalKey(Schema.Finite),
    runs,
    invalid: Schema.optionalKey(Schema.Literals(['true', 'grammar', 'spelling'])),
    required: Schema.optionalKey(Schema.Boolean),
    current: Schema.optionalKey(Schema.Literals(['true', 'page', 'step', 'location', 'date', 'time'])),
};
const container = {
    ref: Ref,
    locator: Locator,
    kind: Schema.Literals(['window', 'dialog', 'panel', 'sheet', 'popover', 'drawer', 'prompt', 'menuBar', 'statusItem', 'menu', 'toolbar', 'web']),
    title: Schema.optionalKey(Schema.String),
    help: Schema.optionalKey(Schema.String),
    document: Schema.optionalKey(Schema.String),
    edited: Schema.optionalKey(Schema.Boolean),
    fullScreen: Schema.optionalKey(Schema.Boolean),
    minimized: Schema.optionalKey(Schema.Boolean),
    loaded: Schema.optionalKey(Schema.Boolean),
    loadingProgress: Schema.optionalKey(Schema.Finite),
    window: Schema.optionalKey(WindowNumber),
    frame: Schema.optionalKey(Frame),
    layer: Schema.optionalKey(Schema.Int),
    ...Struct.Record(['closed', 'modal', 'prompting', 'truncated', 'opaque'], omitDefault(Schema.Boolean, false)),
    focused: Schema.optionalKey(Schema.Boolean),
    default: Schema.optionalKey(Ref),
    cancel: Schema.optionalKey(Ref),
    close: Schema.optionalKey(Ref),
    windowButtons: Ref.pipe(Schema.Array, Schema.optionalKey),
    text: omitDefault(Schema.Array(Schema.String), []),
    runs,
};
const option = { ref: Ref, label: Schema.String, ...Struct.map(Struct.pick(description, ['help', 'shortcut']), Schema.optionalKey) };

interface Branch<Tag extends string> {
    readonly _tag: Tag;
    readonly children: readonly InterfaceElement[];
}
type InterfaceElement = (Schema.Struct.Type<typeof container> & Branch<'container'>) | (Schema.Struct.Type<typeof control> & Branch<'control'>) | (Schema.Struct.Type<typeof option> & Branch<'option'>);

const children = omitDefault(Schema.Array(Schema.suspend((): Schema.Codec<InterfaceElement, Schema.Json> => InterfaceElement)), []);
const InterfaceElement = Object.assign(Schema.TaggedUnion({ container: { ...container, children }, control: { ...control, children }, option: { ...option, children } }), { AttributeValue, attributeValue, Description: Schema.Struct(description), Frame, Locator, Point, Ref, Scalar, TextRange, WindowNumber });

// --- [EXPORTS] -------------------------------------------------------------------------

export { InterfaceElement };
