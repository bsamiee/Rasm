using System.Numerics;
using Rasm.Imaging.Procedural;

namespace Rasm.Metal.Pipelines;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class DistancePrograms {
    internal static Fin<(Parameters Record, int Instructions)> Encode(
        DistanceField field, Matrix3x2 frame, Func<metal_field_program_parameters, Parameters> header) {
        (Seq<metal_field_instruction_parameters> steps, int depth) = Lower(field, frame);
        int count = steps.Count;
        return Fault.Unless(depth <= (int)metal_field_limit.stack, MetalReason.Overflow, (depth, metal_field_limit.stack))
            .Map(_ => (header(new metal_field_program_parameters { count = (uint)count, depth = (uint)depth })
                .Record(steps.Map(static step => Parameters.Of(step))), count));
    }

    private static (Seq<metal_field_instruction_parameters> Steps, int Depth) Lower(DistanceField field, Matrix3x2 frame)
        => field switch {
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
            DistanceField.Inverted inverted => Append(Lower(inverted.Field, frame), metal_distance_field_code.inverted),
            DistanceField.Union union => Combine(union.First, union.Second, frame, metal_distance_field_code.union, union.Smoothing),
            DistanceField.Difference difference => Combine(difference.First, difference.Second, frame, metal_distance_field_code.difference, difference.Smoothing),
            DistanceField.Intersection intersection => Combine(intersection.First, intersection.Second, frame, metal_distance_field_code.intersection, intersection.Smoothing),
            DistanceField.Morph morph => Combine(morph.First, morph.Second, frame, metal_distance_field_code.morph, morph.Progress),
        };

    private static (Seq<metal_field_instruction_parameters> Steps, int Depth) Combine(
        DistanceField first, DistanceField second, Matrix3x2 frame, metal_distance_field_code operation, float amount) {
        (Seq<metal_field_instruction_parameters> left, int leftDepth) = Lower(first, frame);
        (Seq<metal_field_instruction_parameters> right, int rightDepth) = Lower(second, frame);
        return (operation, rightDepth > leftDepth) switch {
            (metal_distance_field_code.union or metal_distance_field_code.intersection, true) => Joined((right, rightDepth), (left, leftDepth)),
            _ => Joined((left, leftDepth), (right, rightDepth)),
        };

        (Seq<metal_field_instruction_parameters> Steps, int Depth) Joined(
            (Seq<metal_field_instruction_parameters> Steps, int Depth) under, (Seq<metal_field_instruction_parameters> Steps, int Depth) over)
            => Append((under.Steps + over.Steps, int.Max(under.Depth, over.Depth + 1)), operation, amount);
    }

    private static (Seq<metal_field_instruction_parameters> Steps, int Depth) Leaf(
        metal_distance_field_code code, Matrix3x2 frame, Vector4 first = default, Vector4 second = default)
        => ([new metal_field_instruction_parameters { code = code, frame = frame, first = first, second = second }], 1);

    private static (Seq<metal_field_instruction_parameters> Steps, int Depth) Append(
        (Seq<metal_field_instruction_parameters> Steps, int Depth) program, metal_distance_field_code code, float amount = 0f)
        => (program.Steps.Add(new metal_field_instruction_parameters {
            code = code, frame = Matrix3x2.Identity, first = new Vector4(amount, 0f, 0f, 0f),
        }), program.Depth);
}
