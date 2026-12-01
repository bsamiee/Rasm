using Rasm.Rhino.Document.Units;

namespace Rasm.Rhino.Modeling.Meshes;

// --- [MODELS] --------------------------------------------------------------------------

[Union(MapMethods = SwitchMapMethodsGeneration.None)]
public abstract partial record MeshSplit {
    internal virtual Func<MeshSplitOptions> Configuration => static () => new MeshSplitOptions();

    public sealed record ByMeshes(Seq<Mesh> Meshes, Func<MeshSplitOptions> Options) : MeshSplit {
        internal override Func<MeshSplitOptions> Configuration => Options;
    }

    public sealed record Self(Func<MeshSplitOptions> Options) : MeshSplit {
        internal override Func<MeshSplitOptions> Configuration => Options;
    }

    public sealed record Non2Manifolds : MeshSplit;
    public sealed record ByProjectedPolylines(Seq<PolylineCurve> Curves) : MeshSplit;
    public sealed record ByPlane(Plane Plane) : MeshSplit;
    public sealed record Disjoint : MeshSplit;
    public sealed record AtUnweldedEdges : MeshSplit;
}

[Union(MapMethods = SwitchMapMethodsGeneration.None)]
public abstract partial record MeshExtraction {
    public sealed record NonManifoldEdges(bool Selective) : MeshExtraction;
    public sealed record DuplicateFaces : MeshExtraction;
    public sealed record Faces(Seq<int> Indices) : MeshExtraction;
}

[Union(MapMethods = SwitchMapMethodsGeneration.None)]
public abstract partial record MeshManifold {
    public static IO<MeshManifold> Of(Mesh mesh) =>
        IO.lift(MeshManifold () => (Manifold: mesh.IsManifold(topologicalTest: true, out bool isOriented, out bool hasBoundary), Oriented: isOriented, Boundary: hasBoundary) switch {
            (Manifold: false, _, _) => new NonManifold(),
            (_, var oriented, Boundary: true) => new Open(oriented),
            _ => mesh.SolidOrientation() switch {
                0 => new Closed(),
                var orientation => new Solid(Outward: orientation > 0),
            },
        });

    public sealed record NonManifold : MeshManifold;
    public sealed record Open(bool IsOriented) : MeshManifold;
    public sealed record Closed : MeshManifold;
    public sealed record Solid(bool Outward) : MeshManifold;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class MeshTopology {

    // --- [SPLITS]

    public static IO<(Seq<Mesh> Meshes, Option<Seq<Point3d>> OpenCutEnds)> Split(Tolerances tolerances, Mesh mesh, MeshSplit method, Option<IProgress<double>> progress) =>
        from options in Configured(tolerances, method.Configuration, progress)
        from cut in IO.lift(() => method.Switch(
            (Mesh: mesh, Tolerances: tolerances, Options: options),
            byMeshes: static (at, of) => at.Mesh.Split(of.Meshes, at.Options),
            self: static (at, _) => at.Mesh.SelfSplit(at.Options) ?? System.Array.Empty<Mesh>(),
            non2Manifolds: static (at, _) => at.Mesh.SplitNon2Manifolds(textLog: null, at.Options.CancellationToken, at.Options.ProgressReporter) ?? System.Array.Empty<Mesh>(),
            byProjectedPolylines: static (at, of) =>
                at.Mesh.SplitWithProjectedPolylines(of.Curves, at.Tolerances.Absolute, textLog: null, at.Options.CancellationToken, at.Options.ProgressReporter) ?? System.Array.Empty<Mesh>(),
            byPlane: static (at, of) => at.Mesh.Split(of.Plane),
            disjoint: static (at, _) => Divided(at.Mesh.SplitDisjointPieces()),
            atUnweldedEdges: static (at, _) => Divided(at.Mesh.ExplodeAtUnweldedEdges())))
        from meshes in Products.Many(() => cut, required: false)
        select (Meshes: meshes, OpenCutEnds: Optional(options.OpenCutEnds).Map(static ends => toSeq(ends)));

    internal static IO<T> Configured<T>(Tolerances tolerances, Func<T> options, Option<IProgress<double>> progress) where T : MeshSplitOptions =>
        IO.lift(env => {
            T fresh = options();
            (fresh.Tolerance, fresh.CancellationToken) = (tolerances.MeshIntersection, env.Token);
            progress.Iter(reporter => fresh.ProgressReporter = reporter);
            return fresh;
        });

    private static Mesh[] Divided(Mesh[] pieces) => pieces is [_] ? [] : pieces;

    // --- [EXTRACTION]

    public static IO<(Mesh Remaining, Option<Mesh> Extracted)> Extract(Mesh source, MeshExtraction extraction) =>
        from copy in Products.Copied(source)
        from extracted in extraction.Switch(
            copy,
            nonManifoldEdges: static (held, of) => Products.Maybe(() => held.ExtractNonManifoldEdges(of.Selective)),
            duplicateFaces: static (held, _) => Products.Maybe(held.Faces.ExtractDuplicateFaces),
            faces: static (held, of) =>
                from faces in IO.lift(() => held.Within(ComponentIndexType.MeshFace, of.Indices))
                from part in Products.Maybe(() => held.Faces.ExtractFaces(faces))
                select part)
        select (Remaining: copy, Extracted: extracted);

    // --- [MATCHING]

    public static IO<Seq<Mesh>> MatchEdges(Seq<Mesh> inputMeshes, double distance, bool simpleSplits, bool rachet, bool average, bool join) =>
        from copies in Products.Each(inputMeshes.Map(static mesh => Products.Copied(mesh)))
        from matched in Products.Many(() => Mesh.MatchEdges(copies, distance, simpleSplits, rachet, average, @join))
        select matched;

    // --- [MEASURES]

    public static IO<Seq<MeshThicknessMeasurement>> ComputeThickness(Seq<Mesh> meshes, double maximumThickness, Option<double> sharpAngle) =>
        IO.lift(env => toSeq(sharpAngle.Match(
            Some: angle => Mesh.ComputeThickness(meshes, maximumThickness, angle, env.Token),
            None: () => Mesh.ComputeThickness(meshes, maximumThickness, env.Token))));
}
