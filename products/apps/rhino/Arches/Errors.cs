namespace Arches;

// --- [ERRORS] --------------------------------------------------------------------------

[SmartEnum]
internal sealed partial class ArchReason : IFaultReason {
    public static readonly ArchReason Degenerate = new("span of zero length or along its normal");
    public static readonly ArchReason RiseOutside = new("rise out of range");
    public static readonly ArchReason CrownOutside = new("crown not offered by the type");
    public static readonly ArchReason LobesOutside = new("lobe count not offered by the type");
    public static readonly ArchReason RingOutside = new("ring thickness at or below zero");
    public static readonly ArchReason RingThick = new("ring thicker than an arc radius");
    public static readonly ArchReason DepthOutside = new("depth zero or infinite");
    public static readonly ArchReason VoussoirsOutside = new("voussoir count below one");
    public static readonly ArchReason KeystoneOutside = new("keystone width at or below zero or projection below zero");
    public static readonly ArchReason BedOutside = new("bed joint crossing no ring curve");

    public string Message { get; }
}
