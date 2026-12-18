using System.Drawing;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using Rasm.Benchmarking;
using Rasm.RhinoCommon.Documents.Host;
using Rhino;
using Rhino.DocObjects;
using Rhino.Geometry.Collections;

namespace Rasm.RhinoCommon.Host;

public sealed record SceneSpec(
    int LayerCount = 12,
    int CurveCount = 100,
    int SurfaceCount = 16,
    int BrepCount = 40,
    int MeshResolution = 40,
    int BlockDefinitionCount = 8,
    int InstancesPerBlock = 2,
    uint Seed = DeterministicLcg.DefaultSeed,
    int ObjectsPerBlock = 3);

public sealed record SceneSummary(int ObjectCount, BoundingBox Bounds);

public static class DeterministicFixtures {
    public static NurbsCurve CreateNurbsCurve(int controlPointCount = 200, int degree = 3, double span = 100d, uint seed = DeterministicLcg.DefaultSeed) {
        ArgumentOutOfRangeException.ThrowIfLessThan(degree, 1);
        ArgumentOutOfRangeException.ThrowIfLessThanOrEqual(controlPointCount, degree);
        return BuildCurve(new DeterministicLcg(seed), controlPointCount, degree, Distance(span), Vector3d.Zero).Shape;
    }

    public static Mesh CreateGridMesh(int xCount, int yCount, double extent = 100d, double perturbation = 0d, uint seed = DeterministicLcg.DefaultSeed) {
        ValidateGrid(xCount, yCount);
        double span = Distance(extent);
        double amplitude = Distance(perturbation, allowZero: true);
        RequireMeshRange(span / int.Max(xCount, yCount), span, amplitude, nameof(extent));
        Interval range = new(0d, span);
        return PrepareMesh(Mesh.CreateFromPlane(Plane.WorldXY, range, range, xCount, yCount), new DeterministicLcg(seed), amplitude);
    }

    public static ImmutableArray<Mesh> CreateClosedMeshBoxes(
        int count, int subdivisions = 4, double cellSize = 10d, double perturbation = 0.25d, uint seed = DeterministicLcg.DefaultSeed) {
        ArgumentOutOfRangeException.ThrowIfNegative(count);
        ArgumentOutOfRangeException.ThrowIfNegativeOrZero(subdivisions);
        double size = Distance(cellSize);
        double amplitude = Distance(perturbation, allowZero: true);
        _ = checked(6 * subdivisions * subdivisions);
        int columns = GridColumns(count);
        double pitch = size * 1.35d;
        double minimumSize = size * 0.6d;
        double maximum = columns > 1 ? (columns - 1) * pitch + size : size;
        RequireMeshRange(minimumSize / subdivisions, maximum, amplitude, nameof(cellSize));
        return GenerateGeometry(new DeterministicLcg(seed), count, (rng, index) => {
            Vector3d offset = GridOffset(index, columns, pitch);
            (double scale, DeterministicLcg next) = rng.NextRange(minimumSize, size);
            Point3d origin = Point3d.Origin + offset;
            BoundingBox bounds = new(origin, origin + new Vector3d(scale, scale, scale));
            Mesh mesh = PrepareMesh(Mesh.CreateFromBox(bounds, subdivisions, subdivisions, subdivisions), new DeterministicLcg(~next.State), amplitude, solid: true);
            return (mesh, next);
        }).Shapes;
    }

    public static ImmutableArray<BoundingBox> CreateBoundingBoxes(
        int count, double spread = 500d, double minSize = 1d, double maxSize = 25d, uint seed = DeterministicLcg.DefaultSeed) {
        ArgumentOutOfRangeException.ThrowIfNegative(count);
        double centerRange = Distance(spread, allowZero: true);
        double minimum = Distance(minSize);
        double maximum = Distance(maxSize);
        ArgumentOutOfRangeException.ThrowIfZero(minimum * 0.5d, nameof(minSize));
        ArgumentOutOfRangeException.ThrowIfLessThan(maximum, minimum, nameof(maxSize));
        double centers = (centerRange + maximum * 0.5d) switch {
            < double.PositiveInfinity => centerRange,
            _ => throw new ArgumentOutOfRangeException(nameof(spread), spread, "Fixture bounds must fit in finite coordinates."),
        };

        return new DeterministicLcg(seed).Generate(count, (rng, _) => {
            (Point3d center, DeterministicLcg centered) = SamplePoint(rng, centers);
            (Vector3d size, DeterministicLcg next) = SampleVector(centered, minimum, maximum);
            Vector3d half = size * 0.5d;
            BoundingBox bounds = new(center - half, center + half);
            Vector3d span = bounds.Diagonal;
            return bounds.IsValid && span.IsValid && span is { X: > 0d, Y: > 0d, Z: > 0d }
                ? (bounds, next)
                : throw new ArgumentOutOfRangeException(nameof(spread), spread, "Fixture bounds must have a representable size on each axis.");
        }).Items;
    }

    public static SceneSummary PopulateScene(RhinoDoc doc, SceneSpec spec, CancellationToken cancellationToken = default) {
        ArgumentNullException.ThrowIfNull(doc);
        ArgumentNullException.ThrowIfNull(spec);
        cancellationToken.ThrowIfCancellationRequested();
        ArgumentOutOfRangeException.ThrowIfNegative(spec.LayerCount, nameof(spec.LayerCount));
        ArgumentOutOfRangeException.ThrowIfNegative(spec.CurveCount, nameof(spec.CurveCount));
        ArgumentOutOfRangeException.ThrowIfNegative(spec.SurfaceCount, nameof(spec.SurfaceCount));
        ArgumentOutOfRangeException.ThrowIfNegative(spec.BrepCount, nameof(spec.BrepCount));
        ArgumentOutOfRangeException.ThrowIfNegative(spec.MeshResolution, nameof(spec.MeshResolution));
        ArgumentOutOfRangeException.ThrowIfNegative(spec.BlockDefinitionCount, nameof(spec.BlockDefinitionCount));
        ArgumentOutOfRangeException.ThrowIfNegative(spec.InstancesPerBlock, nameof(spec.InstancesPerBlock));
        ArgumentOutOfRangeException.ThrowIfLessThan(spec.ObjectsPerBlock, spec.BlockDefinitionCount == 0 ? 0 : 1, nameof(spec.ObjectsPerBlock));
        _ = checked((spec.MeshResolution + 1) * (spec.MeshResolution + 1));
        int direct = checked(spec.CurveCount + spec.SurfaceCount + spec.BrepCount);
        int grids = spec.MeshResolution > 0 ? 1 : 0;
        int objects = checked(direct + grids + spec.BlockDefinitionCount * spec.InstancesPerBlock);
        _ = checked(objects + spec.BlockDefinitionCount * spec.ObjectsPerBlock);

        SceneEdits edits = new(doc);
        using ObjectAttributes attributes = new();
        try {
            int[] layers = AddLayers(doc, edits, spec.LayerCount, new DeterministicLcg(spec.Seed), cancellationToken);
            int current = doc.Layers.CurrentLayerIndex;
            int LayerIndex(int item) => layers.Length == 0 ? current : layers[item % layers.Length];

            BoundingBox AddShapes<T>(BoundingBox initial, int count, uint seed, int first, Func<DeterministicLcg, int, int, (T Shape, DeterministicLcg Next)> build)
                where T : GeometryBase {
                int columns = GridColumns(count);
                return Enumerable.Range(0, count).Aggregate((Rng: new DeterministicLcg(seed), Bounds: initial), (state, index) => {
                    cancellationToken.ThrowIfCancellationRequested();
                    (T shape, DeterministicLcg next) = build(state.Rng, index, columns);
                    using (shape) {
                        attributes.LayerIndex = LayerIndex(first + index);
                        edits.AddObject(doc.Objects.Add(shape, attributes), typeof(T).Name, index);
                        return (next, BoundingBox.Union(state.Bounds, shape.GetBoundingBox(accurate: false)));
                    }
                }).Bounds;
            }

            const double CurveSpan = 80d;
            const double SurfaceExtent = 25d;
            BoundingBox curves = AddShapes(BoundingBox.Empty, spec.CurveCount, unchecked(spec.Seed + 1u), 0,
                static (rng, index, columns) => BuildCurve(rng, 64, 3, CurveSpan, GridOffset(index, columns, CurveSpan * 0.25d)));
            BoundingBox surfaces = AddShapes(curves, spec.SurfaceCount, unchecked(spec.Seed + 2u), spec.CurveCount,
                static (rng, index, columns) => BuildSurface(rng, SurfaceExtent, GridOffset(index, columns, SurfaceExtent * 1.25d)));
            BoundingBox solids = AddShapes(surfaces, spec.BrepCount, unchecked(spec.Seed + 3u), spec.CurveCount + spec.SurfaceCount,
                static (rng, index, columns) => BuildBox(rng, GridOffset(index, columns, 8d * 1.4d), 8d, 2d));
            BoundingBox bounds = AddShapes(solids, grids, unchecked(spec.Seed + 4u), direct,
                (rng, _, _) => (CreateGridMesh(spec.MeshResolution, spec.MeshResolution, perturbation: 0.75d, seed: rng.State), rng));
            BoundingBox placed = AddBlocks(spec, edits, bounds, cancellationToken, (definition, pose, index) => {
                attributes.LayerIndex = LayerIndex(direct + grids + index);
                return doc.Objects.AddInstanceObject(definition, pose, attributes);
            });
            cancellationToken.ThrowIfCancellationRequested();
            return new SceneSummary(objects, placed);
        } catch (Exception failure) {
            edits.Rollback(failure);
            throw;
        }
    }

    private static int[] AddLayers(RhinoDoc doc, SceneEdits edits, int count, DeterministicLcg seed, CancellationToken cancellationToken) {
        int[] layers = new int[count];
        _ = seed.Generate(layers.AsSpan(), (rng, index) => {
            cancellationToken.ThrowIfCancellationRequested();
            (int r, DeterministicLcg red) = rng.NextInt(32, 240);
            (int g, DeterministicLcg green) = red.NextInt(32, 240);
            (int b, DeterministicLcg next) = green.NextInt(32, 240);
            using Layer layer = new() {
                Color = Color.FromArgb(r, g, b),
                ParentLayerId = index % 3 is 0 ? Guid.Empty : doc.Layers[layers[index - 1]].Id,
            };
            return (edits.AddLayer(layer, index), next);
        });
        return layers;
    }

    private static BoundingBox AddBlocks(SceneSpec spec, SceneEdits edits, BoundingBox initial, CancellationToken cancellationToken, Func<int, Transform, int, Guid> place) {
        int columns = GridColumns(spec.ObjectsPerBlock);
        return Enumerable.Range(0, spec.BlockDefinitionCount).Aggregate(
            (Definitions: new DeterministicLcg(unchecked(spec.Seed + 5u)), Placements: new DeterministicLcg(unchecked(spec.Seed + 6u)), Bounds: initial),
            (state, definition) => {
                cancellationToken.ThrowIfCancellationRequested();
                (ImmutableArray<Brep> parts, DeterministicLcg definitions) = GenerateGeometry(state.Definitions, spec.ObjectsPerBlock,
                    (rng, index) => {
                        cancellationToken.ThrowIfCancellationRequested();
                        return BuildBox(rng, GridOffset(index, columns, 4d * 1.4d), 4d, 0.5d);
                    });
                (DeterministicLcg Rng, BoundingBox Bounds) placed;
                try {
                    cancellationToken.ThrowIfCancellationRequested();
                    (int id, string name) = edits.AddDefinition(parts);
                    Point3d[] memberCorners = spec.InstancesPerBlock == 0
                        ? []
                        : [.. parts.SelectMany(static part => part.GetBoundingBox(accurate: false).GetCorners())];
                    placed = Enumerable.Range(0, spec.InstancesPerBlock)
                        .Aggregate((Rng: state.Placements, state.Bounds), (current, index) => {
                            cancellationToken.ThrowIfCancellationRequested();
                            (Point3d origin, DeterministicLcg point) = SamplePoint(current.Rng, 120d);
                            (double angle, DeterministicLcg after) = point.NextRange(0d, double.Tau);
                            Transform pose = Transform.Translation(origin.X, origin.Y, origin.Z + definition * 2d)
                                * Transform.Rotation(angle, Vector3d.ZAxis, Point3d.Origin);
                            int placement = definition * spec.InstancesPerBlock + index;
                            edits.AddObject(place(id, pose, placement), name, index);
                            return (after, BoundingBox.Union(current.Bounds, new BoundingBox(memberCorners, pose)));
                        });
                } catch (Exception failure) {
                    Recover(Released(parts), failure);
                    throw;
                }

                _ = Released(parts).Run();
                return (definitions, placed.Rng, placed.Bounds);
            }).Bounds;
    }

    private sealed class SceneEdits(RhinoDoc doc) {
        private readonly Stack<IO<Unit>> _undo = new();

        internal void AddObject(Guid id, string name, int index)
            => _ = Tracked(id != Guid.Empty ? id : throw new InvalidOperationException(
                    FormattableString.Invariant($"Rhino declined fixture object {index} ({name}).")),
                "object", key => doc.Objects.FindId(key) is not { } found || doc.Objects.Delete(found, quiet: true, ignoreModes: true));

        internal int AddLayer(Layer layer, int index)
            => Tracked(doc.Layers.Add(layer) switch {
                < 0 => throw new InvalidOperationException(FormattableString.Invariant($"Rhino declined fixture layer {index}.")),
                var added => added,
            }, "layer", key => doc.Layers.Delete(key, quiet: true));

        internal (int Index, string Name) AddDefinition(IEnumerable<GeometryBase> parts) {
            string name = doc.InstanceDefinitions.GetUnusedInstanceDefinitionName();
            return (Tracked(doc.InstanceDefinitions.Add(name, string.Empty, Point3d.Origin, parts) switch {
                < 0 => throw new InvalidOperationException($"Rhino declined fixture block '{name}'."),
                var added => added,
            }, "block definition", key => doc.InstanceDefinitions.Delete(key, deleteReferences: false, quiet: true)), name);
        }

        private T Tracked<T>(T id, string kind, Func<T, bool> remove) {
            _undo.Push(IO.lift(() => remove(id) ? unit : throw new InvalidOperationException(
                FormattableString.Invariant($"Rhino could not remove fixture {kind} {id}."))));
            return id;
        }

        internal void Rollback(Exception failure) => Recover(Calls.Each(toSeq(_undo)), failure);
    }

    private static (NurbsCurve Shape, DeterministicLcg Next) BuildCurve(DeterministicLcg rng, int count, int degree, double span, Vector3d offset) {
        double step = span / (count - 1);
        double displacement = step * 0.35d;
        double jitter = (step, span + displacement) switch {
            ( > 0d, < double.PositiveInfinity) => displacement,
            _ => throw new ArgumentOutOfRangeException(nameof(span), span, "Fixture control point spacing and extent must fit in finite coordinates."),
        };

        (ImmutableArray<Point3d> points, DeterministicLcg next) = rng.Generate(count, (cursor, index) => {
            double t = index / (double)(count - 1);
            (Vector3d delta, DeterministicLcg after) = SampleVector(cursor, -jitter, jitter);
            return (new Point3d(index * step, double.Sin(t * double.Tau * 2d) * (span * 0.15d),
                double.Cos(t * double.Tau) * (span * 0.1d)) + delta + offset, after);
        });
        return (RequireGeometry(NurbsCurve.Create(periodic: false, degree, points)), next);
    }

    private static (NurbsSurface Shape, DeterministicLcg Next) BuildSurface(DeterministicLcg rng, double extent, Vector3d offset) {
        const int Side = 10;
        (ImmutableArray<Point3d> points, DeterministicLcg next) = rng.Generate(Side * Side, (state, index) => {
            double u = index / Side / (double)(Side - 1);
            double v = index % Side / (double)(Side - 1);
            (double noise, DeterministicLcg after) = state.NextSigned();
            double z = (double.Sin(u * double.Tau) * double.Cos(v * double.Tau) + noise * 0.25d) * 2.5d;
            return (new Point3d(u * extent, v * extent, z) + offset, after);
        });
        return (RequireGeometry(NurbsSurface.CreateFromPoints(points, Side, Side, 3, 3)), next);
    }

    private static (Brep Shape, DeterministicLcg Next) BuildBox(DeterministicLcg rng, Vector3d offset, double size, double jitter) {
        (Point3d corner, DeterministicLcg located) = SamplePoint(rng, jitter);
        (Vector3d span, DeterministicLcg next) = SampleVector(located, size * 0.5d, size * 1.1d);
        Point3d min = corner + offset;
        return (RequireGeometry(Brep.CreateFromBox(new BoundingBox(min, min + span))), next);
    }

    private static Mesh PrepareMesh(Mesh? created, DeterministicLcg rng, double amplitude, bool solid = false) {
        Mesh mesh = created ?? throw new InvalidOperationException("Rhino could not construct the fixture mesh.");
        try {
            _ = when(amplitude > 0d,
                when(solid, IO.lift(() => ignore(mesh.Vertices.CombineIdentical(ignoreNormals: true, ignoreAdditional: true)))).As() >>
                IO.lift(() => PerturbMesh(mesh.Vertices, rng, amplitude))).As().Run();
            return mesh.Compact() && mesh.Normals.ComputeNormals() && mesh.IsValid && (!solid || mesh.IsSolid)
                ? mesh
                : throw new InvalidOperationException("Rhino could not finish the fixture mesh.");
        } catch {
            mesh.Dispose();
            throw;
        }
    }

    private static void PerturbMesh(MeshVertexList vertices, DeterministicLcg rng, double amplitude)
        => _ = toSeq(LanguageExt.List.unfold(rng, static cursor => Some(SampleVector(cursor, -1d, 1d)))
                .Take(vertices.Count).Index())
            .Iter(row => ignore(vertices.SetVertex(row.Index, vertices.Point3dAt(row.Index) + row.Item * amplitude)
                ? unit
                : throw new InvalidOperationException(FormattableString.Invariant($"Rhino declined displacement of fixture vertex {row.Index}."))));

    private static (ImmutableArray<T> Shapes, DeterministicLcg Next) GenerateGeometry<T>(
        DeterministicLcg seed, int count, Func<DeterministicLcg, int, (T Shape, DeterministicLcg Next)> build) where T : GeometryBase {
        T[] shapes = new T[count];
        try {
            DeterministicLcg next = seed.Generate(shapes.AsSpan(), build);
            return (ImmutableCollectionsMarshal.AsImmutableArray(shapes), next);
        } catch (Exception failure) {
            Recover(Released(shapes.OfType<T>()), failure);
            throw;
        }
    }

    private static IO<Unit> Released<T>(IEnumerable<T> shapes) where T : GeometryBase
        => Calls.Each(toSeq(shapes).Map(static shape => IO.lift(shape.Dispose))).Map(unit);

    private static void Recover<T>(IO<T> cleanup, Exception failure)
        => _ = cleanup.RunSafe().Match(Succ: static _ => unit,
            Fail: errors => throw new AggregateException(errors.AsIterable().Select(static error => error.ToException()).Prepend(failure)));

    private static T RequireGeometry<T>(T? geometry) where T : GeometryBase {
        try {
            return geometry is { IsValid: true } ? geometry : throw new InvalidOperationException($"Rhino could not construct fixture {typeof(T).Name}.");
        } catch {
            geometry?.Dispose();
            throw;
        }
    }

    private static double Distance(double value, bool allowZero = false, [CallerArgumentExpression(nameof(value))] string? parameter = null)
        => value switch {
            > 0d and < double.PositiveInfinity => value,
            0d when allowZero => value,
            _ => throw new ArgumentOutOfRangeException(parameter, value, "Fixture distances must be finite and within range."),
        };

    private static void ValidateGrid(int xCount, int yCount) {
        ArgumentOutOfRangeException.ThrowIfNegativeOrZero(xCount);
        ArgumentOutOfRangeException.ThrowIfNegativeOrZero(yCount);
        _ = checked((xCount + 1) * (yCount + 1));
    }

    private static void RequireMeshRange(double step, double maximum, double perturbation, string extentParameter)
        => _ = ((float)step, float.IsFinite((float)maximum), float.IsFinite((float)(maximum + perturbation))) switch {
            ( <= 0f, _, _) or (_, false, _) =>
                throw new ArgumentOutOfRangeException(extentParameter, "Fixture mesh coordinates must fit in single precision."),
            (_, _, false) =>
                throw new ArgumentOutOfRangeException(nameof(perturbation), perturbation, "Displaced fixture mesh coordinates must fit in single precision."),
            _ => unit,
        };

    private static int GridColumns(int count) => (int)double.Ceiling(double.Sqrt(count));

    private static Vector3d GridOffset(int index, int columns, double pitch) => new(index % columns * pitch, index / columns * pitch, 0d);

    private static (Point3d Value, DeterministicLcg Next) SamplePoint(DeterministicLcg rng, double span) {
        (Vector3d value, DeterministicLcg next) = SampleVector(rng, -1d, 1d);
        return (Point3d.Origin + value * span, next);
    }

    private static (Vector3d Value, DeterministicLcg Next) SampleVector(DeterministicLcg rng, double min, double max)
        => rng.NextTriple(min, max, static (x, y, z) => new Vector3d(x, y, z));
}
