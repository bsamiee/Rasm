using System.ComponentModel;
using Rasm.Imaging.Pixels;

namespace Rasm.Imaging.Filters;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record ToneEqualization(
    int Columns, int Rows,
    [property: Description("Stops around middle gray the histogram covers")] LevelRange Range,
    [property: Description("Greatest gain in contrast")] float Limit,
    [property: Description("Share of the equalized level taken")] float Amount);
