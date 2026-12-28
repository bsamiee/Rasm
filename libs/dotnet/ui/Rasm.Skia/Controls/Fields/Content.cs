using Rasm.Editing.Fields;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Styling;

namespace Rasm.Skia.Controls.Fields;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class ContentDrawing {
    extension<T>(Content<T> content) where T : notnull {
        public HashSet<StyleState> States
            => content switch {
                Content<T>.Pending => [StyleState.Busy],
                Content<T>.Ready or Content<T>.Empty => [],
                Content<T>.Failed => [StyleState.Refused],
            };

        public View Drawn(Func<T, View> ready)
            => content switch {
                Content<T>.Pending pending => pending.Prior.Map(value => ready(value).WithState(StyleState.Busy))
                    .IfNone(() => new ProgressIndicator(pending.Work.IfNone(new Progress.Waiting()))),
                Content<T>.Ready held => ready(held.Value),
                Content<T>.Empty or Content<T>.Failed => content.Message.Map(static text => (View)new View.Text(text) { Role = TypeRole.Note }).IfNone(static () => new View.Layers()) with {
                    Style = ElementStyle.None with { States = content.States },
                    Spoken = Accessible.Derived with { Role = AccessRole.Status },
                },
            };
    }
}
