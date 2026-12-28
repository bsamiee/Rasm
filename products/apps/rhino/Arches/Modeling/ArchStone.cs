using System.Numerics;
using Rasm.Editing;
using Rasm.Geometry.Curves;
using Rasm.Geometry.Statics;
using Rasm.Masonry;
using Rasm.Masonry.Arches;
using Rasm.RhinoCommon.Documents;
using Rhino.Collections;
using Rhino.DocObjects;

namespace Arches.Modeling;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record ArchStone(Arch Bay, MasonryUnit Unit, Option<RingStone> Cut) {
    private const double Drawn = 3e-5;

    public bool IsCrown => Unit.Address is { Place: 0, Course: 0 };

    public Interval Through => new(-Unit.Kind.Projection * Bay.Length, Bay.Ring.Map(static ring => ring.Depth).IfNone(0d));

    public Seq<double> Measures
        => Seq(Through.T0, Through.T1).Bind(depth => Bay.Splayed(Unit.Face, depth).Shell.Bind(corner => {
            Point3d at = Bay.At(corner.Position) + depth * Bay.Inward;
            return Seq(at.X, at.Y, at.Z, corner.Bulge);
        })).Strict();

    public Key Identity(int row)
        => new Key.Path([new Key.Ordinal((uint)row), new Key.Ordinal(unchecked((uint)Unit.Address.Course)), new Key.Ordinal(unchecked((uint)Unit.Address.Place))]);

    // --- [READING]

    public static Fin<Seq<ArchStone>> Of(Arch bay, double tolerance)
        => from section in bay.Section.ToFin(Fault.Of(ArchReason.Line, subject: null))
           from beds in Fault.Unless(section.JointsFit, section.Stones.IsEmpty ? MasonryReason.StonesThin : MasonryReason.JointsWide, section.Ring)
           let cuts = toHashMap(section.Voussoirs(tolerance / bay.Length).Map(static stone => (stone.Address, stone)))
           select section.Units(tolerance / bay.Length, bay.Floor).Map(unit => new ArchStone(bay, unit, cuts.Find(unit.Address))).Strict();

    public static Seq<ArchStone> Shown(Arch bay) => Of(bay, Drawn * bay.Length).ToOption().IfNone([]);

    // --- [OUTLINES]

    public Seq<Complex> Face => Unit.Face.Flattened(Drawn)[0];

    public (Seq<Point3d> Front, Seq<Point3d> Back) Outline => (Bay.At(Face).Map(Bay.AtDepth(Through.T0)).Strict(), Bay.At(Face).Map(Bay.AtDepth(Through.T1)).Strict());

    public Seq<Joint> Beds => Cut.Map(static stone => Seq(stone.Start, stone.End)).IfNone([]);

    public Seq<(Point3d Front, Point3d Back)> Corners
        => Cut.Map(static stone => Seq(stone.Start, stone.End).Bind(static bed => Seq(bed.Intrados, bed.Extrados))).IfNone(() => Unit.Face.Shell.Map(static corner => corner.Position))
            .Map(at => Bay.At(at)).Map(at => (Bay.AtDepth(Through.T0)(at), Bay.AtDepth(Through.T1)(at)));

    // --- [DATA]

    public Fin<Unit> Describe(ObjectAttributes attributes, int row, Option<double> volume = default) {
        ArchivableDictionary data = new();
        string role = Unit.Kind == UnitKind.Key ? "Keystone" : Cut.IsSome ? "Voussoir" : Unit.Address.Place < 0 ? "Left jamb" : "Right jamb";
        return Fault.Unless(data.Set("Bay", row + 1) && data.Set(nameof(UnitAddress.Course), Unit.Address.Course) && data.Set(nameof(UnitAddress.Place), Unit.Address.Place)
            && data.Set("Role", role) && volume.ForAll(held => data.Set(nameof(VolumeMassProperties.Volume), held)) && Cut.ForAll(Measured)
            && attributes.UserDictionary.Set("Stone", data), RhinoReason.Unwritable, (row, Unit.Address));

        bool Measured(RingStone stone) {
            (double inside, double outside) = stone.Lengths;
            return data.Set("IntradosLength", inside * Bay.Length) && data.Set("ExtradosLength", outside * Bay.Length)
                && data.Set("StartBedAngle", stone.Start.Span.Phase) && data.Set("EndBedAngle", stone.End.Span.Phase);
        }
    }
}
