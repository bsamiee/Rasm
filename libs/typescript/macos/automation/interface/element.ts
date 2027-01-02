import { Match, Option, Schema, Struct } from 'effect';
import { Shortcut } from '#/interface/shortcut';
import { omitDefault } from '#/omit-default';
import { Timestamp } from '#/timestamp';

// --- [TYPES] ---------------------------------------------------------------------------

// --- [ATTRIBUTES]

const Point = Schema.Tuple([Schema.Finite, Schema.Finite]);
const Frame = Schema.Tuple([Point, Point]);
const Scalar = Schema.Union([Schema.Boolean, Schema.Finite, Schema.String, Frame, Schema.Struct({ date: Timestamp })]);
const Unsigned = Schema.String.check(Schema.makeFilter((text) => /^(?:0|[1-9]\d{0,19})$/v.test(text) && BigInt(text) <= 2n ** 64n - 1n, { expected: 'unsigned 64-bit decimal string' }));
const Integer = Schema.String.check(Schema.makeFilter((text) => /^(?:-?[1-9]\d{0,18}|0)$/v.test(text) && BigInt.asIntN(64, BigInt(text)).toString() === text, { expected: 'signed 64-bit decimal string' }));

const Color = Schema.Struct({ kCGColorSpace: Schema.Union([Schema.Int, Schema.String, Schema.JsonObject]), kCGColorContentHeadroom: Schema.Finite, kCGColorComponents: Schema.Array(Schema.Finite) });

const PathElement = Schema.Union([
    Schema.Struct({ move: Schema.Struct({ _0: Point }) }),
    Schema.Struct({ line: Schema.Struct({ _0: Point }) }),
    Schema.Struct({ quadratic: Schema.Struct(Struct.Record(['control', 'end'], Point)) }),
    Schema.Struct({ cubic: Schema.Struct(Struct.Record(['first', 'second', 'end'], Point)) }),
    Schema.Struct({ close: Schema.Struct({}) }),
]);

const MarkerBytes = Schema.String.check(Schema.isBase64());
const textMarkers = { textMarker: { bytes: MarkerBytes }, textMarkerRange: Struct.Record(['start', 'end'], MarkerBytes) };

const scalars = Schema.TaggedUnion({
    bool: { value: Schema.Boolean },
    real: { value: Schema.Finite },
    integer: { value: Integer },
    unsigned: { value: Unsigned },
    ...Struct.Record(['text', 'url', 'data'], { value: Schema.String }),
    date: { value: Timestamp },
    ...Struct.Record(['point', 'size'], { value: Point }),
    rect: { value: Frame },
    color: { value: Color },
    path: { elements: Schema.Array(PathElement) },
    ...textMarkers,
    range: Struct.Record(['location', 'length'], Schema.Finite),
    refused: { error: Schema.Int },
    ...Struct.Record(['null', 'malformed', 'truncated', 'unresolved'], {}),
});

type AttributeValue<Reference> =
    | typeof scalars.Type
    | { readonly _tag: 'element'; readonly id: Reference }
    | { readonly _tag: 'list'; readonly values: readonly AttributeValue<Reference>[] }
    | { readonly _tag: 'record'; readonly fields: Readonly<Record<string, AttributeValue<Reference>>> }
    | { readonly _tag: 'attributedText'; readonly value: { readonly text: string; readonly runs: readonly { readonly range: readonly [number, number]; readonly attributes: Readonly<Record<string, AttributeValue<Reference>>> }[] } };

const attributeValue = <Reference>(reference: Schema.Codec<Reference>): Schema.Codec<AttributeValue<Reference>> => {
    const nested = Schema.suspend((): Schema.Codec<AttributeValue<Reference>> => value);
    const fields = Schema.Record(Schema.String, nested);
    const runs = Schema.Struct({ range: Schema.Tuple([Schema.Natural, Schema.Natural]).annotate({ description: 'UTF-16 location and length of the run.' }), attributes: fields }).pipe(Schema.Array);
    const value: Schema.Codec<AttributeValue<Reference>> = Schema.Union([
        scalars,
        Schema.TaggedStruct('element', { id: reference }),
        Schema.TaggedStruct('list', { values: Schema.Array(nested) }),
        Schema.TaggedStruct('record', { fields }),
        Schema.TaggedStruct('attributedText', { value: Schema.Struct({ text: Schema.String, runs }) }),
    ]);
    return value;
};

const Ref = Schema.Natural;
const AttributeValue = attributeValue(Ref);

// --- [NODES]

const Locator = Schema.String;
const TextRange = Schema.Struct({ location: Schema.Natural, length: Schema.Natural }).annotate({ description: 'UTF-16 location and length.' });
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
    ...Struct.Record(['enabled', 'focused'], Schema.optionalKey(Schema.Boolean)),
    selected: Schema.optionalKey(Schema.Literals(['attribute', 'marked'])),
    frame: Schema.optionalKey(Frame),
    opens: Schema.optionalKey(Ref),
    opensPopup: Schema.optionalKey(Schema.Boolean),
    popup: Schema.optionalKey(Schema.Literals(['menu', 'listbox', 'tree', 'grid', 'dialog'])),
    alternate: Schema.optionalKey(Ref),
    placeholder: Schema.optionalKey(Schema.String),
    ...Struct.Record(['level', 'index'], Schema.optionalKey(Schema.Finite)),
    expanded: Schema.optionalKey(Schema.Boolean),
    actions: Schema.String.pipe(Schema.Array, Schema.optionalKey),
    alternateUIVisible: Schema.optionalKey(Schema.Boolean),
    disclosedBy: Schema.optionalKey(Ref),
    total: Schema.optionalKey(Schema.Natural),
    sort: Schema.optionalKey(Schema.Literals(['ascending', 'descending'])),
    column: Schema.optionalKey(Schema.String),
    scroll: Schema.optionalKey(Schema.Struct({ contentSize: Schema.optionalKey(Point), horizontalScrollBar: Schema.optionalKey(Schema.Finite), verticalScrollBar: Schema.optionalKey(Schema.Finite) })),
    selectedTextRanges: TextRange.pipe(Schema.Array, Schema.optionalKey),
    ...Struct.Record(['numberOfCharacters', 'insertionPointLineNumber'], Schema.optionalKey(Schema.Finite)),
    runs,
    invalid: Schema.optionalKey(Schema.Literals(['true', 'grammar', 'spelling'])),
    required: Schema.optionalKey(Schema.Boolean),
    current: Schema.optionalKey(Schema.Literals(['true', 'page', 'step', 'location', 'date', 'time'])),
};

const container = {
    ref: Ref,
    locator: Locator,
    kind: Schema.Literals(['window', 'dialog', 'panel', 'sheet', 'popover', 'drawer', 'prompt', 'menuBar', 'statusItem', 'menu', 'toolbar', 'web']),
    ...Struct.Record(['title', 'help', 'document'], Schema.optionalKey(Schema.String)),
    ...Struct.Record(['edited', 'fullScreen', 'minimized', 'loaded'], Schema.optionalKey(Schema.Boolean)),
    loadingProgress: Schema.optionalKey(Schema.Finite),
    window: Schema.optionalKey(WindowNumber),
    frame: Schema.optionalKey(Frame),
    layer: Schema.optionalKey(Schema.Int),
    ...Struct.Record(['closed', 'modal', 'prompting', 'truncated', 'opaque'], omitDefault(Schema.Boolean, false)),
    focused: Schema.optionalKey(Schema.Boolean),
    ...Struct.Record(['default', 'cancel', 'close'], Schema.optionalKey(Ref)),
    windowButtons: Ref.pipe(Schema.Array, Schema.optionalKey),
    text: omitDefault(Schema.Array(Schema.String), []),
    runs,
};

const option = { ref: Ref, label: Schema.String, ...Struct.map(Struct.pick(description, ['help', 'shortcut']), Schema.optionalKey) };

type Branch<Tag extends string, Fields extends Schema.Struct.Fields> = Schema.TaggedStruct<Tag, Fields>['Type'] & { readonly children: readonly InterfaceElement[] };
type InterfaceElement = Branch<'container', typeof container> | Branch<'control', typeof control> | Branch<'option', typeof option>;

const InterfaceElement = Object.assign(
    omitDefault(Schema.Array(Schema.suspend((): Schema.Codec<InterfaceElement, Schema.Json> => InterfaceElement)), []).pipe((children) => Schema.TaggedUnion({ container: { ...container, children }, control: { ...control, children }, option: { ...option, children } })),
    {
        AttributeValue,
        attributeValue,
        Description: Schema.Struct(description),
        Frame,
        intersects: ([[x, y], [width, height]]: typeof Frame.Type, [[left, top], [wide, high]]: typeof Frame.Type) => Math.max(x, left) < Math.min(x + width, left + wide) && Math.max(y, top) < Math.min(y + height, top + high),
        Locator,
        Point,
        Ref,
        Scalar,
        textMarkers,
        TextRange,
        Unsigned,
        textOf: Match.type<typeof AttributeValue.Type | undefined>().pipe(
            Match.when({ _tag: 'text' }, ({ value }) => Option.some(value)),
            Match.when({ _tag: 'attributedText' }, ({ value }) => Option.some(value.text)),
            Match.orElse(() => Option.none<string>()),
        ),
        WindowNumber,
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { InterfaceElement };
