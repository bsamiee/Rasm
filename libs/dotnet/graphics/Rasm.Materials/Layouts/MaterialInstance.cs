using System.ComponentModel;
using Rasm.ClangSharp;
using Rasm.Imaging.Shading;
using Rasm.Materials.Designs;

namespace Rasm.Materials.Layouts;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("Numbers a host gives a surface. Every draw of its stages starts from them, so two walls of one design differ. All 0 leaves the design as it is alone")]
public readonly record struct SurfaceIdentity(uint Object, uint Instance = 0u, uint Face = 0u);

[Description("Lot of a layout with its share among the others")]
public sealed record LayoutLot(LayoutEntry Lot, double Share) {
    [Description("How far it follows the packs, 0 where it was blended into every pack alike and 1 where it was sold pack by pack")]
    public double Gathered { get; init; }
}

[Description("What belongs to a surface and not to its design. A bake, a scene and a list of units that take the same one lay the same units")]
public sealed record MaterialInstance(SurfaceIdentity Identity = default) {
    [Description("Walls on which the units stand as they were set out, each known by the number of its object. One alone serves every object")]
    public Seq<LayoutWall> Walls { get; init; }

    [Description("Strokes painted on this surface, by the name of the field of the design that reads them. One the design has no such field for shows nowhere")]
    public HashMap<string, Seq<field_waypoint>> Strokes { get; init; }

    [Description("Lots the units of this surface are drawn from in place of those the design states, for every kind of unit, as MaterialOrder.Weighed finds them for a wall that has to hold its counts. A design with other lots keeps its own")]
    public Seq<LayoutLot> Lots { get; init; }

    public static MaterialInstance Of(LayoutWall wall) => new(new SurfaceIdentity(wall.Object)) { Walls = [wall] };

    internal unsafe material_instance* Parameters(MaterialDesign.Held design, PinnedMemory pins) {
        material_unit_object* walls = pins.Of<material_unit_object>(Walls.Map(wall => wall.Parameters(pins)).ToArray());
        material_node[] given = [
            .. (Walls.IsEmpty ? [] : design.Steps).Bind(step => design.Library.Listing.Places(step.Stage)
                .Filter(static place => place.Parameter is MaterialParameter.Rows { Record: nameof(material_unit_object) } && place.Around.ForAll(static outer => outer.Entry.IsNone))
                .Map(place => $"{step.Place}.{place.Path}")).Map(place => new material_node {
                place = pins.Text(place), stage = pins.Text(nameof(material_unit_object)), record = walls, size = (nuint)(Walls.Count * sizeof(material_unit_object)),
            }),
            .. Lots.IsEmpty || Stated() != toHashSet(Lots.Map(static lot => lot.Lot.Number)) ? [] : Seq(new material_node {
                stage = pins.Text(nameof(material_lot)), size = (nuint)(Lots.Count * sizeof(material_lot)),
                record = pins.Of<material_lot>(Lots.Map(static lot => new material_lot { name = lot.Lot.Number, share = (float)lot.Share, gathered = (float)lot.Gathered }).ToArray()),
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

        HashSet<uint> Stated() => toHashSet(design.Steps.Bind(static step => step.Records.Filter(static held => MaterialPath.Names<material_lot>(held.Record))
            .Choose(held => step.Record<material_lot>(held.Path)).Map(static lot => lot.name)));

        material_node Painted(string place, field_stroke stroke, Seq<field_waypoint> points) => new() {
            place = pins.Text(place), stage = pins.Text(nameof(field_stroke)), size = (nuint)sizeof(field_stroke),
            record = pins.Of<field_stroke>(new[] { stroke with { waypoints = new() { first = pins.Of<field_waypoint>(points.ToArray()), count = (uint)points.Count } } }),
        };
    }
}
