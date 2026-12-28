using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using System.Numerics;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.Imaging.Shading;

namespace Rasm.Imaging.Cameras;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record ShutterCurve([property: Description("Time from the first light to the last")] NodaTime.Duration Exposure) : IDomains<ShutterCurve> {
    public static Seq<DomainRule<ShutterCurve>> Domains { get; } = [
        DomainRule.Of(static (ShutterCurve held) => held.Exposure, static _ => new Scale(new Notation.Time(NodaTime.Duration.FromMilliseconds(1))).Above(0d) with { Usual = Some((0d, 1d / 12d)) }),
    ];

    [Description("Share of the exposure the blades take to open")]
    [Range(0f, 1f)] public float Opening { get; init; }

    [Description("Share of the exposure the blades take to close")]
    [Range(0f, 1f)] public float Closing { get; init; }

    [Description("Exposures from the pictured moment to the middle of the exposure, -0.5 to end on it")]
    [Range(-1f, 1f)] public float Phase { get; init; }

    [Description("Seconds from the first column and row to the last, as a rolling shutter reads them")]
    public Vector2 Readout { get; init; }

    public bool IsValid => Exposure >= NodaTime.Duration.Zero && Opening is >= 0f and <= 1f && Closing is >= 0f and <= 1f
        && float.IsFinite(Phase) && float.IsFinite(Readout.X) && float.IsFinite(Readout.Y);

    public imaging_shutter Parameters => new() { seconds = (float)Exposure.TotalSeconds, opening = Opening, closing = Closing, phase = Phase, readout = Readout };

    internal float Opened(float moment) {
        Vector2 blades = new Vector2(Opening, Closing) / float.Max(Opening + Closing, 1f);
        return float.Min(1f, float.Min(moment / blades.X, (1f - moment) / blades.Y));
    }
}
