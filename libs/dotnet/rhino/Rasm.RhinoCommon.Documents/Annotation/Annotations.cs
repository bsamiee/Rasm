using System.Collections.Generic;
using System.Runtime.CompilerServices;
using Rasm.RhinoCommon.Documents.Annotation.Styles;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Documents.Tables;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;

namespace Rasm.RhinoCommon.Documents.Annotation;

// --- [MODELS] --------------------------------------------------------------------------

[TypeShape(InferClosedTypePolymorphism = true)]
public closed record AnnotationSpace {
    public sealed record Model : AnnotationSpace;

    public sealed record Page(Guid Viewport) : AnnotationSpace;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Annotations {

    // --- [CREATION]

    public static IO<T> Create<T>(
        RhinoDoc doc, Func<DimensionStyle, T?> create, Option<ComponentRef<DimensionStyle>> style = default, Seq<Step<DimensionStyle>> overrides = default,
        [CallerMemberName] string member = "", [CallerLineNumber] int line = 0) where T : AnnotationBase
        => style.Map(address => DimensionStyles.Table.Find(doc, address)).IfNone(() => DimensionStyles.Table.Current(doc)).Bind(parent => Products.Transfer(() => create(parent), made =>
            Products.Of(() => made, member, line).Bind(valid => unless(overrides.IsEmpty, DimensionStyles.Override(doc, valid, overrides)).As().Map(_ => valid)), member, line));

    public static IO<Guid> Add(RhinoDoc doc, AnnotationBase annotation, Option<AnnotationSpace> space = default)
        => (from held in use(doc.CreateDefaultAttributes)
            let placement = space.IfNone(new AnnotationSpace.Model()) switch {
                AnnotationSpace.Model => (Space: ActiveSpace.ModelSpace, Viewport: Guid.Empty),
                AnnotationSpace.Page { Viewport: var viewport } => (Space: ActiveSpace.PageSpace, Viewport: viewport),
            }
            from placed in IO.lift(() => { (held.Space, held.ViewportId) = placement; })
            from layer in iff(Native.Available, DimensionLayer(doc), IO.pure(Option<Guid>.None)).As()
            from layered in IO.lift(() => layer.Bind(dimension => Optional(doc.Layers.FindId(dimension))).Iter(row => held.LayerIndex = row.Index))
            from id in IO.lift(() => Conversions.Required(Conversions.Present(doc.Objects.Add(annotation, held))))
            select id).Bracket();

    public static IO<Guid> Measured(
        RhinoDoc doc, DetailViewObject detail, Line span, Point3d through, Option<ComponentRef<DimensionStyle>> style = default, Seq<Step<DimensionStyle>> overrides = default)
        => (from page in IO.lift(() => (Xform: detail.WorldToPageTransform, Scale: LengthUnit.Scale(doc.PageUnits, doc.ModelUnits) / detail.DetailGeometry.PageToModelRatio))
            let points = (Start: page.Xform * span.From, End: page.Xform * span.To, Line: page.Xform * through)
            from dimension in use(Create(doc, parent => LinearDimension.Create(
                AnnotationType.Rotated, parent, Plane.WorldXY, Vector3d.XAxis, points.Start, points.End, points.Line, Math.Atan2(points.End.Y - points.Start.Y, points.End.X - points.Start.X)), style, overrides))
            from measured in IO.lift(() => { (dimension.DetailMeasured, dimension.DistanceScale) = (detail.Id, page.Scale); })
            from id in Add(doc, dimension, Some<AnnotationSpace>(new AnnotationSpace.Page(detail.Attributes.ViewportId)))
            select id).Bracket();

    // --- [EDITS]

    public static IO<Unit> SaveOverrides(RhinoDoc doc, ObjectTarget annotations)
        => ObjectEdits.Edit<AnnotationBase>(doc, annotations, _ => [Step.Write<AnnotationBase>(copy => DimensionStyles.Saved(doc, copy))]).Map(static _ => unit);

    // --- [LAYERS]

    public static unsafe IO<Option<Guid>> DimensionLayer(RhinoDoc doc)
        => IO.lift(() => Native.Value<Guid>(doc.RuntimeSerialNumber, layer => DocumentNative.rasm_rhino_dimension_layer_read(doc.RuntimeSerialNumber, layer)))
            .Map(Conversions.Present).OnMainThread;

    public static IO<Unit> DimensionLayer(RhinoDoc doc, Option<Guid> layer)
        => IO.lift(() => Native.Value<byte>(doc.RuntimeSerialNumber, _ => DocumentNative.rasm_rhino_dimension_layer_set(doc.RuntimeSerialNumber, Conversions.Unset(layer))))
            .Map(static _ => unit).OnMainThread;
}

public static class AnnotationText {

    // --- [TEXT]

    public static IO<string> Text(RhinoDoc doc, DimensionObject owner)
        => (from style in DimensionStyles.Effective(doc, owner.AnnotationGeometry, None)
            let units = owner.Attributes.Space is ActiveSpace.PageSpace ? doc.PageUnits : doc.ModelUnits
            from text in IO.lift(Fin<string> () => owner.AnnotationGeometry switch {
                LinearDimension linear => linear.GetDistanceDisplayText(units, style),
                AngularDimension angular => angular.GetAngleDisplayText(style),
                RadialDimension radial => radial.GetDistanceDisplayText(units, style),
                OrdinateDimension ordinate => ordinate.GetDistanceDisplayText(units, style),
                var other => Fault.Of(RhinoReason.Unsupported, other.AnnotationType),
            })
            select text).Bracket();

    public static IO<Transform> TextTransform(AnnotationBase annotation, DimensionStyle style, double scale, Option<RhinoViewport> viewport)
        => viewport.Traverse(static view => use(() => new ViewportInfo(view))).As().Bind(info => IO.lift(Fin<Transform> () => annotation switch {
            Dimension dimension => Conversions.Required(info).Map(view => dimension.GetTextTransform(view, style, scale, style.DrawForward)),
            TextEntity text => info.Match(Some: view => text.GetTextTransform(view, scale, style), None: () => text.GetTextTransform(scale, style)),
            var other => Fault.Of(RhinoReason.Unsupported, other.AnnotationType),
        })).Bracket();

    public static IO<Seq<Seq<T>>> Outlines<T>(RhinoDoc doc, TextEntity text, Option<Transform> placement, Func<TextEntity, DimensionStyle, IO<Seq<Seq<T>>>> create) where T : GeometryBase
        => (from copy in use(Products.Copied(text))
            from transformed in placement.Traverse(xform =>
                from placing in DimensionStyles.Effective(doc, copy, None)
                from moved in Products.Accepted(() => copy.Transform(xform, placing))
                from released in release(placing)
                select released).As()
            from style in DimensionStyles.Effective(doc, copy, None)
            from backward in IO.lift(() => { style.DrawForward = false; })
            from created in create(copy, style)
            select created).Bracket();

    extension(AnnotationBase annotation) {
        public (string PlainText, Seq<(int Run, int Start, int Length)> Runs) Runs {
            get {
                int[] map = [];
                string plainText = annotation.GetPlainTextWithRunMap(ref map);
                return (plainText, toSeq(map.Chunk(size: 3)).Map(static run => (Run: run[0], Start: run[1], Length: run[2])).Strict());
            }
        }
    }

    // --- [DISPLAY]

    public static IO<(Seq<Line> Lines, Seq<Arc> Arcs, Seq<Point3d> Text)> Display(Dimension dimension, DimensionStyle style, double scale)
        => IO.lift(Fin<(Seq<Line> Lines, Seq<Arc> Arcs, Seq<Point3d> Text)> () => dimension switch {
            LinearDimension linear => Shown(linear.GetTextRectangle(out Point3d[] corners), corners, linear.GetDisplayLines(style, scale, out IEnumerable<Line> lines), lines, []),
            RadialDimension radial => Shown(radial.GetTextRectangle(out Point3d[] corners), corners, radial.GetDisplayLines(style, scale, out IEnumerable<Line> lines), lines, []),
            OrdinateDimension ordinate => Shown(ordinate.GetTextRectangle(out Point3d[] corners), corners, ordinate.GetDisplayLines(style, scale, out IEnumerable<Line> lines), lines, []),
            Centermark mark => Shown(texted: true, [], mark.GetDisplayLines(style, scale, out IEnumerable<Line> lines), lines, []),
            AngularDimension angular => Shown(angular.GetTextRectangle(out Point3d[] corners), corners, angular.GetDisplayLines(style, scale, out Line[] lines, out Arc[] arcs), lines, arcs),
            var other => Fault.Of(RhinoReason.Unsupported, other.AnnotationType),
        });

    private static Fin<(Seq<Line> Lines, Seq<Arc> Arcs, Seq<Point3d> Text)> Shown(bool texted, Point3d[] corners, bool lined, IEnumerable<Line> lines, IEnumerable<Arc> arcs)
        => Fault.Unless(texted && lined, RhinoReason.Declined, (texted, lined))
            .Map(_ => (toSeq(lines).Filter(static line => line.IsValid).Strict(), toSeq(arcs).Filter(static arc => arc.IsValid).Strict(), toSeq(corners)));
}
