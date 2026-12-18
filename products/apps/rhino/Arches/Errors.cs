namespace Arches;

// --- [ERRORS] --------------------------------------------------------------------------

[SmartEnum]
internal sealed partial class ArchReason : IFaultReason {

    // --- [RISE]

    public static readonly ArchReason Sunk = new("An arch has to rise above its springing line");
    public static readonly ArchReason HalfCirclePassed = new("Past the half circle an arch is a horseshoe");
    public static readonly ArchReason HalfCircleMissed = new("Lower than a half circle an arch is segmental");
    public static readonly ArchReason NothingReturns = new("Lower and nothing returns: it is a pointed third");
    public static readonly ArchReason LobeUnfooted = new("Lower than a half circle the foot has no lobe to stand on");
    public static readonly ArchReason HaunchSinks = new("Lower and the haunch turns down before it meets the crown");
    public static readonly ArchReason HaunchStraightens = new("Higher and the haunch turns less than 45°");
    public static readonly ArchReason HaunchFolds = new("Higher and the hollow haunch folds under itself");
    public static readonly ArchReason RadiusMissed = new("No rise gives that radius for this opening");
    public static readonly ArchReason CentersMiss = new("Flatter and its five centers no longer meet");
    public static readonly ArchReason ShortOfEquilateral = new("Lower than the equilateral, take Drop");
    public static readonly ArchReason PastEquilateral = new("Higher than the equilateral, take Lancet");
    public static readonly ArchReason HalfEllipse = new("Higher than a half circle, take Elliptical");
    public static readonly ArchReason CrownLevel = new("Lower and the crown flattens to a level line");
    public static readonly ArchReason PersianPassed = new("Higher and it is the Persian arch");
    public static readonly ArchReason StonesHang = new("Lower than level the stones hang");
    public static readonly ArchReason CamberPassed = new("More camber and it is a segmental arch");
    public static readonly ArchReason SpanFollows = new("Smaller and the span is no opening");
    public static readonly ArchReason LobesFew = new("Two lobes is the fewest");
    public static readonly ArchReason LobesMany = new("The profile has too many lobes");

    // --- [PLACE]

    public static readonly ArchReason SpanClosed = new("Narrower and it is no opening");
    public static readonly ArchReason SpringingSunk = new("The springing cannot sink below the floor");
    public static readonly ArchReason FlatOnFloor = new("Flat on the floor");
    public static readonly ArchReason JambsCross = new("Narrower and the jambs cross");
    public static readonly ArchReason JambLevel = new("Flatter than 60° and it is no side of an opening");
    public static readonly ArchReason NoArch = new("One arch is the least");
    public static readonly ArchReason TooManyBays = new("The arcade exceeds the geometry limit for this profile and stone count");
    public static readonly ArchReason RingsOverlap = new("Closer and the rings overlap");
    public static readonly ArchReason CurveShort = new("The curve is too short for these arches");
    public static readonly ArchReason CurveSetsSpan = new("The curve, bay count and piers set the span");
    public static readonly ArchReason ModelViewport = new("Place the arch in a model viewport or an active layout detail");

    // --- [STONES]

    public static readonly ArchReason NoStones = new("A line is the least, it has no stones");
    public static readonly ArchReason HollowPassed = new("Thicker and the ring passes the center of a hollow arc");
    public static readonly ArchReason FootBreaks = new("Thinner than a quarter of the crown and the foot breaks");
    public static readonly ArchReason NoStone = new("One stone is the least");
    public static readonly ArchReason KeystoneAlone = new("A keystone needs a stone on each side");
    public static readonly ArchReason StonesThin = new("More and a stone is thinner than its joints");
    public static readonly ArchReason CamberExposed = new("The ring crown must stand above the camber");
    public static readonly ArchReason JointsWide = new("Wider and a joint is thicker than its stones");
    public static readonly ArchReason KeystoneSunk = new("A keystone ends level with the ring");
    public static readonly ArchReason KeystoneNarrow = new("Half a stone is the narrowest keystone");
    public static readonly ArchReason KeystoneWide = new("Two stones is the widest keystone");
    public static readonly ArchReason DepthClosed = new("Thinner and it is no stone");
    public static readonly ArchReason AbutmentFlat = new("Flatter and the end stones break off");
    public static readonly ArchReason AbutmentSteep = new("Steeper and the stones slide down");

    // --- [GEOMETRY]

    public static readonly ArchReason Degenerate = new("Span has no length or runs along its normal");
    public static readonly ArchReason ShapeChanged = new("The transformation no longer describes an editable arch profile");
    public static readonly ArchReason Line = new("This arch is a line. Pull it outward to make stones first");
    public static readonly ArchReason JointMissed = new("A joint crosses no edge of the ring");
    public static readonly ArchReason GravityOutsideSection = new("Gravity acts across the arch face");
    public static readonly ArchReason WallGravityOutsideSection = new("Wall load requires gravity toward the ring in its plane");
    public static readonly ArchReason WallMissed = new("No arch stands in the wall");
    public static readonly ArchReason WallLaterOpenings = new("The cut wall has dependent objects");
    public static readonly ArchReason WallLeavesOverlap = new("The opening crosses wall leaves that cannot be cut independently");
    public static readonly ArchReason OpeningHeld = new("Restore the wall before splitting its arch into separate stones");

    public string Message { get; }
}
