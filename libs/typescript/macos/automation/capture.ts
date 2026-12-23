import { Duration, Effect, Schema, SchemaTransformation } from 'effect';
import { InstanceEvent } from '#/application/event';
import { Instance } from '#/application/instance';
import { AutomationError } from '#/errors';
import { Element } from '#/interface/element';

// --- [TYPES] ---------------------------------------------------------------------------

const RecognizedText = Schema.Struct({ text: Schema.String, frame: Element.Frame, imageFrame: Element.Frame, enabled: Schema.Boolean });
const RecognizedBarcode = Schema.Struct({ payload: Schema.optionalKey(Schema.String), symbology: Schema.String, frame: Element.Frame });
const RecognizedTable = Schema.Struct({ rows: Schema.Struct({ text: Schema.String, frame: Element.Frame }).pipe(Schema.Array, Schema.Array), frame: Element.Frame });
class CaptureFrame extends Schema.Opaque<CaptureFrame>()(
    Schema.Struct({
        png: Schema.Uint8Array,
        width: Schema.Int,
        height: Schema.Int,
        frame: Element.Frame,
        windows: Schema.Array(Element.WindowNumber),
        backingStore: Schema.Boolean,
        document: Schema.optionalKey(Schema.String),
        activation: Schema.optionalKey(Instance.ActivationState),
        text: RecognizedText.pipe(Schema.Array, Schema.optionalKey),
        barcodes: RecognizedBarcode.pipe(Schema.Array, Schema.optionalKey),
        tables: RecognizedTable.pipe(Schema.Array, Schema.optionalKey),
        at: Schema.optionalKey(Schema.DateTimeUtcFromString),
        changed: Schema.optionalKey(Element.Frame),
        markers: Schema.TaggedUnion({ step: { index: Schema.Int, at: Schema.DateTimeUtcFromString }, event: InstanceEvent.fields }).pipe(Schema.Array, Schema.optionalKey),
    }),
) {}
const LongestSide = Schema.Int.check(Schema.isGreaterThan(0));
class Capture extends Schema.Opaque<Capture>()(
    Schema.Struct({
        source: Schema.TaggedUnion({ windows: { numbers: Schema.NonEmptyArray(Element.WindowNumber) }, element: { ref: Element.Ref }, region: { frame: Element.Frame, window: Schema.optionalKey(Element.WindowNumber) } }),
        longestSide: Schema.OptionFromOptionalKey(LongestSide),
        mode: Schema.TaggedUnion({
            still: { annotations: Schema.Array(Schema.Struct({ frame: Element.Frame, label: Schema.String })).pipe(Schema.withConstructorDefault(Effect.succeed([]))), text: Schema.optionalKey(Schema.Boolean) },
            recording: {
                keyFrameLimit: Schema.Int.check(Schema.isGreaterThan(0)),
                duration: Schema.Finite.check(Schema.isBetween({ minimum: 0, maximum: Duration.toMillis(Duration.minutes(1)), exclusiveMinimum: true })).pipe(Schema.decodeTo(Schema.Duration, SchemaTransformation.durationFromMillis)),
                movie: Schema.optionalKey(Schema.URL),
            },
        }),
    }),
) {
    static readonly LongestSide = LongestSide;
}
class CaptureOutcome extends Schema.Opaque<CaptureOutcome>()(Schema.Struct({ frames: Schema.Array(AutomationError.Result(CaptureFrame)), restored: Schema.optionalKey(AutomationError.Stated) })) {}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Capture, CaptureFrame, CaptureOutcome };
