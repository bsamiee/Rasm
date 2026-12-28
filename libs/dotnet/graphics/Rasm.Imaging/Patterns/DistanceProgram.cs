using System.ComponentModel;
using System.Numerics;
using Rasm.Imaging.Shading;

namespace Rasm.Imaging.Patterns;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("A shape as the steps a shader walks, where a join takes what the steps before it left")]
public sealed record DistanceProgram(Seq<field_instruction> Steps, [property: Description("Shapes held at once")] int Depth) {
    private readonly record struct Outline(
        Seq<(Seq<field_instruction> Copies, field_instruction Step)> Steps, int Depth, Seq<(Picture Picture, bool Layered)> Pictures = default) {
        internal Trampoline<Outline> Joined(shading_distance_field operation, float amount = 0f, Outline over = default) {
            field_instruction instruction = new() { operation = operation, frame = Matrix3x2.Identity, first = new Vector4(amount, 0f, 0f, 0f) };
            Seq<(Seq<field_instruction> Copies, field_instruction Step)> read = Steps + over.Steps;
            Outline result = new(read.Add((read.Last.Map(static step => step.Copies).IfNone([]), instruction)), int.Max(Depth, 1 + over.Depth), Pictures + over.Pictures);
            return Trampoline.More(() => Trampoline.Pure(result));
        }
    }

    [Description("Picture of distances its traced figures are read from, with a figure in each layer where it is a texture array")]
    public Option<(Picture Picture, bool Layered)> Distances { get; init; }

    public field_program Header => new() { count = (uint)Steps.Count, depth = (uint)Depth };

    [Description("The steps of a shape over points a frame turns into its lengths, up along the second axis")]
    public static Fin<DistanceProgram> Of(DistanceField field, Matrix3x2 frame) {
        Outline outline = Lowered(field, frame, []).Run();
        Seq<field_instruction> steps = outline.Steps
            .Fold(Seq<(Seq<field_instruction> Copies, Seq<field_instruction> Read)>(), static (runs, step) =>
                runs.Last.Filter(run => run.Copies == step.Copies).Match(
                    Some: run => runs.Init.Add((run.Copies, run.Read.Add(step.Step))),
                    None: () => runs.Add((step.Copies, Seq(step.Step)))))
            .Bind(static run => run.Copies.Map((copy, index) => copy with { second = new Vector4(1f, 0f, index == run.Copies.Count - 1 ? run.Read.Count : 1f, 0f) }) + run.Read).Strict();
        Seq<(Picture Picture, bool Layered)> pictures = outline.Pictures.Distinct().Strict();
        return from single in Fault.Unless(pictures.Count <= 1, ImagingReason.Miscounted, pictures.Count)
               from fitting in Fault.Unless(outline.Depth <= (int)field_limit.stack_depth && steps.Count <= (int)field_limit.instructions, ImagingReason.Oversize, (outline.Depth, steps.Count))
               select new DistanceProgram(steps, outline.Depth) { Distances = pictures.Head };
    }

    // --- [STEPS]

    private static Trampoline<Outline> Lowered(DistanceField field, Matrix3x2 frame, Seq<field_instruction> copies)
        => Trampoline.More(() => field switch {
            DistanceField.Empty => Leaf(shading_distance_field.empty, frame, copies),
            DistanceField.Shape(var shape, var half) => Leaf(
                shape.Kind.Map(ellipse: shading_distance_field.ellipse, box: shading_distance_field.box, polygon: shading_distance_field.polygon, ring: shading_distance_field.ellipse,
                    cross: shading_distance_field.cross, heart: shading_distance_field.heart, triangle: shading_distance_field.triangle), frame, copies,
                new Vector4(half,
                    shape.Kind.Map(ellipse: shape.Exponent, box: shape.Roundness, polygon: shape.Sides, ring: shape.Exponent, cross: shape.Inset, heart: 0f, triangle: shape.Apex),
                    shape.Kind.Map(ellipse: 0f, box: 0f, polygon: shape.Inset, ring: 1f - shape.Inset, cross: shape.Roundness, heart: 0f, triangle: shape.Roundness)),
                shape.Oval ? new Vector4(shape.Taper, shape.Bend, 0f, 0f) : new Vector4(shape.Kind == ShapeKind.Polygon ? shape.Roundness : 0f, 0f, 0f, 0f)),
            DistanceField.Capsule capsule => Leaf(shading_distance_field.capsule, frame, copies,
                new Vector4(capsule.Start, capsule.End.X, capsule.End.Y), new Vector4(capsule.From, capsule.To, 0f, 0f)),
            DistanceField.Traced traced => Leaf(shading_distance_field.picture, frame * Matrix3x2.CreateScale(1f, -1f), copies,
                new Vector4(traced.Half, traced.Unit, traced.Layer.IfNone(0)), new Vector4(traced.Level, 0f, 0f, 0f),
                [(traced.Distances, traced.Layer.IsSome)]),
            DistanceField.Placed placed => Lowered(placed.Field, frame * Matrix3x2.CreateTranslation(-placed.Center) * Matrix3x2.CreateRotation(-(float)placed.Rotation.Radians), copies),
            DistanceField.Inverted inverted => Lowered(inverted.Field, frame, copies).Bind(static inner => inner.Joined(shading_distance_field.inverted)),
            DistanceField.Outlined outlined => Lowered(outlined.Field, frame, copies).Bind(inner => inner.Joined(shading_distance_field.banded, outlined.Width)),
            DistanceField.Repeated repeated => Matrix3x2.Invert(frame, out Matrix3x2 inverse)
                ? Lowered(repeated.Field, frame, copies.Add(new field_instruction {
                    operation = shading_distance_field.repeated,
                    frame = new Matrix3x2(repeated.Along.X, repeated.Along.Y, repeated.Up.X, repeated.Up.Y, repeated.Middle.X, repeated.Middle.Y) * inverse,
                }))
                : Leaf(shading_distance_field.empty, frame, copies),
            DistanceField.Joined { Amount: 0f } morph when morph.Operation == ShapeOperation.Morph => Lowered(morph.First, frame, copies),
            DistanceField.Joined { Amount: 1f } morph when morph.Operation == ShapeOperation.Morph => Lowered(morph.Second, frame, copies),
            DistanceField.Joined joined => Combined(joined.First, joined.Second, frame, copies, joined.Operation.Map(
                union: shading_distance_field.union, difference: shading_distance_field.difference, intersection: shading_distance_field.intersection,
                morph: shading_distance_field.morph), joined.Amount),
        });

    private static Trampoline<Outline> Combined(
        DistanceField first, DistanceField second, Matrix3x2 frame, Seq<field_instruction> copies, shading_distance_field operation, float amount)
        => Lowered(first, frame, copies).Bind(left => Lowered(second, frame, copies).Bind(right =>
            right.Depth > left.Depth && operation is shading_distance_field.union or shading_distance_field.intersection
                ? right.Joined(operation, amount, left) : left.Joined(operation, amount, right)));

    private static Trampoline<Outline> Leaf(
        shading_distance_field operation, Matrix3x2 frame, Seq<field_instruction> copies, Vector4 first = default, Vector4 second = default,
        Seq<(Picture Picture, bool Layered)> pictures = default)
        => Trampoline.Pure(new Outline([(copies, new field_instruction { operation = operation, frame = frame, first = first, second = second })], 1, pictures));
}
