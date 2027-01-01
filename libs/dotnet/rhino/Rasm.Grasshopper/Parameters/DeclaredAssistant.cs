using System.Collections.Generic;
using Grasshopper2;
using Grasshopper2.Data;
using Grasshopper2.Display;
using Grasshopper2.Doc;
using Grasshopper2.Parameters;
using Grasshopper2.Parsing;
using Grasshopper2.Types;
using Grasshopper2.Types.Assistant;
using Grasshopper2.Types.Conversion;
using Grasshopper2.Types.Shapes;
using Grasshopper2.UI;
using Grasshopper2.UI.Icon;
using GrasshopperIO;
using Rasm.Grasshopper.Solutions;
using Rasm.RhinoCommon;
using Rasm.Traversals;
using Rhino;

namespace Rasm.Grasshopper.Parameters;

// --- [TYPES] ---------------------------------------------------------------------------

internal interface IModelParts {
    public bool Shades { get; }

    public Seq<ModelPart> PartsOf(IPear pear);
}

internal sealed class DeclaredAssistant<T>(TypeDefinition<T> definition, Option<TextForm<T>> syntax, Seq<string> constructors, Seq<Conversion> accepted,
    Func<Nomen, Access, AbstractParameter> create)
    : TypeAssistant<T>(Naming.Format<T>(casing: Prose.GrammarCasing.Lower)), ITypeAssistant<T>, IModelParts where T : notnull {
    private readonly Seq<Conversion> _accepted = accepted;
    private readonly Seq<Conversion> _branches = accepted.Filter(static conversion => conversion.Gathers).Strict();

    private static Option<DeclaredAssistant<T>> Gathering(IParameter<T> owner)
        => Optional(owner.TypeAssistant as DeclaredAssistant<T>).Filter(static assistant => !assistant._branches.IsEmpty);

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

    // --- [IDENTITY]

    internal TypeDefinition<T> Definition => definition;
    public override IIcon Icon => definition.Icon.IfNone(() => base.Icon);
    public override IEnumerable<string> Constructors => constructors;

    internal Fin<AbstractParameter> Parameter(Nomen nomen, Access access) => Try.lift(() => create(nomen, access)).Run();

    // --- [CONVERSIONS]

    internal Seq<string> Accepts
        => _accepted.Map(static conversion => string.Concat(
            Naming.Format(conversion.Source, conversion.Gathers ? Prose.GrammarNumber.Plural : Prose.GrammarNumber.Singular, casing: Prose.GrammarCasing.Upper),
            ": ", conversion.Explanation)).Strict();

    internal static ITree Held(IParameter<T> owner, ITree? value)
        => value is null ? Garden.TreeEmpty<T>() : value is Tree<T> ? value
            : Gathering(owner).Map<ITree>(assistant => assistant.Taken(value, new ConversionRecord(), CancellationToken.None)).IfNone(value);

    internal static SolutionData Collected(IParameter<T> owner, Solution solution, Func<ITree[]> sources, Func<SolutionData> native)
        => Gathering(owner).Match(
            Some: assistant => sources() is { Length: > 0 } trees ? assistant.Collected(owner, solution, trees)
                : SolutionData.FromData(solution.Id, TimeSpan.Zero, Garden.TreeEmpty<T>()),
            None: native);

    private SolutionData Collected(IParameter owner, Solution solution, ITree[] trees) {
        TimeSpan started = solution.Age;
        owner.PostProcessInputTrees?.Invoke(trees);
        ConversionRecord record = new();
        Tree<T> tree = Taken(Garden.MergeITrees(trees), record, solution.Token);
        SolutionData result = SolutionData.FromData(solution.Id, solution.Age - started, tree);
        result.AddMessages(Messages.FromConversionRecord(record));
        return result;
    }

    private Tree<T> Taken(ITree tree, ConversionRecord record, CancellationToken token) {
        Func<Type, Option<Conversion>> gather = memoUnsafe<Type, Option<Conversion>>(item =>
            _branches.Find(route => item.IsAssignableTo(route.Source) || ConversionServer.FindConversion(item, route.Source) is { Merit: Merit.Direct }));
        return tree switch {
            Tree<T> held => held,
            { PathCount: 0 } => Garden.TreeEmpty<T>(),
            _ => Garden.TreeFromTwigs(tree.Paths, tree.AllTwigs.Select(Branch).ToArray()),
        };

        Twig<T> Branch(ITwig twig) {
            token.ThrowIfCancellationRequested();
            return twig.ItemCount is 0 ? Garden.TwigNulls<T>(twig.LeafCount) : gather(twig.Constraint).Match(
                Some: route => Garden.TwigFromOneValue(pear: route.Gathered(twig, record, token) as Pear<T>),
                None: () => twig.Constraint.IsSealed || !twig.NonNullPears.Any(pear => gather(pear.Type).IsSome)
                    ? twig.TryConvert<T>(token, record) ?? Garden.TwigNulls<T>(twig.LeafCount) : Mixed(twig));
        }

        Twig<T> Mixed(ITwig twig)
            => Garden.TwigFromPears(twig.Pears.Select((pear, index) => (Pear: pear, Key: Optional(pear).Bind(held => gather(held.Type)).ToEither(index)))
                .GroupBy(static row => row.Key, static row => row.Pear, (key, group) => (Key: key, Branch: Garden.ITwigFromPears(group)))
                .Select(set => set.Key.Match(
                    Left: _ => set.Branch.TryConvert<T>(token, record)?[0],
                    Right: route => route.Gathered(set.Branch, record, token) as Pear<T>))
                .ToArray());
    }

    // --- [VALUES]

    public override T Copy(T instance)
        => (definition.Copy.Map(copy => copy(instance)) || definition.Geometry.Map(role => role.Transformed(instance, Rhino.Geometry.Transform.Identity)))
            .IfNone(() => DerivedDefaults<T>.Copied(instance));

    public override int Sort(T a, T b) => (a, b) switch {
        (null, null) => 0,
        (null, _) => -1,
        (_, null) => 1,
        _ => definition.Sort.Map(sort => sort(a, b)).IfNone(() => StringComparer.Ordinal.Compare(Format(a), Format(b))),
    };

    public override string DescribePrimary(Pear<T> pear) => definition.Description(pear).Primary;

    public override string DescribeSecondary(Pear<T> pear) => definition.Description(pear).Secondary;

    public override IValueDisplay Show(Pear<T> pear) => definition.Display.Map(display => display(pear)).IfNone(() => base.Show(pear));

    bool ITypeAssistant.Test(object instance) => Valid((T)instance);
    bool ITypeAssistant<T>.Test(T instance) => Valid(instance);

    private bool Valid(T instance)
        => definition.Invalid(instance).ForAll(string.IsNullOrEmpty) && (!definition.HasGeometry || WithShapes(instance, static shapes => shapes.ForAll(static part => part.IsValid)));

    public override bool Test(T instance, out string invalidReason)
        => (invalidReason = string.Join(Environment.NewLine, definition.Invalid(instance).ToSeq() + (definition.HasGeometry
            ? WithShapes(instance, static parts => parts.Choose(static part => part.IsValidWithLog(out string log) ? None : Some(log)).Strict())
            : []))).Length is 0;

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
            Fail: static error => Session.Failed(error).Return(default((bool, T)))), out instance);

    bool ITypeAssistant.Read(IReader reader, Name location, out object? instance) => (instance = Read(reader, location, out T value) ? value : null) is not null;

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

    public bool Shades => definition.HasParts && definition.Geometry.ForAll(static role => role.Draw.IsNone);

    public override void Draw(Pear<T> pear, DisplayBag bag) => _ = Drawn(pear, bag, shaded: false);

    internal Unit Drawn(Pear<T> pear, DisplayBag bag, bool shaded)
        => definition.Geometry.Bind(static role => role.Draw).Match(
            Some: draw => draw(pear, bag),
            None: () => _ = definition.Placed(pear).Iter(shape => shape.Drawn(pear.Meta, bag, shaded)));

    public Seq<ModelPart> PartsOf(IPear pear) => pear.Item is T item ? definition.PartsOf(pear as Pear<T> ?? Garden.Pear(item, pear.Meta)) : [];

    public override IEnumerable<GeometryBase> ToGeometry(Pear<T> pear) => definition.Placed(pear).Map(static part => part.Moved()).Strict();

    public override object? Transform(T instance, Transform matrix)
        => matrix.IsValid ? definition.Geometry.Map(object (role) => role.Transformed(instance, matrix)).IfNone(() => base.Transform(instance, matrix)) : null;

    public override object? Deform(T instance, SpaceMorph morph)
        => definition.Geometry.Match(
            Some: role => role.Morphed(instance, morph).Match(Succ: static held => (object?)held, Fail: static error => Session.Failed(error).Return((object?)null)),
            None: () => base.Deform(instance, morph));

    public override BoundingBox BoundingBox(T instance) => TransformBox(instance, Rhino.Geometry.Transform.Identity);

    public override BoundingBox TransformBox(T instance, Transform transformation)
        => definition.Placed(Garden.Pear(instance))
            .Map(part => transformation.IsIdentity && part.Motion.IsIdentity ? part.Shape.GetBoundingBox(accurate: true) : part.Shape.GetBoundingBox(transformation * part.Motion))
            .Fold(Rhino.Geometry.BoundingBox.Empty, Rhino.Geometry.BoundingBox.Union);

    public override bool ClosestPoint(T instance, Point3d locus, out Point3d site)
        => Answered(
            Reached(instance, locus, static (assistant, part, at) => assistant.ZupportsClosestPoint && assistant.ClosestPoint(part, at, out Point3d found)
                ? Some(found) : None, identity), locus, out site);

    public override bool FurthestPoint(T instance, Point3d locus, out Point3d site)
        => Answered(
            Reached(instance, locus, static (assistant, part, at) => assistant.ZupportsFurthestPoint && assistant.FurthestPoint(part, at, out Point3d found)
                ? Some(found) : None, static distance => -distance), locus, out site);

    // --- [MEASURES]

    public override bool Length(T instance, out double length) => Size(Metric.Length, instance, out length);
    public override bool Area(T instance, out double area) => Size(Metric.Area, instance, out area);
    public override bool Volume(T instance, out double volume) => Size(Metric.Volume, instance, out volume);
    public override bool AreaCentroid(T instance, out double area, out Point3d centroid) => Centroid(Metric.Area, instance, out area, out centroid);
    public override bool VolumeCentroid(T instance, out double volume, out Point3d centroid) => Centroid(Metric.Volume, instance, out volume, out centroid);

    // --- [PARTS]

    private TResult WithShapes<TResult>(T instance, Func<Seq<GeometryBase>, TResult> read) {
        Seq<PlacedShape> parts = definition.Placed(Garden.Pear(instance));
        return parts.ForAll(static part => part.Motion.IsIdentity)
            ? read(parts.Map(static part => part.Shape))
            : parts.MapM(static part => Scopes.Retained(part.Shape, LanguageExt.IO.lift(part.Moved))).Map(read).Bracket().RunSafe().ThrowIfFail();
    }

    private Option<Point3d> Reached(T instance, Point3d locus, Func<ITypeAssistant, GeometryBase, Point3d, Option<Point3d>> find, Func<double, double> order)
        => WithShapes(instance, shapes => shapes
            .Choose(part => Optional(TypeAssistantServer.FindByValue(part)).Filter(assistant => !ReferenceEquals(assistant, this))
                .Bind(assistant => find(assistant, part, locus)).Filter(static site => site.IsValid)
                .Map(point => (Point: Some(point), Distance: order(point.DistanceToSquared(locus)))).Filter(static row => double.IsFinite(row.Distance)))
            .DefaultIfEmpty().MinBy(static row => row.Distance).Point);

    private Option<TResult> Measure<TResult>(Metric metric, T instance, Func<Metric, Seq<GeometryBase>, Option<TResult>> read)
        => !definition.Measures(metric) ? None : WithShapes(instance, shapes =>
            metric != Metric.Volume || definition.Geometry.IsSome || shapes.ForAll(static shape => shape is Brep { IsSolid: true })
                ? read(metric, shapes) : None);

    private bool Size(Metric metric, T instance, out double size)
        => Answered(Measure(metric, instance, static (request, shapes) => request.Size(shapes)), 0d, out size);

    private bool Centroid(Metric metric, T instance, out double size, out Point3d centroid) {
        bool measured = Answered(Measure(metric, instance, static (request, shapes) => request.Measured(shapes)), (0d, Point3d.Origin), out (double Size, Point3d Centroid) held);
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
