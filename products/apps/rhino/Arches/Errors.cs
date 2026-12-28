namespace Arches;

// --- [TYPES] ---------------------------------------------------------------------------

[SmartEnum]
internal sealed partial class ArchReason : IFaultReason {
    public string Message { get; }

    // --- [RISE]

    public static readonly ArchReason RadiusMissed = new("No rise gives that radius for this opening");
    public static readonly ArchReason SpanFollows = new("Smaller and the span is no opening");

    // --- [PLACE]

    public static readonly ArchReason SpanClosed = new("Narrower and it is no opening");
    public static readonly ArchReason SpringingSunk = new("The springing cannot sink below the floor");
    public static readonly ArchReason FlatOnFloor = new("Flat on the floor");
    public static readonly ArchReason JambsCross = new("Narrower and the jambs cross");
    public static readonly ArchReason JambLevel = new("Flatter than 60° and it is no side of an opening");
    public static readonly ArchReason NoArch = new("One arch is the least");
    public static readonly ArchReason TooManyBays = new("The arcade exceeds the geometry limit for this profile and stone count");
    public static readonly ArchReason PierUnmeasured = new("A pier is 0 wide or wider");
    public static readonly ArchReason RingsOverlap = new("Closer and the rings overlap");
    public static readonly ArchReason CurveShort = new("The curve is too short for these arches");
    public static readonly ArchReason CurveSetsSpan = new("The curve, bay count and piers set the span");
    public static readonly ArchReason ModelViewport = new("Place the arch in a model viewport or an active layout detail");

    // --- [STONES]

    public static readonly ArchReason NoStones = new("A line is the least, it has no stones");
    public static readonly ArchReason DepthClosed = new("Thinner and it is no stone");
    public static readonly ArchReason OrdersDeep = new("Deeper and the inner ring is no stone");

    // --- [DRAWING]

    public static readonly ArchReason SheetSmall = new("No sheet is large enough for that scale");

    // --- [GEOMETRY]

    public static readonly ArchReason Degenerate = new("Span has no length or runs along its normal");
    public static readonly ArchReason ShapeChanged = new("The transformation no longer describes an editable arch profile");
    public static readonly ArchReason Line = new("This arch is a line. Pull it outward to make stones first");
    public static readonly ArchReason WallMissed = new("No arch stands in the wall");
    public static readonly ArchReason WallLeavesOverlap = new("The opening crosses wall leaves that cannot be cut independently");
    public static readonly ArchReason OpeningHeld = new("Restore the wall before splitting its arch into separate stones");
}
