using System.ComponentModel;

namespace Rasm.Imaging.Cameras;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed partial record Shutter {
    [Description("No time at all, for a picture that is not exposed over its motion")]
    public static Shutter Instant { get; } = new() { Seconds = NodaTime.Duration.Zero, ReadoutDown = NodaTime.Duration.Zero };

    [Description("Seconds from the first pixel read to the last")]
    internal double Read => double.Abs(ReadoutAcross.TotalSeconds) + double.Abs(ReadoutDown.TotalSeconds);
}
