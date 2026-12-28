using System.ComponentModel;
using System.Globalization;

namespace Rasm.Typography;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record TextRun(string Text, [property: Description("Whole face of the run, or none for that of the paragraph")] Option<TextFace> Face = default) {
    public Option<CultureInfo> Language { get; init; }

    [Description("Number shared by the runs of one link or chip, which a point and a box then answer as one")]
    public Option<int> Group { get; init; }

    public static implicit operator TextRun(string text) => new(text);

    public static implicit operator TextRun((string Text, TextFace Face) run) => new(run.Text, run.Face);
}
