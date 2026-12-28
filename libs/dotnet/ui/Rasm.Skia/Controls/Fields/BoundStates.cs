using Rasm.Editing.Properties;
using Rasm.Skia.Styling;

namespace Rasm.Skia.Controls.Fields;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class BoundStates {
    private static readonly View s_blank = new View.Layers { Style = new(StyleRole.Checkmark) { States = [StyleState.Mixed] } };

    extension(Bound) {
        internal static View Blank => s_blank;
    }

    extension(Bound bound) {
        internal HashSet<StyleState> Marks
            => toHashSet(Seq((Holds: bound.Changed, State: StyleState.Changed), (Holds: bound.Mixed, State: StyleState.Mixed), (Holds: bound.Refused.IsSome, State: StyleState.Refused))
                .Filter(static mark => mark.Holds)
                .Map(static mark => mark.State));
    }
}
