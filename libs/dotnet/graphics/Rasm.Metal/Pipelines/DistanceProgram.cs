using System.ComponentModel;
using System.Numerics;
using Rasm.Imaging.Patterns;
using Rasm.Imaging.Pixels;
using Rasm.Metal.Pictures;

namespace Rasm.Metal.Pipelines;

// --- [TYPES] ---------------------------------------------------------------------------

internal readonly record struct DistanceProgram(Seq<(Seq<metal_field_instruction_parameters> Copies, metal_field_instruction_parameters Step)> Steps, int Depth) {
    internal static Fin<KernelRecord> Encode(DistanceField field, Matrix3x2 frame, Func<metal_field_program_parameters, KernelRecord> header)
        => Of(field, frame).Map(outline => (Head: header(outline.Program), outline.Steps)).Map(static drawn => drawn.Head with { Record = drawn.Head.Record.Followed(drawn.Steps) });

    [Description("An outline as a kernel runs it: what heads the record, and the steps that stand behind it")]
    internal static Fin<(metal_field_program_parameters Program, Seq<BoundRecord<KernelSource>> Steps)> Of(DistanceField field, Matrix3x2 frame) {
        DistanceProgram program = Lower(field, frame, []).Run();
        Seq<metal_field_instruction_parameters> steps = program.Instructions();
        return Fault.Unless(program.Depth <= (int)metal_field_limit.stack && steps.Count <= (int)metal_field_limit.instructions, MetalReason.Overflow, (program.Depth, steps.Count))
            .Map(_ => (new metal_field_program_parameters { count = (uint)steps.Count, depth = (uint)program.Depth }, steps.Map(static step => BoundRecord.Of<metal_field_instruction_parameters, KernelSource>(step)).Strict()));
    }

    private Seq<metal_field_instruction_parameters> Instructions()
        => Steps.Fold(Seq<(Seq<metal_field_instruction_parameters> Copies, Seq<metal_field_instruction_parameters> Read)>(), static (runs, step) =>
                runs.Last.Filter(run => run.Copies == step.Copies).Match(
                    Some: run => runs.Init.Add((run.Copies, run.Read.Add(step.Step))),
                    None: () => runs.Add((step.Copies, Seq(step.Step)))))
            .Bind(static run => run.Copies.Map((copy, index) => copy with { second = new Vector4(1f, 0f, index == run.Copies.Count - 1 ? run.Read.Count : 1f, 0f) }) + run.Read).Strict();

    private static Trampoline<DistanceProgram> Lower(DistanceField field, Matrix3x2 frame, Seq<metal_field_instruction_parameters> copies)
        => Trampoline.More(() => field switch {
            DistanceField.Empty => Leaf(metal_distance_field_code.empty, frame, copies),
            DistanceField.Shape(var shape, var half) => Leaf(
                shape.Kind.Map(ellipse: metal_distance_field_code.ellipse, box: metal_distance_field_code.box, polygon: metal_distance_field_code.polygon, ring: metal_distance_field_code.ring,
                    cross: metal_distance_field_code.cross, heart: metal_distance_field_code.heart, triangle: metal_distance_field_code.triangle), frame, copies,
                new Vector4(half,
                    shape.Kind.Map(ellipse: shape.Exponent, box: shape.Roundness, polygon: shape.Sides, ring: shape.Exponent, cross: shape.Inset, heart: 0f, triangle: shape.Apex),
                    shape.Kind.Map(ellipse: 0f, box: 0f, polygon: shape.Inset, ring: shape.Inset, cross: shape.Roundness, heart: 0f, triangle: shape.Roundness)),
                new Vector4(shape.Kind == ShapeKind.Polygon ? shape.Roundness : 0f, 0f, 0f, 0f)),
            DistanceField.Capsule capsule => Leaf(metal_distance_field_code.capsule, frame, copies,
                new Vector4(capsule.Start, capsule.End.X, capsule.End.Y), new Vector4(capsule.From, capsule.To, 0f, 0f)),
            DistanceField.Placed placed => Lower(placed.Field, frame * Matrix3x2.CreateTranslation(-placed.Center) * Matrix3x2.CreateRotation(-(float)placed.Rotation.Radians), copies),
            DistanceField.Inverted inverted => Lower(inverted.Field, frame, copies).Bind(static inner => inner.Append(metal_distance_field_code.inverted)),
            DistanceField.Outlined outlined => Lower(outlined.Field, frame, copies).Bind(inner => inner.Append(metal_distance_field_code.banded, outlined.Width)),
            DistanceField.Repeated repeated => Matrix3x2.Invert(frame, out Matrix3x2 inverse)
                ? Lower(repeated.Field, frame, copies.Add(new metal_field_instruction_parameters {
                    operation = metal_distance_field_code.repeated,
                    frame = new Matrix3x2(repeated.Along.X, repeated.Along.Y, repeated.Up.X, repeated.Up.Y, repeated.Middle.X, repeated.Middle.Y) * inverse,
                }))
                : Leaf(metal_distance_field_code.empty, frame, copies),
            DistanceField.Joined { Amount: 0f } morph when morph.Operation == ShapeOperation.Morph => Lower(morph.First, frame, copies),
            DistanceField.Joined { Amount: 1f } morph when morph.Operation == ShapeOperation.Morph => Lower(morph.Second, frame, copies),
            DistanceField.Joined joined => Combine(joined.First, joined.Second, frame, copies, joined.Operation.Map(
                union: metal_distance_field_code.union, difference: metal_distance_field_code.difference, intersection: metal_distance_field_code.intersection,
                morph: metal_distance_field_code.morph), joined.Amount),
        });

    private static Trampoline<DistanceProgram> Combine(
        DistanceField first, DistanceField second, Matrix3x2 frame, Seq<metal_field_instruction_parameters> copies, metal_distance_field_code operation, float amount)
        => Lower(first, frame, copies).Bind(left => Lower(second, frame, copies).Bind(right => {
            bool swap = right.Depth > left.Depth && operation is metal_distance_field_code.union or metal_distance_field_code.intersection;
            (DistanceProgram under, DistanceProgram over) = swap ? (right, left) : (left, right);
            return under.Append(operation, amount, over);
        }));

    private static Trampoline<DistanceProgram> Leaf(
        metal_distance_field_code operation, Matrix3x2 frame, Seq<metal_field_instruction_parameters> copies, Vector4 first = default, Vector4 second = default)
        => Trampoline.Pure(new DistanceProgram([(copies, new metal_field_instruction_parameters { operation = operation, frame = frame, first = first, second = second })], 1));

    private Trampoline<DistanceProgram> Append(metal_distance_field_code operation, float amount = 0f, DistanceProgram over = default) {
        metal_field_instruction_parameters instruction = new() { operation = operation, frame = Matrix3x2.Identity, first = new Vector4(amount, 0f, 0f, 0f) };
        Seq<(Seq<metal_field_instruction_parameters> Copies, metal_field_instruction_parameters Step)> read = Steps + over.Steps;
        DistanceProgram result = new(read.Add((read.Last.Map(static step => step.Copies).IfNone([]), instruction)), int.Max(Depth, 1 + over.Depth));
        return Trampoline.More(() => Trampoline.Pure(result));
    }
}
