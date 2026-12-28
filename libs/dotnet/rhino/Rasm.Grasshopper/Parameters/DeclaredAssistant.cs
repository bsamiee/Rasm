using System.Collections.Generic;
using System.Diagnostics;
using Grasshopper2;
using Grasshopper2.Data;
using Grasshopper2.Display;
using Grasshopper2.Doc;
using Grasshopper2.Parameters;
using Grasshopper2.Parsing;
using Grasshopper2.Types;
using Grasshopper2.Types.Assistant;
using Grasshopper2.Types.Shapes;
using Grasshopper2.UI;
using Grasshopper2.UI.Icon;
using GrasshopperIO;
using Rasm.Grasshopper.Solutions;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rhino;

namespace Rasm.Grasshopper.Parameters;

// --- [TYPES] ---------------------------------------------------------------------------

internal interface IModelParts {
    public Option<Seq<ModelPart>> PartsOf(IPear pear);
}

internal sealed class DeclaredAssistant<T>(TypeDefinition<T> definition, Option<TextForm<T>> syntax, Seq<string> constructors, Seq<Conversion> accepted,
    Func<Nomen, Access, AbstractParameter> create)
    : TypeAssistant<T>(Naming.Format<T>(casing: Prose.GrammarCasing.Lower)), ITypeAssistant, IModelParts where T : notnull {
    private readonly Seq<Conversion> _accepted = accepted;
    private readonly Func<Type, Option<IGathering<T>>> _gathering = memoUnsafe<Type, Option<IGathering<T>>>(item =>
        accepted.Choose(static conversion => Optional(conversion as IGathering<T>)).Find(gathering => gathering.Takes(item)));

    // --- [IDENTITY]

    internal TypeDefinition<T> Definition => definition;

    internal Fin<AbstractParameter> Parameter(Nomen nomen, Access access) => Try.lift(() => create(nomen, access)).Run();

    public override IIcon Icon => definition.Icon.IfNone(() => base.Icon);

    public override IEnumerable<string> Constructors => constructors;

    // --- [CONVERSIONS]

    internal bool Gathers { get; } = accepted.Exists(static conversion => conversion is IGathering<T>);

    internal Seq<string> Accepts
        => _accepted.Map(static conversion => string.Concat(
            Naming.Format(conversion.Source, conversion is IGathering<T> ? Prose.GrammarNumber.Plural : Prose.GrammarNumber.Singular, casing: Prose.GrammarCasing.Upper),
            ": ", conversion.Explanation)).Strict();

    internal SolutionData Collected(Solution solution, ITree[] sources) {
        long started = Stopwatch.GetTimestamp();
        ConversionRecord record = new();
        Tree<T> tree = Taken(Garden.MergeITrees(sources), record, solution.Token);
        SolutionData result = SolutionData.FromData(solution.Id, Stopwatch.GetElapsedTime(started), tree);
        result.AddMessages(Messages.FromConversionRecord(record));
        return result;
    }

    internal Tree<T> Taken(ITree tree, ConversionRecord record, CancellationToken token)
        => tree switch {
            Tree<T> held => held,
            { PathCount: 0 } => Garden.TreeEmpty<T>(),
            _ => Garden.TreeFromTwigs(tree.Paths, tree.AllTwigs.Select(twig => Taken(twig, record, token)).ToArray()),
        };

    private Twig<T> Taken(ITwig twig, ConversionRecord record, CancellationToken token)
        => twig.ItemCount is 0 ? Garden.TwigNulls<T>(twig.LeafCount) : _gathering(twig.Constraint).Match(
            Some: gathering => Garden.TwigFromPears<T>([gathering.Gathered(twig, record, token)]),
            None: () => twig.Constraint.IsSealed || !twig.NonNullPears.Any(pear => _gathering(pear.Type).IsSome) ? twig.TryConvert<T>(token, record) : Mixed(twig, record, token));

    private Twig<T> Mixed(ITwig twig, ConversionRecord record, CancellationToken token)
        => Garden.TwigFromPears(twig.Pears.Select((pear, index) => (Pear: pear, Index: index, Gathering: Optional(pear).Bind(held => _gathering(held.Type))))
            .GroupBy(static row => (row.Gathering, Index: row.Gathering.IsSome ? -1 : row.Index), static row => row.Pear)
            .Select(group => (Branch: Garden.ITwigFromPears(group), group.Key.Gathering))
            .Select(set => set.Gathering.Match(
                Some: gathering => gathering.Gathered(set.Branch, record, token),
                None: () => set.Branch.TryConvert<T>(token, record)[0]))
            .ToArray());

    // --- [VALUES]

    public override T Copy(T instance)
        => definition.Copy.Map(copy => copy(instance))
            .IfNone(() => definition.Geometry.Map(role => role.Copied(instance)).IfNone(() => DerivedDefaults<T>.Copied(instance)));

    public override int Sort(T a, T b) => (a, b) switch {
        (null, null) => 0,
        (null, _) => -1,
        (_, null) => 1,
        _ => definition.Sort.Map(sort => sort(a, b)).IfNone(() => StringComparer.Ordinal.Compare(Format(a), Format(b))),
    };

    public override string DescribePrimary(Pear<T> pear) => definition.Description(pear).Primary;

    public override string DescribeSecondary(Pear<T> pear) => definition.Description(pear).Secondary;

    public override IValueDisplay Show(Pear<T> pear) => definition.Display.Map(display => display(pear)).IfNone(() => base.Show(pear));

    public override bool Test(T instance, out string invalidReason)
        => (invalidReason = string.Join(System.Environment.NewLine, definition.Invalid(instance).ToSeq()
            + definition.Shapes(Garden.Pear(instance)).Choose(static part => part.IsValidWithLog(out string log) ? None : Some(log)))).Length is 0;

    // --- [TEXT]

    public override string Format(T instance) => syntax.Map(form => form.Format(instance)).IfNone(() => base.Format(instance));

    public override Result<T> Parse(string constructor, string text, Pear<T> existing)
        => syntax.Match(
            Some: form => form.Parse(constructor, text, Optional(existing).Map(static pear => pear.Item)).Bind<T>(value => Test(value, out string reason)
                ? value : TextForm.Refused(RhinoReason.Invalid, text, 0, text.Length, Error.New(reason))).Match(
                Succ: value => Result<T>.Succeed(value, text, 0, text.Length),
                Fail: error => TextForm<T>.Failed(error, text)),
            None: () => base.Parse(constructor, text, existing));

    // --- [PERSISTENCE]

    public override bool Write(IWriter writer, Name location, T instance)
        => definition.Storage.Write(writer, location, instance).Match(Succ: static _ => true, Fail: static error => Session.Failed(error).Return(anything: false));

    public override bool Read(IReader reader, Name location, out T instance)
        => Answered(definition.Storage.Read(reader, location).Match(
            Succ: static held => (true, held),
            Fail: error => (Session.Failed(error).Return(anything: false), Result<T>.Fail(error.Message, location.ToString()).Value)), out instance);

    // --- [HOST]

    public override bool Pick(Pear<T> existing, out Pear<T> pear)
        => Answered(definition.Pick.Bind(pick => Session.Run(pick(Optional(existing))).ToOption().Bind(static picked => picked)), existing, out pear);

    public override LinkResult Link(Pear<T> existing, out IPear relinked, RhinoDoc document)
        => Answered(definition.Link.Match(
            Some: link => link(existing, document).Match(
                Succ: found => found.Match<(LinkResult, IPear)>(Some: static held => (LinkResult.Relinked, held), None: () => (LinkResult.Unchanged, existing)),
                Fail: error => Session.Failed(error).Return<(LinkResult, IPear)>((LinkResult.Failed, existing))),
            None: () => (base.Link(existing, out IPear fallback, document), fallback)), out relinked);

    // --- [GEOMETRY]

    public override void Draw(Pear<T> pear, DisplayBag bag)
        => definition.Geometry.Bind(static role => role.Draw).Match(
            Some: draw => draw(pear, bag),
            None: () => PartsOf(pear).Match(
                Some: static parts => parts.Bind(static part => TypeDefinition.Placed(part, Rhino.Geometry.Transform.Identity)),
                None: () => definition.Shapes(pear).Map(static shape => (Shape: shape, HasMaterial: false)))
                .Iter(row => ignore(row.HasMaterial && row.Shape is Brep or Surface or SubD or Mesh
                    ? fun(() => bag.AddCurves(Wires(row.Shape).Map(curve => Garden.Pear(curve, pear.Meta))))()
                    : Assistant(row.Shape).Filter(static assistant => assistant.ZupportsDraw).Iter(assistant => assistant.Draw(Garden.IPear(row.Shape, pear.Meta), bag)))));

    public Option<Seq<ModelPart>> PartsOf(IPear pear) => definition.HasParts && pear is Pear<T> held ? Some(definition.Parts(held)) : None;

    public override IEnumerable<GeometryBase> ToGeometry(Pear<T> pear) => definition.Shapes(pear);

    public override object? Transform(T instance, Transform matrix)
        => matrix.IsValid ? definition.Geometry.Map(object (role) => role.Transformed(instance, matrix)).IfNone(() => base.Transform(instance, matrix)) : null;

    public override object? Deform(T instance, SpaceMorph morph)
        => definition.Geometry.Match(
            Some: role => role.Morphed(instance, morph).Match(Succ: static held => (object?)held, Fail: static error => Session.Failed(error).Return((object?)null)),
            None: () => base.Deform(instance, morph));

    public override BoundingBox BoundingBox(T instance)
        => definition.Shapes(Garden.Pear(instance)).Map(static part => part.GetBoundingBox(accurate: true)).Fold(Rhino.Geometry.BoundingBox.Empty, Rhino.Geometry.BoundingBox.Union);

    public override BoundingBox TransformBox(T instance, Transform transformation)
        => definition.Shapes(Garden.Pear(instance)).Map(part => part.GetBoundingBox(transformation)).Fold(Rhino.Geometry.BoundingBox.Empty, Rhino.Geometry.BoundingBox.Union);

    public override bool ClosestPoint(T instance, Point3d locus, out Point3d site)
        => Answered(
            Reached(instance, locus, static (assistant, part, at) => assistant.ZupportsClosestPoint && assistant.ClosestPoint(part, at, out Point3d found)
                ? Some(found) : None, static (distance, best) => distance < best), locus, out site);

    public override bool FurthestPoint(T instance, Point3d locus, out Point3d site)
        => Answered(
            Reached(instance, locus, static (assistant, part, at) => assistant.ZupportsFurthestPoint && assistant.FurthestPoint(part, at, out Point3d found)
                ? Some(found) : None, static (distance, best) => distance > best), locus, out site);

    // --- [MEASURES]

    public override bool Length(T instance, out double length) => Centroid(Metric.Length, instance, out length, out _);

    public override bool Area(T instance, out double area) => Centroid(Metric.Area, instance, out area, out _);

    public override bool Volume(T instance, out double volume) => Centroid(Metric.Volume, instance, out volume, out _);

    public override bool AreaCentroid(T instance, out double area, out Point3d centroid) => Centroid(Metric.Area, instance, out area, out centroid);

    public override bool VolumeCentroid(T instance, out double volume, out Point3d centroid) => Centroid(Metric.Volume, instance, out volume, out centroid);

    // --- [SUPPORT]

    bool ITypeAssistant.ZupportsDraw => definition.HasGeometry;

    bool ITypeAssistant.ZupportsBake => definition.HasGeometry;

    bool ITypeAssistant.ZupportsLink => definition.Link.IsSome;

    bool ITypeAssistant.ZupportsPick => definition.Pick.IsSome;

    bool ITypeAssistant.ZupportsReadWrite => true;

    bool ITypeAssistant.ZupportsRoundTripping => syntax.IsSome;

    bool ITypeAssistant.ZupportsDeform => definition.Geometry.IsSome;

    bool ITypeAssistant.ZupportsTransform => definition.Geometry.IsSome;

    bool ITypeAssistant.ZupportsBoundingBox => definition.HasGeometry;

    bool ITypeAssistant.ZupportsTransformBox => definition.HasGeometry;

    bool ITypeAssistant.ZupportsLength => definition.Measures(Metric.Length);

    bool ITypeAssistant.ZupportsArea => definition.Measures(Metric.Area);

    bool ITypeAssistant.ZupportsAreaCentroid => definition.Measures(Metric.Area);

    bool ITypeAssistant.ZupportsVolume => definition.Measures(Metric.Volume);

    bool ITypeAssistant.ZupportsVolumeCentroid => definition.Measures(Metric.Volume);

    bool ITypeAssistant.ZupportsClosestPoint => definition.HasGeometry;

    bool ITypeAssistant.ZupportsFurthestPoint => definition.HasGeometry;

    // --- [PARTS]

    private static Seq<Curve> Wires(GeometryBase shape)
        => shape switch {
            Brep brep => toSeq(brep.DuplicateEdgeCurves()),
            SubD subD => toSeq(subD.DuplicateEdgeCurves()),
            Mesh mesh => toSeq(Enumerable.Range(0, mesh.TopologyEdges.Count)).Map(Curve (edge) => new LineCurve(mesh.TopologyEdges.EdgeLine(edge))).Strict(),
            Surface surface => Optional(surface.ToBrep()).Map(static converted => {
                using Brep brep = converted;
                return toSeq(brep.DuplicateEdgeCurves()).Strict();
            }).IfNone([]),
            _ => [],
        };

    private Option<ITypeAssistant> Assistant(GeometryBase part)
        => Optional(TypeAssistantServer.FindByValue(part)).Filter(assistant => !ReferenceEquals(assistant, this));

    private Option<Point3d> Reached(T instance, Point3d locus, Func<ITypeAssistant, GeometryBase, Point3d, Option<Point3d>> find, Func<double, double, bool> better)
        => definition.Shapes(Garden.Pear(instance))
            .Choose(part => Assistant(part).Bind(assistant => find(assistant, part, locus)).Filter(static site => site.IsValid)
                .Map(point => (Point: point, Distance: point.DistanceToSquared(locus))).Filter(static row => double.IsFinite(row.Distance)))
            .Fold(Option<(Point3d Point, double Distance)>.None, (best, hit) => best.Filter(held => !better(hit.Distance, held.Distance)) || Some(hit))
            .Map(static hit => hit.Point);

    private bool Centroid(Metric metric, T instance, out double size, out Point3d centroid) {
        bool measured = Answered(Some(metric).Filter(definition.Measures).Map(_ => definition.Shapes(Garden.Pear(instance)))
            .Filter(shapes => metric != Metric.Volume || definition.Geometry.IsSome || shapes.ForAll(static shape => shape is Brep { IsSolid: true }))
            .Bind(metric.Measured), (0d, Point3d.Origin), out (double Size, Point3d Centroid) held);
        (size, centroid) = held;
        return measured;
    }

    private static bool Answered<TValue>(Option<TValue> found, TValue absent, out TValue value) => Answered((found.IsSome, found.IfNone(absent)), out value);

    private static TResult Answered<TResult, TValue>((TResult Result, TValue Value) answer, out TValue value) {
        value = answer.Value;
        return answer.Result;
    }
}

internal sealed class DeclaredCurveAssistant<T>(Func<T, Curve> curve) : CurveAssistant<T> where T : notnull {
    public override Curve ConvertToRhinoCurve(T instance) => curve(instance);
}

internal sealed class DeclaredSurfaceAssistant<T>(Func<T, Brep> surface) : SurfaceAssistant<T> where T : notnull {
    private static ISurfaceAssistant Host { get; } = TypeAssistantServer.FindSurfaceAssistantByType(typeof(Brep));

    public override BoundingBox BoundingBox(T instance) => Host.BoundingBox(surface(instance));

    public override Brep ConvertToBrep(T instance) => surface(instance);

    public override Vector3d EvaluateNormal(T instance, SurfaceLocus parameter) => Host.EvaluateNormal(surface(instance), parameter);

    public override Point3d EvaluatePosition(T instance, SurfaceLocus parameter) => Host.EvaluatePosition(surface(instance), parameter);

    public override Plane EvaluateTangent(T instance, SurfaceLocus parameter) => Host.EvaluateTangent(surface(instance), parameter);

    public override bool EvaluateUV(T instance, SurfaceLocus parameter, out Vector3d u, out Vector3d v) => Host.EvaluateUV(surface(instance), parameter, out u, out v);

    public override bool EvaluateCurvature(T instance, SurfaceLocus parameter, out SurfaceCurvature curvature) => Host.EvaluateCurvature(surface(instance), parameter, out curvature);

    public override object[] Explode(T instance) => Host.Explode(surface(instance));

    public override object[] ExplodeRecursive(T instance) => Host.ExplodeRecursive(surface(instance));

    public override object[] Slice(T instance, Plane plane, double tolerance) => Host.Slice(surface(instance), plane, tolerance);

    public override SurfaceLocus FindClosestParameter(T instance, Point3d point) => Host.FindClosestParameter(surface(instance), point);

    public override object FlipDirection(T instance) => Host.FlipDirection(surface(instance));

    public override bool IsClosed(T instance) => Host.IsClosed(surface(instance));

    public override bool IsPlanar(T instance, double tolerance) => Host.IsPlanar(surface(instance), tolerance);

    public override void IsPlanar(T instance, out Plane plane, out double deviation) => Host.IsPlanar(surface(instance), out plane, out deviation);
}
