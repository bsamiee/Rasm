using System.Collections.Generic;
using System.ComponentModel;
using System.Numerics;
using Rasm.ClangSharp;
using Rasm.Editing.Values;
using Rasm.Geometry.Curves;
using Rasm.Imaging.Shading;
using Rasm.Materials.Designs;

namespace Rasm.Materials.Layouts;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("Numbers a host gives a surface. Every draw of its stages starts from them, so two walls of one design differ. All 0 leaves the design as it is alone")]
public readonly record struct SurfaceIdentity(uint Object, uint Instance = 0u, uint Face = 0u);

[Description("Lot of a layout with how often it is drawn against the share the design gives it, 1 for just that")]
public sealed record LayoutLot(LayoutEntry Lot, double Weight) {
    [Description("Kind this weight serves. Omit for all kinds without a mix of their own")]
    public Option<LayoutEntry> Kind { get; init; }
}

[Description("Share of a lot among units of one kind, or among all kinds without a mix of their own")]
public sealed record LayoutShare(LayoutEntry Lot, double Share, Option<LayoutEntry> Kind = default) {
    [Description("Lots and shares the design draws from, including the mixes it gives to individual kinds")]
    public static Seq<LayoutShare> Of(MaterialDesign design) {
        FrozenDictionary<uint, LayoutEntry> names = design.Names.Map(LayoutEntry.Of).DistinctBy(static entry => entry.Number).ToFrozenDictionary(static entry => entry.Number);
        return design.Bound.Map(Rows).IfFail([]).Map(lot => new LayoutShare(Entry(lot.name), lot.share, lot.kind is 0u ? None : Some(Entry(lot.kind)))).Strict();

        LayoutEntry Entry(uint number) => names.GetValueOrDefault(number) ?? new LayoutEntry(number, None);
    }

    internal static unsafe Seq<material_lot> Rows(MaterialDesign.Held design)
        => design.Retained(() => toSeq(design.Steps.Bind(static step => step.Records.Filter(static held => MaterialPath.Names<material_units>(held.Record))
            .Choose(held => step.Record<material_units>(held.Path))).Bind(Mix).DistinctBy(static lot => (lot.kind, lot.name))).Strict());

    private static unsafe Seq<material_lot> Mix(material_units units) {
        Seq<material_unit_kind> kinds = toSeq(new ReadOnlySpan<material_unit_kind>(units.bond.kinds.first, (int)units.bond.kinds.count).ToArray()).Filter(static kind => kind.lots.count > 0u).Strict();
        Seq<material_zone> zones = toSeq(new ReadOnlySpan<material_zone>(units.zones.first, (int)units.zones.count).ToArray());
        return zones.Bind(static zone => Lots(zone.lots)) + Lots(units.lots).Filter(lot => kinds.ForAll(kind => kind.name != lot.kind)) + kinds.Bind(static kind => {
            Seq<material_lot> own = Lots(kind.lots);
            uint served = own.Exists(lot => lot.kind == kind.name) ? kind.name : 0u;
            return own.Filter(lot => lot.kind == served).Map(lot => lot with { kind = kind.name });
        });

        static Seq<material_lot> Lots(material_lot_rows rows) => toSeq(new ReadOnlySpan<material_lot>(rows.first, (int)rows.count).ToArray());
    }
}

[Description("Letters for a bond drawing in reading order. Columns follow the drawing, numbers count from one in its list of letters")]
public sealed record LayoutMarks(int Columns, int Rows) {
    [Description("Read the middle of every place in a unit square, from the top left")]
    public Seq<uint> Sample(Func<Complex, uint> letter) => toSeq(Enumerable.Range(0, Columns * Rows).Select(index =>
        letter(new Complex(MaterialTypes.material_cell_middle((uint)(index % Columns), (uint)Columns), MaterialTypes.material_cell_middle((uint)(index / Columns), (uint)Rows))))).Strict();

    public Seq<uint> Picture<T>(CellGrid<T> picture, Func<T, uint> letter) where T : notnull
        => Sample(at => letter(picture.Cells[Pixel(at.Imaginary, picture.Rows) * picture.Columns + Pixel(at.Real, picture.Columns)]));

    [Description("A round stroke in drawing squares, from the top left")]
    public Seq<uint> Stroke(ArcChain path, double width, uint ink, uint ground)
        => Sample(at => path.Closest(new Complex(at.Real * Columns, at.Imaginary * Rows)).Exists(hit => hit.Distance <= width / 2d) ? ink : ground);

    public Seq<uint> Filled(ArcPolygon outline, uint ink, uint ground)
        => Sample(at => outline.Contains(new Complex(at.Real * Columns, at.Imaginary * Rows)) ? ink : ground);

    private static int Pixel(double at, int count) => int.Min((int)(at * count), count - 1);
}

[Description("What belongs to a surface and not to its design. A bake, a scene and a list of units that take the same one lay the same units")]
public sealed record MaterialInstance(SurfaceIdentity Identity = default) {
    [Description("Walls on which the units stand as they were set out, each known by the number of its object. One alone serves every object")]
    public Seq<LayoutWall> Walls { get; init; }

    [Description("Letters shared by the bond drawings of this surface. Leave empty to keep the marks of the design")]
    public Seq<uint> Marks { get; init; }

    [Description("Strokes painted on this surface, by the name of the field of the design that reads them. One the design has no such field for shows nowhere")]
    public HashMap<string, Seq<field_waypoint>> Strokes { get; init; }

    [Description("Weights from MaterialOrder.Weighed, applied to the design's shares within each kind. A design with different kinds or lots keeps its own mix")]
    public Seq<LayoutLot> Lots { get; init; }

    public static MaterialInstance Of(LayoutWall wall) => new(new SurfaceIdentity(wall.Object)) { Walls = [wall] };

    internal unsafe material_instance* Parameters(MaterialDesign.Held design, PinnedMemory pins) {
        Seq<material_lot> lots = Lots.IsEmpty ? [] : LayoutShare.Rows(design);
        FrozenDictionary<(uint Kind, uint Lot), double> weights = Lots.ToFrozenDictionary(static row => (row.Kind.Map(static kind => kind.Number).IfNone(0u), row.Lot.Number), static row => row.Weight);
        material_unit_object* walls = pins.Of<material_unit_object>(Walls.Map(wall => wall.Parameters(pins)).ToArray());
        material_node[] given = [
            .. Marks.IsEmpty ? [] : Seq(new material_node {
                stage = pins.Text(nameof(material_bond_mark)), size = (nuint)(Marks.Count * sizeof(material_bond_mark)),
                record = pins.Of<material_bond_mark>(Marks.Map(static letter => new material_bond_mark { letter = letter }).ToArray()),
            }),
            .. (Walls.IsEmpty ? [] : design.Steps).Bind(step => design.Library.Listing.Places(step.Stage)
                .Filter(static place => place.Parameter is MaterialParameter.Rows { Record: nameof(material_unit_object) } && place.Around.ForAll(static outer => outer.Entry.IsNone))
                .Map(place => $"{step.Place}.{place.Path}")).Map(place => new material_node {
                place = pins.Text(place), stage = pins.Text(nameof(material_unit_object)), record = walls, size = (nuint)(Walls.Count * sizeof(material_unit_object)),
            }),
            .. lots.IsEmpty || lots.Count != weights.Count || lots.Exists(lot => !weights.ContainsKey((lot.kind, lot.name))) ? [] : Seq(new material_node {
                stage = pins.Text(nameof(material_lot)), size = (nuint)(lots.Count * sizeof(material_lot)),
                record = pins.Of<material_lot>(lots.Map(lot => lot with { share = lot.share * (float)weights[(lot.kind, lot.name)] }).ToArray()),
            }),
            .. design.Fields.Choose(field => from name in field.Name
                                             from points in Strokes.Find(name)
                                             from stroke in field.Record<field_stroke>()
                                             select Painted(field.Place, stroke, points)),
        ];
        return pins.Of<material_instance>(new[] {
            new material_instance {
                given = pins.Of<material_node>(given), given_count = (nuint)given.Length, @object = Identity.Object, instance = Identity.Instance, face = Identity.Face,
            },
        });

        material_node Painted(string place, field_stroke stroke, Seq<field_waypoint> points) => new() {
            place = pins.Text(place), stage = pins.Text(nameof(field_stroke)), size = (nuint)sizeof(field_stroke),
            record = pins.Of<field_stroke>(new[] { stroke with { waypoints = new() { first = pins.Of<field_waypoint>(points.ToArray()), count = (uint)points.Count } } }),
        };
    }
}
