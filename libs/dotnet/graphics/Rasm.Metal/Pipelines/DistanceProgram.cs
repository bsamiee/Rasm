using System.Numerics;
using Rasm.Imaging.Patterns;
using Rasm.Metal.Pictures;

namespace Rasm.Metal.Pipelines;

// --- [TYPES] ---------------------------------------------------------------------------

internal readonly record struct DistanceProgram(Seq<metal_field_instruction_parameters> Steps, int Depth) {
    internal static Fin<KernelRecord> Encode(
        DistanceField field, Matrix3x2 frame, Func<metal_field_program_parameters, KernelRecord> header) {
        (Seq<metal_field_instruction_parameters> steps, int depth) = Lower(field, frame).Run();
        return Fault.Unless(depth <= (int)metal_field_limit.stack, MetalReason.Overflow, (depth, metal_field_limit.stack))
            .Map(_ => header(new metal_field_program_parameters { count = (uint)steps.Count, depth = (uint)depth }).Followed(steps.Map(static step => KernelRecord.Of(step))));
    }

    private static Trampoline<DistanceProgram> Lower(DistanceField field, Matrix3x2 frame)
        => Trampoline.More(() => field switch {
            DistanceField.Empty => Leaf(metal_distance_field_code.empty, frame),
            DistanceField.Shape(var shape, var half) => Leaf(
                shape.Kind.Map(ellipse: metal_distance_field_code.ellipse, box: metal_distance_field_code.box, polygon: metal_distance_field_code.polygon, ring: metal_distance_field_code.ring,
                    cross: metal_distance_field_code.cross, heart: metal_distance_field_code.heart, triangle: metal_distance_field_code.triangle), frame,
                new Vector4(half,
                    shape.Kind.Map(ellipse: shape.Exponent, box: shape.Roundness, polygon: shape.Sides, ring: shape.Exponent, cross: shape.Inset, heart: 0f, triangle: shape.Apex),
                    shape.Kind.Map(ellipse: 0f, box: 0f, polygon: shape.Inset, ring: shape.Inset, cross: shape.Roundness, heart: 0f, triangle: shape.Roundness)),
                new Vector4(shape.Kind == ShapeKind.Polygon ? shape.Roundness : 0f, 0f, 0f, 0f)),
            DistanceField.Capsule capsule => Leaf(metal_distance_field_code.capsule, frame,
                new Vector4(capsule.Start, capsule.End.X, capsule.End.Y), new Vector4(capsule.From, capsule.To, 0f, 0f)),
            DistanceField.Placed placed => Lower(placed.Field, frame * Matrix3x2.CreateTranslation(-placed.Center) * Matrix3x2.CreateRotation(-(float)placed.Rotation.Radians)),
            DistanceField.Inverted inverted => Lower(inverted.Field, frame).Bind(static inner => inner.Append(metal_distance_field_code.inverted)),
            DistanceField.Joined { Amount: 0f } morph when morph.Operation == ShapeOperation.Morph => Lower(morph.First, frame),
            DistanceField.Joined { Amount: 1f } morph when morph.Operation == ShapeOperation.Morph => Lower(morph.Second, frame),
            DistanceField.Joined joined => Combine(joined.First, joined.Second, frame, joined.Operation.Map(
                union: metal_distance_field_code.union, difference: metal_distance_field_code.difference, intersection: metal_distance_field_code.intersection,
                morph: metal_distance_field_code.morph), joined.Amount),
        });

    private static Trampoline<DistanceProgram> Combine(DistanceField first, DistanceField second, Matrix3x2 frame, metal_distance_field_code operation, float amount)
        => Lower(first, frame).Bind(left => Lower(second, frame).Bind(right => {
            bool swap = right.Depth > left.Depth && operation is metal_distance_field_code.union or metal_distance_field_code.intersection;
            (DistanceProgram under, DistanceProgram over) = swap ? (right, left) : (left, right);
            return under.Append(operation, amount, over);
        }));

    private static Trampoline<DistanceProgram> Leaf(metal_distance_field_code operation, Matrix3x2 frame, Vector4 first = default, Vector4 second = default)
        => Trampoline.Pure(new DistanceProgram([new metal_field_instruction_parameters { operation = operation, frame = frame, first = first, second = second }], 1));

    private Trampoline<DistanceProgram> Append(metal_distance_field_code operation, float amount = 0f, DistanceProgram over = default) {
        metal_field_instruction_parameters instruction = new() { operation = operation, frame = Matrix3x2.Identity, first = new Vector4(amount, 0f, 0f, 0f) };
        DistanceProgram result = new((Steps + over.Steps).Add(instruction), int.Max(Depth, 1 + over.Depth));
        return Trampoline.More(() => Trampoline.Pure(result));
    }
}
