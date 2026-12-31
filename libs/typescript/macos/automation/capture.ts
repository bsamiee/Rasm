import { Effect, Schema, SchemaTransformation, Struct } from 'effect';
import { Instance } from '#/application/instance';
import { InstanceEvent } from '#/application/instance-event';
import { AutomationError } from '#/errors';
import { InterfaceElement } from '#/interface/element';
import { InterfaceQuery } from '#/interface/query';

// --- [TYPES] ---------------------------------------------------------------------------

const LongestSide = Schema.Int.check(Schema.isGreaterThan(0));
const TableCell = Schema.Struct({ text: Schema.String, frame: InterfaceElement.Frame, ...Struct.Record(['rowRange', 'columnRange'], Schema.optionalKey(Schema.Tuple([Schema.Natural, Schema.Natural]).check(Schema.makeFilter(([start, end]) => start <= end)))) });
const Image = Schema.Struct({
    png: Schema.Uint8Array,
    width: Schema.Int,
    height: Schema.Int,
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
        longestSide: Schema.OptionFromOptionalKey(LongestSide),
        mode: Schema.TaggedUnion({
            still: {
                annotations: Schema.Array(Schema.Struct({ frame: InterfaceElement.Frame, label: Schema.String, window: Schema.optionalKey(InterfaceElement.WindowNumber) })).pipe(Schema.withConstructorDefault(Effect.succeed([]))),
                text: Schema.optionalKey(Schema.Boolean),
                names: Schema.optionalKey(Schema.Boolean),
            },
            recording: { keyFrameLimit: Schema.Int.check(Schema.isGreaterThan(0)), duration: Schema.Finite.check(Schema.isGreaterThan(0)).pipe(Schema.decodeTo(Schema.Duration, SchemaTransformation.durationFromMillis)), movie: Schema.optionalKey(Schema.URL) },
        }),
    }),
) {
    static readonly Image = Image;
    static readonly LongestSide = LongestSide;
    static readonly Outcome = Schema.Struct({ frames: Schema.Array(AutomationError.Result(Image)), activation: Schema.optionalKey(Instance.ActivationState), restored: Schema.optionalKey(AutomationError.Json) });
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Capture };
