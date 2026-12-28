using System.ComponentModel;
using Rasm.ClangSharp;
using Rasm.Imaging.Shading;
using Rasm.Materials.Designs;

namespace Rasm.Materials.Layouts;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("Numbers a host gives a surface. Every draw of its stages starts from them, so two walls of one design differ. All 0 leaves the design as it is alone")]
public readonly record struct SurfaceIdentity(uint Object, uint Instance = 0u, uint Face = 0u);

[Description("Lot of a layout with how often it is drawn against the share the design gives it, 1 for just that")]
public sealed record LayoutLot(LayoutEntry Lot, double Weight);

[Description("What belongs to a surface and not to its design. A bake, a scene and a list of units that take the same one lay the same units")]
public sealed record MaterialInstance(SurfaceIdentity Identity = default) {
    [Description("Walls on which the units stand as they were set out, each known by the number of its object. One alone serves every object")]
    public Seq<LayoutWall> Walls { get; init; }

    [Description("Strokes painted on this surface, by the name of the field of the design that reads them. One the design has no such field for shows nowhere")]
    public HashMap<string, Seq<field_waypoint>> Strokes { get; init; }

    [Description("How much more or less often the units of this surface are drawn from each lot than the design says, as MaterialOrder.Weighed finds it for a wall that has to hold its counts. Shares and packs stay the design's, and one with other lots is drawn as it is")]
    public Seq<LayoutLot> Lots { get; init; }

    public static MaterialInstance Of(LayoutWall wall) => new(new SurfaceIdentity(wall.Object)) { Walls = [wall] };

    internal unsafe material_instance* Parameters(MaterialDesign.Held design, PinnedMemory pins) {
        Seq<material_lot> lots = toSeq((Lots.IsEmpty ? [] : design.Steps).Bind(static step => step.Records.Filter(static held => MaterialPath.Names<material_lot>(held.Record))
            .Choose(held => step.Record<material_lot>(held.Path))).DistinctBy(static lot => lot.name)).Strict();
        material_unit_object* walls = pins.Of<material_unit_object>(Walls.Map(wall => wall.Parameters(pins)).ToArray());
        material_node[] given = [
            .. (Walls.IsEmpty ? [] : design.Steps).Bind(step => design.Library.Listing.Places(step.Stage)
                .Filter(static place => place.Parameter is MaterialParameter.Rows { Record: nameof(material_unit_object) } && place.Around.ForAll(static outer => outer.Entry.IsNone))
                .Map(place => $"{step.Place}.{place.Path}")).Map(place => new material_node {
                place = pins.Text(place), stage = pins.Text(nameof(material_unit_object)), record = walls, size = (nuint)(Walls.Count * sizeof(material_unit_object)),
            }),
            .. lots.IsEmpty || toHashSet(lots.Map(static lot => lot.name)) != toHashSet(Lots.Map(static lot => lot.Lot.Number)) ? [] : Seq(new material_node {
                stage = pins.Text(nameof(material_lot)), size = (nuint)(lots.Count * sizeof(material_lot)),
                record = pins.Of<material_lot>(lots.Map(lot => lot with { share = lot.share * (float)Lots.Find(row => row.Lot.Number == lot.name).Map(static row => row.Weight).IfNone(1d) }).ToArray()),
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
