using System.ComponentModel;
using Rasm.Masonry;
using Rasm.RhinoCommon.Documents;

namespace Arches;

// --- [TYPES] ---------------------------------------------------------------------------

[SmartEnum]
internal sealed partial class ArchReason : IFaultReason {
    public string Message { get; }

    [Description("What a person reads of a refusal: the sentence alone, without the values it was raised for")]
    internal static string Said(Error error)
        => LocalText.Of((error.Reasons<ArchReason>().Map(static reason => reason.Message) + error.Reasons<MasonryReason>().Map(static reason => reason.Message)).Head.IfNone(error.Message)).Local;

    // --- [RISE]

    public static readonly ArchReason RadiusMissed = new("No rise gives that radius for this opening");
    public static readonly ArchReason SpanFollows = new("Lower and the opening closes");

    // --- [PLACE]

    public static readonly ArchReason SpanClosed = new("Narrower and it is no opening");
    public static readonly ArchReason FeetSunk = new("The feet of an arch cannot sink below the floor");
    public static readonly ArchReason FlatOnFloor = new("Flat on the floor");
    public static readonly ArchReason JambsCross = new("Narrower and the sides cross behind the face");
    public static readonly ArchReason JambLevel = new("Flatter than 60° and it is no side of an opening");
    public static readonly ArchReason NoArch = new("One arch is the least");
    public static readonly ArchReason TooManyArches = new("More and the row has too many stones to draw");
    public static readonly ArchReason PierUnmeasured = new("A pier is 0 wide or wider");
    public static readonly ArchReason RingsOverlap = new("Closer and the rings overlap");
    public static readonly ArchReason CurveShort = new("The curve is too short for these arches");
    public static readonly ArchReason CurveSetsSpan = new("The curve, the number of arches and the piers set the span");
    public static readonly ArchReason ModelViewport = new("Pick in a view of the model, or in an active detail of a layout");

    // --- [STONES]

    public static readonly ArchReason NoStones = new("A line is the least, it has no stones");
    public static readonly ArchReason DepthClosed = new("Thinner and it is no stone");
    public static readonly ArchReason OrdersDeep = new("Deeper and the inner ring is no stone");

    // --- [DRAWING]

    public static readonly ArchReason SheetSmall = new("No sheet is large enough for that scale");

    // --- [GEOMETRY]

    public static readonly ArchReason FeetMeet = new("An arch needs two feet apart and a side to face");
    public static readonly ArchReason ShapeChanged = new("Stretched like that it is no arch that can be edited");
    public static readonly ArchReason Line = new("This arch is a line. Pull it outward to make stones first");
    public static readonly ArchReason WallMissed = new("No arch stands in the wall");
    public static readonly ArchReason WallLeavesOverlap = new("The arch reaches into the next leaf of the wall, and neither can be cut alone");
    public static readonly ArchReason OpeningHeld = new("Restore the wall first, as its opening follows this arch");
}
