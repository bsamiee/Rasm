namespace Rasm.Masonry;

// --- [TYPES] ---------------------------------------------------------------------------

[SmartEnum]
public sealed partial class MasonryReason : IFaultReason {
    public string Message { get; }

    // --- [PROFILES]

    public static readonly MasonryReason NameUnknown = new("No arch goes by that name");
    public static readonly MasonryReason Sunk = new("An arch has to rise above its feet");
    public static readonly MasonryReason HalfCirclePassed = new("Past the half circle an arch is a horseshoe");
    public static readonly MasonryReason HalfCircleMissed = new("Lower than a half circle an arch is segmental");
    public static readonly MasonryReason NothingReturns = new("Lower and nothing returns: it is a pointed third");
    public static readonly MasonryReason LobeUnfooted = new("Lower than a half circle the foot has no lobe to stand on");
    public static readonly MasonryReason HaunchSinks = new("Lower and the haunch turns down before it meets the crown");
    public static readonly MasonryReason HaunchStraightens = new("Higher and the haunch turns less than 45°");
    public static readonly MasonryReason HaunchFolds = new("Higher and the hollow haunch folds under itself");
    public static readonly MasonryReason CentersMiss = new("Flatter and its five centers no longer meet");
    public static readonly MasonryReason ShortOfEquilateral = new("Lower than the equilateral, take Drop");
    public static readonly MasonryReason PastEquilateral = new("Higher than the equilateral, take Lancet");
    public static readonly MasonryReason HalfEllipse = new("Higher than a half circle, take Elliptical");
    public static readonly MasonryReason CrownLevel = new("Lower and the crown flattens to a level line");
    public static readonly MasonryReason CentersLevel = new("Higher and the centers of the crown rise above the feet");
    public static readonly MasonryReason CrownTightens = new("Higher and the crown tightens to a point");
    public static readonly MasonryReason PegPassed = new("Higher and the outer peg stands in the wall past the foot");
    public static readonly MasonryReason LintelSunk = new("Lower and the lintel sits below its corbels");
    public static readonly MasonryReason LintelRaised = new("Higher and the lintel breaks through the half circle over it");
    public static readonly MasonryReason StonesHang = new("Lower than level the stones hang");
    public static readonly MasonryReason CamberPassed = new("More camber and it is a segmental arch");
    public static readonly MasonryReason LobesFew = new("Two lobes is the fewest");
    public static readonly MasonryReason LobesMany = new("The arch has too many lobes");
    public static readonly MasonryReason RiseMissing = new("The rise has to be a length");
    public static readonly MasonryReason SlopeMissing = new("The ramp needs a finite slope");
    public static readonly MasonryReason RiseFixed = new("The rise follows from how the arch is set out");
    public static readonly MasonryReason CrownFixed = new("The arch has no crown of that form");
    public static readonly MasonryReason LobesFixed = new("The arch has no lobes to count");

    // --- [RINGS]

    public static readonly MasonryReason RingClosed = new("Thinner and it is no ring");
    public static readonly MasonryReason HollowPassed = new("Thicker and the ring passes the center of a hollow arc");
    public static readonly MasonryReason FootBreaks = new("Thinner than a quarter of the crown and the foot breaks");
    public static readonly MasonryReason NoStone = new("One stone is the least");
    public static readonly MasonryReason KeystoneAlone = new("A keystone needs a stone on each side");
    public static readonly MasonryReason NothingBears = new("A strip carries nothing, so one ring has to bear");
    public static readonly MasonryReason BrickUnmeasured = new("A brick of a ring has to have a length");
    public static readonly MasonryReason CoursesLevel = new("Level up to the crown and no stone wedges the arch");
    public static readonly MasonryReason RingsThin = new("More and a ring is thinner than the joint around it");
    public static readonly MasonryReason StonesThin = new("More and a stone is thinner than its joints");
    public static readonly MasonryReason CamberExposed = new("Thinner and the camber shows through the top of the ring");
    public static readonly MasonryReason JointClosed = new("Narrower and the stones run into each other");
    public static readonly MasonryReason JointsWide = new("Wider and a joint is thicker than its stones");
    public static readonly MasonryReason KeystoneSunk = new("A keystone ends level with the ring");
    public static readonly MasonryReason KeystoneHangs = new("Lower and more of the keystone hangs than holds");
    public static readonly MasonryReason KeystoneNarrow = new("Half a stone is the narrowest keystone");
    public static readonly MasonryReason KeystoneWide = new("Two stones is the widest keystone");
    public static readonly MasonryReason AbutmentFlat = new("Flatter and the end stones break off");
    public static readonly MasonryReason AbutmentSteep = new("Steeper and the stones slide down");

    // --- [STABILITY]

    public static readonly MasonryReason GravityOutsideSection = new("The arch lies flat, so its weight pulls across it");
    public static readonly MasonryReason SeatLost = new("The pier cuts away the springer's bearing");
    public static readonly MasonryReason WallGravityOutsideSection = new("The arch hangs down, so no wall can rest on it");
    public static readonly MasonryReason LoadBroken = new("The wall above has no height or thickness");
    public static readonly MasonryReason Unstable = new("No line of thrust fits in the ring, so it cannot stand");
}
