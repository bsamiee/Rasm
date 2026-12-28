using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Events;
using Rhino;

namespace Rasm.RhinoCommon.Viewport;

// --- [TYPES] ---------------------------------------------------------------------------

public closed record ViewEvent {
    public sealed record DisplayModeWritten(Guid Mode) : ViewEvent;

    public sealed record BeforePostReadViewUpdate(RhinoDoc Document, bool Merge) : ViewEvent;

    public static EventFamily<ViewEvent> Events { get; } = new(
        nameof(ViewEvent),
        static raised => raised switch {
            DisplayModeWritten => None,
            BeforePostReadViewUpdate { Document: var document } => Some(document.RuntimeSerialNumber),
        },
        EventRow.Of<ViewEvent, RaisedEvent.OfId, DisplayModeWritten>(rhino_event_flags.display_mode_written, static raised => Some(new DisplayModeWritten(raised.Id))),
        EventRow.Of<ViewEvent, RaisedEvent.OfDocument, BeforePostReadViewUpdate>(
            rhino_event_flags.before_post_read_view_update,
            static raised => raised.Document.Map(document => new BeforePostReadViewUpdate(document, raised.Merge))));
}
