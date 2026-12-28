using System.ComponentModel;
using System.Numerics;
using Rasm.Imaging.Shading;

namespace Rasm.Imaging.Patterns;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("A shape as the steps a shader walks, where a join takes what the steps before it left")]
public sealed record DistanceProgram(Seq<metal_field_instruction_parameters> Steps, [property: Description("Shapes held at once")] int Depth) {
    private readonly record struct Outline(
        Seq<(Seq<metal_field_instruction_parameters> Copies, metal_field_instruction_parameters Step)> Steps, int Depth, Seq<(Picture Picture, field_picture_form Form)> Pictures = default) {
        internal Trampoline<Outline> Joined(metal_distance_field_code operation, float amount = 0f, Outline over = default) {
            metal_field_instruction_parameters instruction = new() { operation = operation, frame = Matrix3x2.Identity, first = new Vector4(amount, 0f, 0f, 0f) };
            Seq<(Seq<metal_field_instruction_parameters> Copies, metal_field_instruction_parameters Step)> read = Steps + over.Steps;
            Outline result = new(read.Add((read.Last.Map(static step => step.Copies).IfNone([]), instruction)), int.Max(Depth, 1 + over.Depth), Pictures + over.Pictures);
            return Trampoline.More(() => Trampoline.Pure(result));
        }
    }

    [Description("Picture of distances its traced figures are read from, with a figure in each layer where it is a texture array")]
    public Option<(Picture Picture, field_picture_form Form)> Distances { get; init; }

    public metal_field_program_parameters Header => new() { count = (uint)Steps.Count, depth = (uint)Depth };

    [Description("The steps of a shape over points a frame turns into its lengths, up along the second axis")]
    public static Fin<DistanceProgram> Of(DistanceField field, Matrix3x2 frame) {
        Outline outline = Lowered(field, frame, []).Run();
        Seq<metal_field_instruction_parameters> steps = outline.Steps
            .Fold(Seq<(Seq<metal_field_instruction_parameters> Copies, Seq<metal_field_instruction_parameters> Read)>(), static (runs, step) =>
                runs.Last.Filter(run => run.Copies == step.Copies).Match(
                    Some: run => runs.Init.Add((run.Copies, run.Read.Add(step.Step))),
                    None: () => runs.Add((step.Copies, Seq(step.Step)))))
            .Bind(static run => run.Copies.Map((copy, index) => copy with { second = new Vector4(1f, 0f, index == run.Copies.Count - 1 ? run.Read.Count : 1f, 0f) }) + run.Read).Strict();
        Seq<(Picture Picture, field_picture_form Form)> pictures = outline.Pictures.Distinct().Strict();
        return from single in Fault.Unless(pictures.Count <= 1, ImagingReason.Miscounted, pictures.Count)
               from fitting in Fault.Unless(outline.Depth <= (int)metal_field_limit.stack && steps.Count <= (int)metal_field_limit.instructions, ImagingReason.Oversize, (outline.Depth, steps.Count))
               select new DistanceProgram(steps, outline.Depth) { Distances = pictures.Head };
    }

    // --- [STEPS]

    private static Trampoline<Outline> Lowered(DistanceField field, Matrix3x2 frame, Seq<metal_field_instruction_parameters> copies)
        => Trampoline.More(() => field switch {
            DistanceField.Empty => Leaf(metal_distance_field_code.empty, frame, copies),
            DistanceField.Shape(var shape, var half) => Leaf(
                shape.Kind.Map(ellipse: metal_distance_field_code.ellipse, box: metal_distance_field_code.box, polygon: metal_distance_field_code.polygon, ring: metal_distance_field_code.ellipse,
                    cross: metal_distance_field_code.cross, heart: metal_distance_field_code.heart, triangle: metal_distance_field_code.triangle), frame, copies,
                new Vector4(half,
                    shape.Kind.Map(ellipse: shape.Exponent, box: shape.Roundness, polygon: shape.Sides, ring: shape.Exponent, cross: shape.Inset, heart: 0f, triangle: shape.Apex),
                    shape.Kind.Map(ellipse: 0f, box: 0f, polygon: shape.Inset, ring: 1f - shape.Inset, cross: shape.Roundness, heart: 0f, triangle: shape.Roundness)),
                new Vector4(shape.Kind == ShapeKind.Polygon ? shape.Roundness : 0f, 0f, 0f, 0f)),
            DistanceField.Capsule capsule => Leaf(metal_distance_field_code.capsule, frame, copies,
                new Vector4(capsule.Start, capsule.End.X, capsule.End.Y), new Vector4(capsule.From, capsule.To, 0f, 0f)),
            DistanceField.Traced traced => Leaf(metal_distance_field_code.picture, frame * Matrix3x2.CreateScale(1f, -1f), copies,
                new Vector4(traced.Half, traced.Unit, traced.Layer.IfNone(0)), new Vector4(traced.Level, 0f, 0f, 0f),
                [(traced.Distances, traced.Layer.Map(static _ => field_picture_form.layers).IfNone(field_picture_form.single))]),
            DistanceField.Placed placed => Lowered(placed.Field, frame * Matrix3x2.CreateTranslation(-placed.Center) * Matrix3x2.CreateRotation(-(float)placed.Rotation.Radians), copies),
            DistanceField.Inverted inverted => Lowered(inverted.Field, frame, copies).Bind(static inner => inner.Joined(metal_distance_field_code.inverted)),
            DistanceField.Outlined outlined => Lowered(outlined.Field, frame, copies).Bind(inner => inner.Joined(metal_distance_field_code.banded, outlined.Width)),
            DistanceField.Repeated repeated => Matrix3x2.Invert(frame, out Matrix3x2 inverse)
                ? Lowered(repeated.Field, frame, copies.Add(new metal_field_instruction_parameters {
                    operation = metal_distance_field_code.repeated,
                    frame = new Matrix3x2(repeated.Along.X, repeated.Along.Y, repeated.Up.X, repeated.Up.Y, repeated.Middle.X, repeated.Middle.Y) * inverse,
                }))
                : Leaf(metal_distance_field_code.empty, frame, copies),
            DistanceField.Joined { Amount: 0f } morph when morph.Operation == ShapeOperation.Morph => Lowered(morph.First, frame, copies),
            DistanceField.Joined { Amount: 1f } morph when morph.Operation == ShapeOperation.Morph => Lowered(morph.Second, frame, copies),
            DistanceField.Joined joined => Combined(joined.First, joined.Second, frame, copies, joined.Operation.Map(
                union: metal_distance_field_code.union, difference: metal_distance_field_code.difference, intersection: metal_distance_field_code.intersection,
                morph: metal_distance_field_code.morph), joined.Amount),
        });

    private static Trampoline<Outline> Combined(
        DistanceField first, DistanceField second, Matrix3x2 frame, Seq<metal_field_instruction_parameters> copies, metal_distance_field_code operation, float amount)
        => Lowered(first, frame, copies).Bind(left => Lowered(second, frame, copies).Bind(right =>
            right.Depth > left.Depth && operation is metal_distance_field_code.union or metal_distance_field_code.intersection
                ? right.Joined(operation, amount, left) : left.Joined(operation, amount, right)));

    private static Trampoline<Outline> Leaf(
        metal_distance_field_code operation, Matrix3x2 frame, Seq<metal_field_instruction_parameters> copies, Vector4 first = default, Vector4 second = default,
        Seq<(Picture Picture, field_picture_form Form)> pictures = default)
        => Trampoline.Pure(new Outline([(copies, new metal_field_instruction_parameters { operation = operation, frame = frame, first = first, second = second })], 1, pictures));
}
