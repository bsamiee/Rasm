import { Effect, Schema, SchemaTransformation, Struct } from 'effect';
import { Instance } from '#/application/instance';
import { InstanceEvent } from '#/application/instance-event';
import { AutomationError } from '#/errors';
import { InterfaceElement } from '#/interface/element';
import { InterfaceQuery } from '#/interface/query';

// --- [TYPES] ---------------------------------------------------------------------------

const PositiveInteger = Schema.Int.check(Schema.isGreaterThan(0));
const Positive = Schema.Finite.check(Schema.isGreaterThan(0));
const Spacing = Schema.optionalKey(Schema.Finite.check(Schema.isGreaterThanOrEqualTo(0)));
const Component = Schema.Finite.check(Schema.isBetween({ minimum: 0, maximum: 1 }));
const Color = Schema.Struct({ ...Struct.Record(['red', 'green', 'blue'], Component), alpha: Schema.optionalKey(Component) });
const TableCell = Schema.Struct({ text: Schema.String, frame: InterfaceElement.Frame, ...Struct.Record(['rowRange', 'columnRange'], Schema.optionalKey(Schema.Tuple([Schema.Natural, Schema.Natural]).check(Schema.makeFilter(([start, end]) => start <= end)))) });

const Image = Schema.Struct({
    png: Schema.Uint8Array,
    ...Struct.Record(['width', 'height'], PositiveInteger),
    frame: InterfaceElement.Frame,
    windows: Schema.Array(InterfaceElement.WindowNumber),
    backingStore: Schema.Boolean,
    document: Schema.optionalKey(Schema.String),
    activation: Schema.optionalKey(Instance.ActivationState),
    text: Schema.Struct({ text: Schema.String, frame: InterfaceElement.Frame, imageFrame: InterfaceElement.Frame, enabled: Schema.Boolean }).pipe(Schema.Array, Schema.optionalKey),
    barcodes: Schema.Struct({ payload: Schema.optionalKey(Schema.String), symbology: Schema.String, frame: InterfaceElement.Frame }).pipe(Schema.Array, Schema.optionalKey),
    tables: Schema.Struct({ rows: TableCell.pipe(Schema.Array, Schema.Array), frame: InterfaceElement.Frame }).pipe(Schema.Array, Schema.optionalKey),
    generatedNames: Schema.Struct({ ref: InterfaceElement.Ref, frame: InterfaceElement.Frame, name: Schema.String }).pipe(Schema.Array, AutomationError.Result, Schema.optionalKey),
    at: Schema.optionalKey(Schema.DateTimeUtcFromString),
    changed: Schema.optionalKey(InterfaceElement.Frame),
    markers: Schema.TaggedUnion({ step: { index: Schema.Int, at: Schema.DateTimeUtcFromString }, event: InstanceEvent.fields }).pipe(Schema.Array, Schema.optionalKey),
});

class Capture extends Schema.Opaque<Capture>()(
    Schema.Struct({
        source: Schema.TaggedUnion({ windows: { numbers: Schema.NonEmptyArray(InterfaceElement.WindowNumber) }, element: { ref: InterfaceQuery.Target }, region: { frame: InterfaceElement.Frame, window: Schema.optionalKey(InterfaceElement.WindowNumber) } }),
        longestSide: Schema.OptionFromOptionalKey(PositiveInteger),
        mode: Schema.TaggedUnion({
            still: {
                annotations: Schema.Array(Schema.Struct({ frame: InterfaceElement.Frame, label: Schema.String, window: Schema.optionalKey(InterfaceElement.WindowNumber) })).pipe(Schema.withConstructorDefault(Effect.succeed([]))),
                annotationStyle: Schema.optionalKey(Schema.Struct({ ...Struct.Record(['fillColor', 'textColor'], Schema.optionalKey(Color)), ...Struct.Record(['fontSize', 'lineWidth'], Schema.optionalKey(Positive)), horizontalPadding: Spacing })),
                ...Struct.Record(['text', 'names'], Schema.optionalKey(Schema.Boolean)),
                labelPolicy: Schema.optionalKey(Schema.Struct({ margin: Spacing, ...Struct.Record(['maxConcurrent', 'maxWords'], Schema.optionalKey(PositiveInteger)), instructions: Schema.optionalKey(Schema.String) })),
            },
            recording: {
                keyFrameLimit: PositiveInteger,
                duration: Positive.pipe(Schema.decodeTo(Schema.Duration, SchemaTransformation.durationFromMillis)),
                movie: Schema.optionalKey(Schema.URL),
                ...Struct.Record(['showsCursor', 'showMouseClicks'], Schema.optionalKey(Schema.Boolean)),
                maxFrameRate: Schema.optionalKey(Positive),
            },
        }),
    }),
) {
    static readonly Image = Image;
    static readonly LongestSide = PositiveInteger;
    static readonly Outcome = Schema.Struct({ frames: Schema.Array(AutomationError.Result(Image)), activation: Schema.optionalKey(Instance.ActivationState), restored: Schema.optionalKey(AutomationError.Json) });
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Capture };
