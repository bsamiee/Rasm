using System.Numerics;
using Rasm.Imaging.Procedural;

namespace Rasm.Metal.Pipelines;

// --- [TYPES] ---------------------------------------------------------------------------

internal readonly record struct DistanceProgram(Seq<metal_field_instruction_parameters> Steps, int Depth) {
    internal static Fin<(Parameters Record, int Instructions)> Encode(
        DistanceField field, Matrix3x2 frame, Func<metal_field_program_parameters, Parameters> header) {
        (Seq<metal_field_instruction_parameters> steps, int depth) = Lower(field, frame).Run();
        int count = steps.Count;
        return Fault.Unless(depth <= (int)metal_field_limit.stack, MetalReason.Overflow, (depth, metal_field_limit.stack))
            .Map(_ => (header(new metal_field_program_parameters { count = (uint)count, depth = (uint)depth })
                .Record(steps), count));
    }

    private static Trampoline<DistanceProgram> Lower(DistanceField field, Matrix3x2 frame)
        => Trampoline.More(() => field switch {
            DistanceField.Empty => Leaf(metal_distance_field_code.empty, frame),
            DistanceField.Ellipse ellipse => Leaf(metal_distance_field_code.ellipse, frame, new Vector4(ellipse.Half, ellipse.Exponent, 0f)),
            DistanceField.Box box => Leaf(metal_distance_field_code.box, frame, new Vector4(box.Half, box.Roundness, 0f)),
            DistanceField.Polygon polygon => Leaf(metal_distance_field_code.polygon, frame,
                new Vector4(polygon.Half, polygon.Sides, polygon.Inset), new Vector4(polygon.Roundness, 0f, 0f, 0f)),
            DistanceField.Ring ring => Leaf(metal_distance_field_code.ring, frame, new Vector4(ring.Outline.Half, ring.Outline.Exponent, ring.Inset)),
            DistanceField.Cross cross => Leaf(metal_distance_field_code.cross, frame, new Vector4(cross.Half, cross.Inset, cross.Roundness)),
            DistanceField.Heart heart => Leaf(metal_distance_field_code.heart, frame, new Vector4(heart.Half, 0f, 0f)),
            DistanceField.Triangle triangle => Leaf(metal_distance_field_code.triangle, frame, new Vector4(triangle.Half, triangle.Apex, triangle.Roundness)),
            DistanceField.Capsule capsule => Leaf(metal_distance_field_code.capsule, frame,
                new Vector4(capsule.Start, capsule.End.X, capsule.End.Y), new Vector4(capsule.From, capsule.To, 0f, 0f)),
            DistanceField.Placed placed => Lower(placed.Field, frame * Matrix3x2.CreateTranslation(-placed.Center) * Matrix3x2.CreateRotation(-(float)placed.Rotation.Radians)),
            DistanceField.Inverted inverted => Lower(inverted.Field, frame).Bind(static inner => inner.Append(metal_distance_field_code.inverted)),
            DistanceField.Union union => Combine(union.First, union.Second, frame, metal_distance_field_code.union, union.Smoothing),
            DistanceField.Difference difference => Combine(difference.First, difference.Second, frame, metal_distance_field_code.difference, difference.Smoothing),
            DistanceField.Intersection intersection => Combine(intersection.First, intersection.Second, frame, metal_distance_field_code.intersection, intersection.Smoothing),
            DistanceField.Morph { Progress: 0f } first => Lower(first.First, frame),
            DistanceField.Morph { Progress: 1f } second => Lower(second.Second, frame),
            DistanceField.Morph morph => Combine(morph.First, morph.Second, frame, metal_distance_field_code.morph, morph.Progress),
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
