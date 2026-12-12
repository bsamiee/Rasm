import { Schema, Struct } from 'effect';
import { omitDefault } from '#/omit-default';

// --- [TYPES] ---------------------------------------------------------------------------

type AttributeValue = (typeof scalars)[number]['Type'] | { readonly _tag: 'list'; readonly values: readonly AttributeValue[] } | { readonly _tag: 'record'; readonly fields: Readonly<Record<string, AttributeValue>> };
interface Branch<Tag extends string, Child> {
    readonly _tag: Tag;
    readonly children: readonly Child[];
}
type Element = (Schema.Struct.Type<typeof container> & Branch<'container', Element>) | (Schema.Struct.Type<typeof control> & Branch<'control', Element>) | (Schema.Struct.Type<typeof option> & Branch<'option', Element>);
interface OptionFromOptionalKeyLambda extends Struct.Lambda {
    <S extends Schema.Constraint>(self: S): Schema.OptionFromOptionalKey<S>;
    readonly '~lambda.out': this['~lambda.in'] extends Schema.Constraint ? Schema.OptionFromOptionalKey<this['~lambda.in']> : never;
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const GRAPHEMES = new Intl.Segmenter(undefined, { granularity: 'grapheme' });

// --- [MODELS] --------------------------------------------------------------------------

const Ref = Schema.Natural;
const Locator = Schema.String;
const Point = Schema.Tuple([Schema.Finite, Schema.Finite]);
const Frame = Schema.Tuple([Point, Point]);
const WindowNumber = Schema.Finite.check(Schema.isUint32());
const Value = Schema.Union([Schema.Boolean, Schema.Finite, Schema.String]);
class TextRange extends Schema.Opaque<TextRange>()(Schema.Struct({ location: Schema.Natural, length: Schema.Natural })) {}
const scalars = [
    Schema.TaggedStruct('bool', { value: Schema.Boolean }),
    Schema.TaggedStruct('integer', { value: Schema.Int }),
    Schema.TaggedStruct('real', { value: Schema.Finite }),
    Schema.TaggedStruct('text', { value: Schema.String }),
    Schema.TaggedStruct('date', { value: Schema.String }),
    Schema.TaggedStruct('url', { value: Schema.String }),
    Schema.TaggedStruct('point', { value: Point }),
    Schema.TaggedStruct('size', { value: Point }),
    Schema.TaggedStruct('rect', { value: Frame }),
    Schema.TaggedStruct('color', { red: Schema.Finite, green: Schema.Finite, blue: Schema.Finite, alpha: Schema.Finite }),
    Schema.TaggedStruct('range', { location: Schema.Int, length: Schema.Int }),
    Schema.TaggedStruct('element', { id: Schema.Int }),
    Schema.TaggedStruct('refused', { error: Schema.Int }),
] as const;
const AttributeValue: Schema.Codec<AttributeValue> = Schema.Union([
    ...scalars,
    Schema.TaggedStruct('list', { values: Schema.Array(Schema.suspend((): Schema.Codec<AttributeValue> => AttributeValue)) }),
    Schema.TaggedStruct('record', {
        fields: Schema.Record(
            Schema.String,
            Schema.suspend((): Schema.Codec<AttributeValue> => AttributeValue),
        ),
    }),
]);
const Modifier = Schema.Literals(['command', 'shift', 'option', 'control', 'function']);
const isSingleGrapheme = (text: string) => [...GRAPHEMES.segment(text)].length === 1;
const KeyCode = Schema.Natural.check(Schema.isLessThanOrEqualTo(65_535));
class Shortcut extends Schema.Opaque<Shortcut>()(
    Schema.Struct({
        key: Schema.Union([
            Schema.Literals(['return', 'enter', 'tab', 'space', 'delete', 'forwardDelete', 'escape', 'clear', 'home', 'end', 'pageUp', 'pageDown', 'left', 'right', 'down', 'up', 'help', 'contextualMenu', 'eisu', 'kana']),
            Schema.TemplateLiteral(['f', Schema.Literals([1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18, 19])]),
            Schema.String.check(Schema.makeFilter(isSingleGrapheme, { expected: 'one character or a special key name' })),
            KeyCode,
        ]),
        modifiers: omitDefault.list(Modifier),
    }),
) {}
const stated = {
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
    ...Struct.map(stated, Schema.optionalKey),
    value: Schema.optionalKey(AttributeValue),
    enabled: Schema.optionalKey(Schema.Boolean),
    focused: Schema.optionalKey(Schema.Boolean),
    selected: Schema.optionalKey(Schema.Literals(['attribute', 'marked'])),
    frame: Schema.optionalKey(Frame),
    opens: Schema.optionalKey(Ref),
    opensPopup: Schema.optionalKey(Schema.Boolean),
    popup: Schema.optionalKey(Schema.Literals(['menu', 'listbox', 'tree', 'grid', 'dialog'])),
    alternate: Schema.optionalKey(Ref),
    placeholder: Schema.optionalKey(Schema.String),
    level: Schema.optionalKey(Schema.Int),
    index: Schema.optionalKey(Schema.Natural),
    expanded: Schema.optionalKey(Schema.Boolean),
    actions: Schema.String.pipe(Schema.Array, Schema.optionalKey),
    alternateUIVisible: Schema.optionalKey(Schema.Boolean),
    disclosedBy: Schema.optionalKey(Ref),
    total: Schema.optionalKey(Schema.Natural),
    sort: Schema.optionalKey(Schema.Literals(['ascending', 'descending'])),
    column: Schema.optionalKey(Schema.String),
    scroll: Schema.optionalKey(Schema.Struct({ contentSize: Schema.optionalKey(Point), horizontalScrollBar: Schema.optionalKey(Schema.Finite), verticalScrollBar: Schema.optionalKey(Schema.Finite) })),
    selectedTextRanges: TextRange.pipe(Schema.Array, Schema.optionalKey),
    numberOfCharacters: Schema.optionalKey(Schema.Natural),
    insertionPointLineNumber: Schema.optionalKey(Schema.Natural),
    runs: Schema.Struct({ range: TextRange, text: Schema.String, attributes: Schema.Record(Schema.String, AttributeValue), frame: Schema.optionalKey(Frame) }).pipe(Schema.Array, Schema.optionalKey),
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
    closed: omitDefault(Schema.Boolean, false),
    modal: omitDefault(Schema.Boolean, false),
    prompting: omitDefault(Schema.Boolean, false),
    focused: Schema.optionalKey(Schema.Boolean),
    default: Schema.optionalKey(Ref),
    cancel: Schema.optionalKey(Ref),
    close: Schema.optionalKey(Ref),
    windowButtons: Ref.pipe(Schema.Array, Schema.optionalKey),
    text: omitDefault.list(Schema.String),
    runs: control.runs,
    truncated: omitDefault(Schema.Boolean, false),
    opaque: omitDefault(Schema.Boolean, false),
};
const option = { ref: Ref, label: Schema.String, ...Struct.map(Struct.pick(stated, ['help', 'shortcut']), Schema.optionalKey) };
const children = omitDefault.list(Schema.suspend((): Schema.Codec<Element, Schema.Json> => Element));
class Pointer extends Schema.Opaque<Pointer>()(
    Schema.Struct({
        tool: Schema.optionalKey(Schema.String),
        shortcut: Schema.optionalKey(Shortcut),
        help: Schema.optionalKey(Schema.String),
        holding: Schema.String.pipe(Schema.Array, Schema.optionalKey),
        operations: Schema.String.pipe(Schema.Array, Schema.optionalKey),
        cursor: Schema.optionalKey(Schema.TaggedUnion({ system: { name: Schema.String }, custom: { digest: Schema.String, hotSpot: Point, size: Point } })),
        draggingFrame: Schema.optionalKey(Frame),
    }),
) {}
const Condition = Schema.TaggedUnion({
    value: { at: Locator, value: Value },
    documents: { held: Schema.Boolean },
    modal: { at: Schema.optionalKey(Locator) },
});
class Opener extends Schema.Opaque<Opener>()(Schema.Struct({ container: Locator, control: Locator })) {}
const ControlDescriptor = Schema.Struct({
    ...Struct.pick(control, ['kind', 'positional']),
    role: Schema.String,
    ...Struct.map(stated, Struct.lambda<OptionFromOptionalKeyLambda>(Schema.OptionFromOptionalKey)),
    options: Schema.String.pipe(Schema.Array, Schema.OptionFromOptionalKey),
    opens: Schema.OptionFromOptionalKey(Locator),
    alternate: Schema.OptionFromOptionalKey(Locator),
    parent: Schema.OptionFromOptionalKey(Locator),
});
class Observation extends Schema.Opaque<Observation>()(
    Schema.Struct({
        build: Schema.OptionFromOptionalKey(Schema.String),
        container: Locator,
        ...Struct.pick(container, ['kind', 'modal', 'truncated']),
        title: Schema.OptionFromOptionalKey(Schema.String),
        layer: Schema.OptionFromOptionalKey(Schema.Int),
        size: Schema.OptionFromOptionalKey(Point),
        default: Schema.OptionFromOptionalKey(Locator),
        cancel: Schema.OptionFromOptionalKey(Locator),
        close: Schema.OptionFromOptionalKey(Locator),
        opened: Schema.DateTimeUtcFromString,
        at: Schema.DateTimeUtcFromString,
        opener: Schema.OptionFromOptionalKey(Opener),
        documents: Schema.Array(Schema.String),
        conditions: Schema.Array(Condition),
        controls: Schema.Record(Locator, ControlDescriptor),
        layout: Schema.Record(Locator, Frame),
        values: Schema.Record(Locator, Value),
    }),
) {}
class InterfaceTree extends Schema.Opaque<InterfaceTree>()(Schema.Struct({ sequence: Schema.Int, elements: children, pointer: Schema.optionalKey(Pointer) })) {}

const Element = Object.assign(Schema.TaggedUnion({ container: { ...container, children }, control: { ...control, children }, option: { ...option, children } }), {
    Ref,
    Locator,
    Frame,
    WindowNumber,
    Value,
    TextRange,
    AttributeValue,
    Modifier,
    KeyCode,
    Shortcut,
    Pointer,
    ReadScope: Schema.TaggedUnion({
        application: {},
        container: { ref: Ref },
        menu: { ref: Ref },
        rows: { ref: Ref, from: Schema.Natural, count: Schema.Int.check(Schema.isGreaterThan(0)) },
        text: { ref: Ref },
        menus: {},
    }),
    Condition,
    Opener,
    ControlDescriptor,
    Observation,
    InterfaceTree,
    isSingleGrapheme,
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { Element };
