using System.Numerics;
using Rasm.Imaging.Shading;
using SuperLinq;

namespace Rasm.Imaging.Patterns;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record DistanceProgram(Seq<field_instruction> Steps, int Depth) {
    private readonly record struct Outline(
        Seq<(Seq<field_instruction> Copies, field_instruction Step)> Steps, int Depth, Seq<(Picture Picture, bool Layered)> Pictures = default) {
        internal Trampoline<Outline> Joined(shading_distance_field operation, float amount = 0f, Outline over = default) {
            field_instruction instruction = new() { operation = operation, frame = Matrix3x2.Identity, first = new Vector4(amount, 0f, 0f, 0f) };
            Seq<(Seq<field_instruction> Copies, field_instruction Step)> read = Steps + over.Steps;
            Outline result = new(read.Add((read.Last.Map(static step => step.Copies).IfNone([]), instruction)), int.Max(Depth, 1 + over.Depth), Pictures + over.Pictures);
            return Trampoline.More(() => Trampoline.Pure(result));
        }
    }

    public Option<(Picture Picture, bool Layered)> Distances { get; init; }

    public field_program Header => new() { count = (uint)Steps.Count, depth = (uint)Depth };

    public static Fin<DistanceProgram> Of(DistanceField field, Matrix3x2 frame) {
        Outline outline = Lowered(field, frame, []).Run();
        Seq<field_instruction> steps = toSeq(outline.Steps.GroupAdjacent(static step => step.Copies, static (copies, run) =>
            copies.Map((copy, index) => copy with { second = new Vector4(1f, 0f, index == copies.Count - 1 ? run.Count : 1f, 0f) })
            + toSeq(run).Map(static step => step.Step))).Flatten().Strict();
        Seq<(Picture Picture, bool Layered)> pictures = outline.Pictures.Distinct().Strict();
        return from single in Fault.Unless(pictures.Count <= 1, ImagingReason.Miscounted, pictures.Count)
               from fitting in Fault.Unless(outline.Depth <= (int)field_limit.stack_depth && steps.Count <= (int)field_limit.instructions, ImagingReason.Oversize, (outline.Depth, steps.Count))
               select new DistanceProgram(steps, outline.Depth) { Distances = pictures.Head };
    }

    private static Trampoline<Outline> Lowered(DistanceField field, Matrix3x2 frame, Seq<field_instruction> copies)
        => Trampoline.More(() => field switch {
            DistanceField.Empty => Leaf(frame, copies, (shading_distance_field.empty, default, default)),
            DistanceField.Shape(var shape, var half) => Leaf(frame, copies, shape.Kind.Figure(shape, half)),
            DistanceField.Capsule capsule => Leaf(frame, copies, (shading_distance_field.capsule,
                new Vector4(capsule.Start, capsule.End.X, capsule.End.Y), new Vector4(capsule.From, capsule.To, 0f, 0f))),
            DistanceField.Traced traced => Leaf(frame * Matrix3x2.CreateScale(1f, -1f), copies, (shading_distance_field.picture,
                new Vector4(traced.Half, traced.Unit, traced.Layer.IfNone(0)), new Vector4(traced.Level, 0f, 0f, 0f)), [(traced.Distances, traced.Layer.IsSome)]),
            DistanceField.Placed placed => Lowered(placed.Field, frame * Matrix3x2.CreateTranslation(-placed.Center) * Matrix3x2.CreateRotation(-(float)placed.Rotation.Radians), copies),
            DistanceField.Inverted inverted => Lowered(inverted.Field, frame, copies).Bind(static inner => inner.Joined(shading_distance_field.inverted)),
            DistanceField.Outlined outlined => Lowered(outlined.Field, frame, copies).Bind(inner => inner.Joined(shading_distance_field.banded, outlined.Width)),
            DistanceField.Repeated repeated => Matrix3x2.Invert(frame, out Matrix3x2 inverse)
                ? Lowered(repeated.Field, frame, copies.Add(new field_instruction {
                    operation = shading_distance_field.repeated,
                    frame = new Matrix3x2(repeated.Along.X, repeated.Along.Y, repeated.Up.X, repeated.Up.Y, repeated.Middle.X, repeated.Middle.Y) * inverse,
                }))
                : Leaf(frame, copies, (shading_distance_field.empty, default, default)),
            DistanceField.Joined { Amount: 0f } morph when morph.Operation == ShapeOperation.Morph => Lowered(morph.First, frame, copies),
            DistanceField.Joined { Amount: 1f } morph when morph.Operation == ShapeOperation.Morph => Lowered(morph.Second, frame, copies),
            DistanceField.Joined(var first, var second, { Code: var operation }, var amount) => Lowered(first, frame, copies).Bind(left => Lowered(second, frame, copies).Bind(right =>
                right.Depth > left.Depth && operation is shading_distance_field.union or shading_distance_field.intersection
                    ? right.Joined(operation, amount, left) : left.Joined(operation, amount, right))),
        });

    private static Trampoline<Outline> Leaf(
        Matrix3x2 frame, Seq<field_instruction> copies, (shading_distance_field Operation, Vector4 First, Vector4 Second) step,
        Seq<(Picture Picture, bool Layered)> pictures = default)
        => Trampoline.Pure(new Outline([(copies, new field_instruction { operation = step.Operation, frame = frame, first = step.First, second = step.Second })], 1, pictures));
}
