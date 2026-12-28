using System.ComponentModel;
using Rasm.ClangSharp;
using Rasm.Imaging.Shading;
using Rasm.Materials.Designs;

namespace Rasm.Materials.Layouts;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("Numbers a host gives a surface. Every draw of its stages starts from them, so two walls of one design differ. All 0 leaves the design as it is alone")]
public readonly record struct SurfaceIdentity(uint Object, uint Instance = 0u, uint Face = 0u);

[Description("What belongs to a surface and not to its design. A bake, a scene and a list of units that take the same one lay the same units")]
public sealed record MaterialInstance(SurfaceIdentity Identity = default) {
    [Description("Walls on which the units stand as they were set out, each known by the number of its object. One alone serves every object")]
    public Seq<LayoutWall> Walls { get; init; }

    [Description("Strokes painted on this surface, by the name of the field of the design that reads them. One the design has no such field for shows nowhere")]
    public HashMap<string, Seq<field_waypoint>> Strokes { get; init; }

    public static MaterialInstance Of(LayoutWall wall) => new(new SurfaceIdentity(wall.Object)) { Walls = [wall] };

    internal unsafe material_instance* Parameters(MaterialDesign.Held design, PinnedMemory pins) {
        material_unit_object* walls = pins.Of<material_unit_object>(Walls.Map(wall => wall.Parameters(pins)).ToArray());
        material_node[] given = [
            .. (Walls.IsEmpty ? [] : design.Steps).Bind(step => Supplied(design.Library.Listing, step.Stage, step.Place)).Map(place => new material_node {
                place = pins.Text(place), stage = pins.Text(nameof(material_unit_object)), record = walls, size = (nuint)(Walls.Count * sizeof(material_unit_object)),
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

    [Description("Lists of a record that take what belongs to an object")]
    private static Seq<string> Supplied(MaterialListing listing, MaterialRecord record, string place)
        => record.Parameters.Bind(parameter => parameter switch {
            MaterialParameter.Rows { Record: nameof(material_unit_object) } => Seq($"{place}.{parameter.Name}"),
            MaterialParameter.Part { Count.IsNone: true } part => listing.Record(part.Record).ToSeq().Bind(inner => Supplied(listing, inner, $"{place}.{part.Name}")),
            _ => Seq<string>(),
        }).Strict();
}
