using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;

namespace Rasm.RhinoCommon.Modeling.Placement;

// --- [MODELS] --------------------------------------------------------------------------

[TypeShape(InferClosedTypePolymorphism = true)]
public closed record Decomposition {
    public sealed record Rigid(Vector3d Translation, Transform Rotation) : Decomposition;

    public sealed record Similarity(Vector3d Translation, double Dilation, Transform Rotation) : Decomposition;

    public sealed record Affine(Vector3d Translation, Transform Rotation, Transform Orthogonal, Vector3d Diagonal) : Decomposition;

    public sealed record Singular(Vector3d Translation, Transform Linear) : Decomposition;

    // --- [PARTS]

    public Transform Composed
        => this switch {
            Rigid { Translation: var translation, Rotation: var rotation } => Transform.Translation(translation) * rotation,
            Similarity { Translation: var translation, Dilation: var dilation, Rotation: var rotation } =>
                Transform.Translation(translation) * Transform.Diagonal(dilation, dilation, dilation) * rotation,
            Affine { Translation: var translation, Rotation: var rotation, Orthogonal: var orthogonal, Diagonal: var diagonal } =>
                Transform.Translation(translation) * rotation * orthogonal * Transform.Diagonal(diagonal) * orthogonal.Transpose(),
            Singular { Translation: var translation, Linear: var linear } => Transform.Translation(translation) * linear,
        };

    public static Fin<Decomposition> Of(Transform xform, double tolerance)
        => !xform.IsAffine ? Fault.Of(RhinoReason.Unsupported, xform)
        : xform.DecomposeRigid(out Vector3d rigidTranslation, out Transform rigidRotation, tolerance) is not TransformRigidType.NotRigid ? new Rigid(rigidTranslation, rigidRotation)
        : xform.DecomposeSimilarity(out Vector3d similarTranslation, out double dilation, out Transform similarRotation, tolerance) is not TransformSimilarityType.NotSimilarity
            ? new Similarity(similarTranslation, dilation, similarRotation)
        : xform.DecomposeAffine(out Vector3d affineTranslation, out Transform affineRotation, out Transform orthogonal, out Vector3d diagonal)
            ? new Affine(affineTranslation, affineRotation, orthogonal, diagonal)
        : Fault.Unless(xform.DecomposeAffine(out Vector3d translation, out Transform linear), RhinoReason.Declined, xform).Map(Decomposition (_) => new Singular(translation, linear));

    // --- [INTERPOLATION]

    public Fin<Func<double, Fin<Transform>>> Toward(Decomposition other)
        => from ends in (Polar, other.Polar).Apply(static (start, end) => (Start: start, End: end)).As()
           from oriented in Fault.Unless(ends.Start.Orientation == ends.End.Orientation, RhinoReason.Mismatched, (ends.Start.Orientation, ends.End.Orientation))
           let start = ends.Start
           let end = ends.End
           let nearer = (start.Turn.A * end.Turn.A + start.Turn.B * end.Turn.B + start.Turn.C * end.Turn.C + start.Turn.D * end.Turn.D) switch {
               < 0d => end.Turn * -1d,
               _ => end.Turn,
           }
           select fun((double t) => Conversions.Within(new Interval(0d, 1d), t)
               .Bind(at => Turned(Quaternion.Slerp(start.Turn, nearer, at)).Map(turn => Placed(start.Translation + at * (end.Translation - start.Translation), turn * Blend(start.Stretch, end.Stretch, at)))));

    private Fin<(Vector3d Translation, Quaternion Turn, double Orientation, Transform Stretch)> Polar
        => this switch {
            Rigid { Translation: var translation, Rotation: var rotation } => Polarized(translation, rotation, Transform.Identity, new Vector3d(1d, 1d, 1d)),
            Similarity { Translation: var translation, Dilation: var dilation, Rotation: var rotation } =>
                Polarized(translation, rotation, Transform.Identity, new Vector3d(dilation, dilation, dilation)),
            Affine { Translation: var translation, Rotation: var rotation, Orthogonal: var orthogonal, Diagonal: var diagonal } => Polarized(translation, rotation, orthogonal, diagonal),
            Singular => Fault.Of(RhinoReason.Unsupported, this),
        };

    private static Fin<(Vector3d Translation, Quaternion Turn, double Orientation, Transform Stretch)> Polarized(Vector3d translation, Transform rotation, Transform orthogonal, Vector3d diagonal) {
        Transform back = orthogonal.Transpose();
        Transform turn = rotation * orthogonal * Transform.Diagonal(double.CopySign(1d, diagonal.X), double.CopySign(1d, diagonal.Y), double.CopySign(1d, diagonal.Z)) * back;
        double orientation = double.CopySign(1d, turn.Determinant);
        Transform proper = turn * Transform.Scale(Point3d.Origin, orientation);
        return Conversions.Turn(proper)
            .Map(quaternion => (translation, quaternion, orientation, orthogonal * Transform.Diagonal(orientation * double.Abs(diagonal.X), orientation * double.Abs(diagonal.Y), orientation * double.Abs(diagonal.Z)) * back));
    }

    internal static Fin<Transform> Turned(Quaternion turn) => Fault.Unless(turn.GetRotation(out Transform rotation), RhinoReason.Invalid, turn).Map(_ => rotation);

    private static Transform Placed(Vector3d translation, Transform linear) => linear with { M03 = translation.X, M13 = translation.Y, M23 = translation.Z };

    private static Transform Blend(Transform start, Transform end, double t)
        => new() {
            M00 = double.Lerp(start.M00, end.M00, t), M01 = double.Lerp(start.M01, end.M01, t), M02 = double.Lerp(start.M02, end.M02, t),
            M10 = double.Lerp(start.M10, end.M10, t), M11 = double.Lerp(start.M11, end.M11, t), M12 = double.Lerp(start.M12, end.M12, t),
            M20 = double.Lerp(start.M20, end.M20, t), M21 = double.Lerp(start.M21, end.M21, t), M22 = double.Lerp(start.M22, end.M22, t),
            M33 = 1d,
        };
}
