using Rasm.Drafting.Scales;
using Rasm.Drafting.Sheets;
using Rasm.Editing;
using Rasm.Materials.Interchange;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Render.Materials;
using Rhino;

namespace MaterialStudio.Delivery;

// --- [TYPES] ---------------------------------------------------------------------------

internal enum JointLines { ByScale, BothEdges, Middle }

internal sealed record DeliverySettings {
    public int Texels { get; init; } = 2_048;
    public int Most { get; init; } = 4_096;
    public TextureProfile Profile { get; init; } = TextureProfile.Separate;
    public BakeSide Side { get; init; } = BakeSide.Front;
    public DrawingScale Drawn { get; init; } = DrawingScale.FromTerms(1, 20).ThrowIfFail();
    public JointLines Joints { get; init; }
    public SheetSize.Standard Paper { get; init; } = SheetSize.Standard.A3;
    public SheetOrientation Orientation { get; init; } = SheetOrientation.Portrait;
    public DrawingScale Printed { get; init; } = DrawingScale.Full;
    public int Density { get; init; } = 300;
    public int Oldest { get; init; } = 30;
    internal HashMap<Key, Fin<Seq<PropertyFidelity>>> Losses { get; init; }
    internal Option<Seq<ViewedMaterial>> Viewed { get; init; }

    internal static ScaleSeries Series(DocumentUnits units)
        => units.Length.IsKnownUnitSystem(out UnitSystem system) && system is UnitSystem.Inches or UnitSystem.Feet ? ScaleSeries.Architectural : ScaleSeries.Iso5455;
}
