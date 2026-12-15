using System.Collections.Generic;
using Grasshopper2.Data;
using Grasshopper2.Display;
using Grasshopper2.Parsing;
using Grasshopper2.Types.Assistant;
using Grasshopper2.Types.Shapes;
using Grasshopper2.UI.Icon;
using GrasshopperIO;
using Rasm.RhinoCommon.Documents.Host;
using Rhino;
using Rhino.DocObjects;
using Rhino.FileIO;

namespace Rasm.Grasshopper.Types;

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class DeclaredAssistant<T>(TypeDefinition<T> definition)
    : TypeAssistant<T>(string.Concat(typeof(T).Name[..1].ToLowerInvariant(), typeof(T).Name[1..])), ITypeAssistant where T : notnull {

    // --- [IDENTITY]

    public override IIcon Icon => definition.Icon.IfNone(() => base.Icon);

    public override IEnumerable<string> Constructors => definition.Text.Map(text => text.Constructors.IsEmpty ? Seq(Name) : text.Constructors).IfNone([]);

    // --- [VALUES]

    public override T Copy(T instance) => definition.Copy.IfNone(DerivedDefaults<T>.Copied)(instance);

    public override int Sort(T a, T b) => a is null || b is null ? base.Sort(a, b) : definition.Sort.Map(sort => sort(a, b)).IfNone(() => base.Sort(a, b));

    public override string DescribePrimary(Pear<T> pear) => definition.Description(pear).Primary;

    public override string DescribeSecondary(Pear<T> pear) => definition.Description(pear).Secondary;

    public override IValueDisplay Show(Pear<T> pear) => definition.Display.Map(display => display(pear)).IfNone(() => base.Show(pear));

    public override bool Test(T instance, out string invalidReason)
        => (invalidReason = string.Join(Environment.NewLine, definition.Invalid(instance).ToSeq()
            + Parts(instance).Choose(static part => part.IsValidWithLog(out string log) ? None : Some(log)))).Length is 0;

    // --- [TEXT]

    public override string Format(T instance) => definition.Text.Map(text => text.Format(instance)).IfNone(() => base.Format(instance));

    public override Result<T> Parse(string constructor, string text, Pear<T> existing)
        => definition.Text.Match(
            Some: form => form.Parse(constructor, text, Optional(existing).Map(static pear => pear.Item)).Match(
                Succ: value => Result<T>.Succeed(value, text),
                Fail: error => Result<T>.Fail(error.Message, text)),
            None: () => base.Parse(constructor, text, existing));

    // --- [PERSISTENCE]

    public override bool Write(IWriter writer, Name location, T instance) => Try.lift(fun(() => definition.Storage.Write(writer, location, instance))).Run().IsSucc;

    public override bool Read(IReader reader, Name location, out T instance) {
        (bool read, T value) = definition.Storage.Read(reader, location).Match(
            Succ: static held => (true, held),
            Fail: _ => (base.Read(reader, location, out T fallback), fallback));
        instance = value;
        return read;
    }

    // --- [HOST]

    public override bool Pick(Pear<T> existing, out Pear<T> pear)
        => Answered(definition.Pick.Bind(pick => Session.Run(pick(existing)).ToOption().Bind(static picked => picked)), existing, out pear);

    public override LinkResult Link(Pear<T> existing, out IPear relinked, RhinoDoc document) {
        (LinkResult result, IPear value) = definition.Link.Match<(LinkResult, IPear)>(
            Some: link => link(existing, document).Match<(LinkResult, IPear)>(
                Succ: found => found.Match<(LinkResult, IPear)>(Some: static held => (LinkResult.Relinked, held), None: () => (LinkResult.Unchanged, existing)),
                Fail: _ => (LinkResult.Failed, existing)),
            None: () => (base.Link(existing, out IPear fallback, document), fallback));
        relinked = value;
        return result;
    }

    // --- [GEOMETRY]

    public override void Draw(Pear<T> pear, DisplayBag bag)
        => definition.Geometry.Iter(role => role.Draw.Match(
            Some: draw => draw(pear, bag),
            None: () => role.Parts(pear.Item).Iter(part => Optional(TypeAssistantServer.FindByValue(part)).Iter(assistant => assistant.Draw(Garden.IPear(part, pear.Meta), bag)))));

    public override IEnumerable<GeometryBase> ToGeometry(Pear<T> pear) => Parts(pear.Item);

    public override ObjectAttributes ModifyBakeAttributes(Pear<T> pear, RhinoDoc document, ObjectAttributes initial) => Attributed(pear, initial);

    public override ObjectAttributes ModifyBakeAttributes(Pear<T> pear, File3dm file, ObjectAttributes initial) => Attributed(pear, initial);

    public override object Transform(T instance, Transform matrix) => definition.Geometry.Map(object (role) => role.Transformed(instance, matrix)).IfNone(() => base.Transform(instance, matrix));

    public override object? Deform(T instance, SpaceMorph morph)
        => definition.Geometry.Match(
            Some: role => role.Morphed(instance, morph).Match(Succ: static held => (object?)held, Fail: static _ => null),
            None: () => base.Deform(instance, morph));

    public override BoundingBox BoundingBox(T instance)
        => Parts(instance).Fold(Rhino.Geometry.BoundingBox.Empty, static (box, part) => Rhino.Geometry.BoundingBox.Union(box, part.GetBoundingBox(accurate: true)));

    public override BoundingBox TransformBox(T instance, Transform transformation)
        => Parts(instance).Fold(Rhino.Geometry.BoundingBox.Empty, (box, part) => Rhino.Geometry.BoundingBox.Union(box, part.GetBoundingBox(transformation)));

    public override bool ClosestPoint(T instance, Point3d locus, out Point3d site)
        => Answered(Reached(instance, locus, static (assistant, part, at) => (assistant.ClosestPoint(part, at, out Point3d found), found), static (sites, reach) => sites.MinBy(reach)), locus, out site);

    public override bool FurthestPoint(T instance, Point3d locus, out Point3d site)
        => Answered(Reached(instance, locus, static (assistant, part, at) => (assistant.FurthestPoint(part, at, out Point3d found), found), static (sites, reach) => sites.MaxBy(reach)), locus, out site);

    // --- [MEASURES]

    public override bool Length(T instance, out double length) => Answered(Measured(Metric.Length, instance).Map(static held => held.Size), 0d, out length);

    public override bool Area(T instance, out double area) => Answered(Measured(Metric.Area, instance).Map(static held => held.Size), 0d, out area);

    public override bool Volume(T instance, out double volume) => Answered(Measured(Metric.Volume, instance).Map(static held => held.Size), 0d, out volume);

    public override bool AreaCentroid(T instance, out double area, out Point3d centroid) => Centroid(Metric.Area, instance, out area, out centroid);

    public override bool VolumeCentroid(T instance, out double volume, out Point3d centroid) => Centroid(Metric.Volume, instance, out volume, out centroid);

    // --- [SUPPORT]

    bool ITypeAssistant.ZupportsDraw => definition.Geometry.IsSome;

    bool ITypeAssistant.ZupportsBake => definition.Geometry.IsSome;

    bool ITypeAssistant.ZupportsLink => definition.Link.IsSome;

    bool ITypeAssistant.ZupportsPick => definition.Pick.IsSome;

    bool ITypeAssistant.ZupportsReadWrite => true;

    bool ITypeAssistant.ZupportsRoundTripping => definition.Text.IsSome;

    bool ITypeAssistant.ZupportsDeform => definition.Geometry.IsSome;

    bool ITypeAssistant.ZupportsTransform => definition.Geometry.IsSome;

    bool ITypeAssistant.ZupportsBoundingBox => definition.Geometry.IsSome;

    bool ITypeAssistant.ZupportsTransformBox => definition.Geometry.IsSome;

    bool ITypeAssistant.ZupportsLength => Measures(Metric.Length);

    bool ITypeAssistant.ZupportsArea => Measures(Metric.Area);

    bool ITypeAssistant.ZupportsAreaCentroid => Measures(Metric.Area);

    bool ITypeAssistant.ZupportsVolume => Measures(Metric.Volume);

    bool ITypeAssistant.ZupportsVolumeCentroid => Measures(Metric.Volume);

    bool ITypeAssistant.ZupportsClosestPoint => definition.Geometry.IsSome;

    bool ITypeAssistant.ZupportsFurthestPoint => definition.Geometry.IsSome;

    // --- [PARTS]

    private Seq<GeometryBase> Parts(T instance) => definition.Geometry.Map(role => role.Parts(instance)).IfNone([]);

    private ObjectAttributes Attributed(Pear<T> pear, ObjectAttributes initial) => definition.Geometry.Map(role => role.Attributes(pear, initial)).IfNone(initial);

    private bool Measures(Metric metric) => definition.Geometry.Exists(role => role.Metrics.Contains(metric));

    private Option<Point3d> Reached(
        T instance, Point3d locus, Func<ITypeAssistant, GeometryBase, Point3d, (bool Found, Point3d Site)> find, Func<Seq<Point3d>, Func<Point3d, double>, Point3d> pick)
        => Some(Parts(instance)
                .Choose(part => Optional(TypeAssistantServer.FindByValue(part)).Map(assistant => find(assistant, part, locus)))
                .Filter(static hit => hit.Found && hit.Site.IsValid)
                .Map(static hit => hit.Site))
            .Filter(static sites => !sites.IsEmpty)
            .Map(sites => pick(sites, site => site.DistanceToSquared(locus)));

    private Option<(double Size, Point3d Centroid)> Measured(Metric metric, T instance)
        => definition.Geometry.Filter(role => role.Metrics.Contains(metric)).Bind(role => metric switch {
            Metric.Length => Mass(LengthMassProperties.Compute(role.Parts(instance).Choose(static part => part is Curve curve ? Some(curve) : None)), static mass => (mass.Length, mass.Centroid)),
            Metric.Area => Mass(AreaMassProperties.Compute(role.Parts(instance)), static mass => (mass.Area, mass.Centroid)),
            Metric.Volume => Mass(VolumeMassProperties.Compute(role.Parts(instance)), static mass => (mass.Volume, mass.Centroid)),
            _ => None,
        });

    private bool Centroid(Metric metric, T instance, out double size, out Point3d centroid) {
        Option<(double Size, Point3d Centroid)> measured = Measured(metric, instance);
        (size, centroid) = measured.IfNone((0d, Point3d.Origin));
        return measured.IsSome;
    }

    private static Option<(double Size, Point3d Centroid)> Mass<TMass>(TMass? mass, Func<TMass, (double Size, Point3d Centroid)> read) where TMass : class, IDisposable
        => Optional(mass).Map(held => {
            using TMass owned = held;
            return read(owned);
        });

    private static bool Answered<TValue>(Option<TValue> found, TValue absent, out TValue value) {
        value = found.IfNone(absent);
        return found.IsSome;
    }
}

internal sealed class DeclaredCurveAssistant<T>(Func<T, Curve> curve) : CurveAssistant<T> where T : notnull {
    public override Curve ConvertToRhinoCurve(T instance) => curve(instance);
}

internal sealed class DeclaredSurfaceAssistant<T>(Func<T, Brep> surface) : SurfaceAssistant<T> where T : notnull {
    private static ISurfaceAssistant Host => TypeAssistantServer.FindSurfaceAssistantByType(typeof(Brep));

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
