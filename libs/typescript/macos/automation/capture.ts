import { Effect, Schema } from 'effect';
import { Instance } from '#/application/instance';
import { Element } from '#/element';
import { Event } from '#/event';
import { ApplicationFailure } from '#/failure';

// --- [MODELS] --------------------------------------------------------------------------

class CaptureAnnotation extends Schema.Opaque<CaptureAnnotation>()(Schema.Struct({ frame: Element.Frame, label: Schema.String })) {}
class ScaledImage extends Schema.Opaque<ScaledImage>()(Schema.Struct({ png: Schema.Uint8Array, width: Schema.Int, height: Schema.Int })) {}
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
        at: Schema.optionalKey(Schema.DateTimeUtcFromString),
        changed: Schema.optionalKey(Element.Frame),
        markers: Schema.Union([Schema.TaggedStruct('step', { index: Schema.Int, at: Schema.DateTimeUtcFromString }), Schema.TaggedStruct('event', Event.InstanceEvent.fields)]).pipe(Schema.Array, Schema.optionalKey),
    }),
) {}
class Capture extends Schema.Opaque<Capture>()(
    Schema.Struct({
        source: Schema.TaggedUnion({ windows: { numbers: Schema.NonEmptyArray(Element.WindowNumber) }, element: { ref: Element.Ref }, region: { frame: Element.Frame } }),
        longestSide: Schema.OptionFromOptionalKey(Schema.Int.check(Schema.isGreaterThan(0))),
        mode: Schema.TaggedUnion({
            still: { annotations: Schema.Array(CaptureAnnotation).pipe(Schema.withConstructorDefault(Effect.succeed([]))) },
            recording: { keyFrameLimit: Schema.Int.check(Schema.isGreaterThan(0)), duration: Schema.DurationFromMillis, movie: Schema.optionalKey(Schema.URL) },
        }),
    }),
) {
    static readonly Annotation = CaptureAnnotation;
    static readonly Frame = CaptureFrame;
    static readonly Frames = Schema.Array(ApplicationFailure.read(CaptureFrame));
    static readonly Scaled = ScaledImage;
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { Capture, CaptureAnnotation, CaptureFrame, ScaledImage };
