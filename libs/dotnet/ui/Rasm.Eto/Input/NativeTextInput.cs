using Rasm.Skia.Input;
using SkiaSharp;

namespace Rasm.Eto.Input;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class NativeTextInput {
    extension(TextSession session) {
        internal InputEvent.TextInput Stamp(InputEvent.TextInput input)
            => input with { Field = session.Field, Revision = session.Revision };

        internal SKRect FirstLine(int start, int end)
            => session.Geometry.Map(geo => geo.FirstVisualLine(start, end)).IfNone(() => session.Bounds(start, end));
    }
}
