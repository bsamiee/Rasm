using System.Globalization;

namespace Rasm.UI.Typography;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class TextInfoLists {
    extension(TextInfo text) {
        internal string Listed(Seq<string> items) => string.Join($"{text.ListSeparator} ", items);
    }
}
