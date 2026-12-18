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

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Annotations {

    // --- [CREATION]

    public static IO<T> Create<T>(
        RhinoDoc doc, Func<DimensionStyle, T?> create, Option<ComponentRef<DimensionStyle>> style = default, Seq<Step<DimensionStyle>> overrides = default,
        [CallerMemberName] string member = "", [CallerLineNumber] int line = 0) where T : AnnotationBase
        => style.Map(address => DimensionStyles.Table.Find(doc, address)).IfNone(() => DimensionStyles.Table.Current(doc))
            .Bind(parent => Scopes.Transfer(Calls.Of(() => create(parent), member, line), made =>
                unless(overrides.IsEmpty, DimensionStyles.Override(doc, made, overrides)).As().Map(_ => made))).OnMainThread;

    public static IO<Guid> Add(
        RhinoDoc doc, AnnotationBase annotation, Option<Guid> viewport = default, Option<ObjectAttributes> attributes = default,
        Option<HistoryRecord> history = default, Option<RowOrigin> origin = default)
        => (from held in use(() => attributes.Match(Some: static source => source.Duplicate(), None: doc.CreateDefaultAttributes))
            from target in IO.lift(() => viewport.Traverse(id => Optional(RhinoViewport.FromId(id))
                .Filter(view => view.ParentView is RhinoPageView parent && parent.Document?.RuntimeSerialNumber == doc.RuntimeSerialNumber)
                .Map(static view => view.Id).ToFin(Fault.Of(RhinoReason.Missing, id))).As())
            from layer in iff(Native.Available, DimensionLayer(doc), IO.pure(Option<Guid>.None)).As()
            from row in layer.Traverse(id => Layers.Table.Find(doc, new ComponentRef<Layer>.ById(id))).As()
            from placed in IO.lift(() => {
                (held.Space, held.ViewportId) = target.Match(Some: static id => (ActiveSpace.PageSpace, id), None: static () => (ActiveSpace.ModelSpace, Guid.Empty));
                row.Iter(found => held.LayerIndex = found.Index);
            })
            from ids in ObjectEdits.Add(doc, [new GeometryPair(annotation, Some(held))], history, origin)
            from id in IO.lift(Conversions.Required(ids.Head))
            select id).Bracket().OnMainThread;

    public static IO<Guid> Measured(
        RhinoDoc doc, DetailViewObject detail, Line span, Point3d through, Option<ComponentRef<DimensionStyle>> style = default, Seq<Step<DimensionStyle>> overrides = default)
        => (from local in IO.lift(() => Fault.Unless(detail.Document?.RuntimeSerialNumber == doc.RuntimeSerialNumber, RhinoReason.Missing, detail.Id))
            let ratio = detail.DetailGeometry.PageToModelRatio
            from parallel in IO.lift(Fault.Unless(ratio is > 0d and < double.PositiveInfinity, RhinoReason.Unsupported, detail.Id))
            let page = (Xform: detail.WorldToPageTransform, Scale: LengthUnit.Scale(doc.PageUnits, doc.ModelUnits) / ratio)
            let points = (Start: page.Xform * span.From, End: page.Xform * span.To, Line: page.Xform * through)
            from valid in IO.lift(Fault.Unless(points.Start.IsValid && points.End.IsValid && points.Line.IsValid && points.Start != points.End, RhinoReason.Invalid, span))
            from dimension in use(Create(doc, parent => LinearDimension.Create(
                AnnotationType.Rotated, parent, Plane.WorldXY, Vector3d.XAxis, points.Start, points.End, points.Line,
                Math.Atan2(points.End.Y - points.Start.Y, points.End.X - points.Start.X)), style, overrides))
            from measured in IO.lift(() => { (dimension.DetailMeasured, dimension.DistanceScale) = (detail.Id, page.Scale); })
            from id in Add(doc, dimension, Some(detail.Attributes.ViewportId))
            select id).Bracket().OnMainThread;

    // --- [EDITS]

    public static IO<Unit> SaveOverrides(RhinoDoc doc, ObjectTarget annotations)
        => ObjectEdits.Edit<AnnotationBase>(doc, annotations, _ => [Step.Write<AnnotationBase>(copy => DimensionStyles.Saved(doc, copy))]).Map(static _ => unit);

    // --- [LAYERS]

    public static unsafe IO<Option<Guid>> DimensionLayer(RhinoDoc doc)
        => IO.lift(() => Native.Value<Guid>(doc.RuntimeSerialNumber, layer => DocumentNative.rhino_dimension_layer_read(doc.RuntimeSerialNumber, layer)))
            .Map(Conversions.Present).OnMainThread;

    public static IO<Unit> DimensionLayer(RhinoDoc doc, Option<Guid> layer)
        => IO.lift(() => Native.Value<byte>(doc.RuntimeSerialNumber, _ => DocumentNative.rhino_dimension_layer_set(doc.RuntimeSerialNumber, Conversions.Unset(layer))))
            .Map(static _ => unit).OnMainThread;

    // --- [TEXT]

    public static IO<string> Text(RhinoDoc doc, DimensionObject owner)
        => (from geometry in IO.lift(() => Conversions.Required(owner.AnnotationGeometry, subject: owner.Id))
            from style in DimensionStyles.Effective(doc, geometry, None)
            let units = owner.Attributes.Space is ActiveSpace.PageSpace ? doc.PageUnits : doc.ModelUnits
            from text in IO.lift(Fin<string> () => geometry switch {
                LinearDimension linear => linear.GetDistanceDisplayText(units, style),
                AngularDimension angular => angular.GetAngleDisplayText(style),
                RadialDimension radial => radial.GetDistanceDisplayText(units, style),
                OrdinateDimension ordinate => ordinate.GetDistanceDisplayText(units, style),
                var other => Fault.Of(RhinoReason.Unsupported, other.AnnotationType),
            })
            select text).Bracket().OnMainThread;

    public static IO<Transform> TextTransform(AnnotationBase annotation, DimensionStyle style, double scale, Option<RhinoViewport> viewport)
        => (from info in viewport.Traverse(static view => use(() => new ViewportInfo(view))).As()
            from xform in IO.lift(Fin<Transform> () => annotation switch {
                Dimension dimension => Conversions.Required(info).Map(view => dimension.GetTextTransform(view, style, scale, style.DrawForward)),
                TextEntity text => info.Match(Some: view => text.GetTextTransform(view, scale, style), None: () => text.GetTextTransform(scale, style)),
                var other => Fault.Of(RhinoReason.Unsupported, other.AnnotationType),
            })
            from valid in IO.lift(Fault.Unless(xform.IsValid && !xform.IsZero, RhinoReason.Declined, annotation.AnnotationType))
            select xform).Bracket().OnMainThread;

    public static IO<Seq<Seq<T>>> Outlines<T>(RhinoDoc doc, TextEntity text, Option<Transform> placement, Func<TextEntity, DimensionStyle, IO<Seq<Seq<T>>>> create) where T : GeometryBase
        => (from copy in use(Calls.Copied(text))
            from transformed in placement.Traverse(xform =>
                from placing in DimensionStyles.Effective(doc, copy, None)
                from moved in Calls.Accepted(() => copy.Transform(xform, placing))
                from released in release(placing)
                select released).As()
            from style in DimensionStyles.Effective(doc, copy, None)
            from backward in IO.lift(() => { style.DrawForward = false; })
            from created in create(copy, style)
            select created).Bracket().OnMainThread;

    extension(AnnotationBase annotation) {
        public (string PlainText, Seq<(int Run, int Start, int Length)> Runs) Runs {
            get {
                int[] map = [];
                string plainText = annotation.GetPlainTextWithRunMap(ref map);
                return (plainText, toSeq(Enumerable.Range(0, map.Length / 3)).Map(index => (Run: map[3 * index], Start: map[3 * index + 1], Length: map[3 * index + 2])).Strict());
            }
        }
    }

    // --- [DISPLAY]

    public static IO<(Seq<Line> Lines, Seq<Arc> Arcs, Seq<Point3d> Text)> Display(Dimension dimension, DimensionStyle style, double scale)
        => IO.lift(Fin<(Seq<Line> Lines, Seq<Arc> Arcs, Seq<Point3d> Text)> () => {
            static (Seq<Line> Lines, Seq<Arc> Arcs, Seq<Point3d> Text) Drawing(IEnumerable<Line> lines, Point3d[] corners, IEnumerable<Arc> arcs)
                => (toSeq(lines).Filter(static line => line.IsValid).Strict(), toSeq(arcs).Filter(static arc => arc.IsValid).Strict(), toSeq(corners));

            return dimension switch {
                LinearDimension linear when linear.GetTextRectangle(out Point3d[] text) && linear.GetDisplayLines(style, scale, out IEnumerable<Line> lines) => Drawing(lines, text, []),
                RadialDimension radial when radial.GetTextRectangle(out Point3d[] text) && radial.GetDisplayLines(style, scale, out IEnumerable<Line> lines) => Drawing(lines, text, []),
                OrdinateDimension ordinate when ordinate.GetTextRectangle(out Point3d[] text) && ordinate.GetDisplayLines(style, scale, out IEnumerable<Line> lines) => Drawing(lines, text, []),
                Centermark mark when mark.GetDisplayLines(style, scale, out IEnumerable<Line> lines) => Drawing(lines, [], []),
                AngularDimension angular when angular.GetTextRectangle(out Point3d[] text)
                    && angular.Get3dPoints(out _, out Point3d first, out Point3d second, out Point3d start, out Point3d end, out Point3d through, out _)
                    => Drawing([new Line(first, start), new Line(second, end)], text, [new Arc(start, through, end)]),
                LinearDimension or RadialDimension or OrdinateDimension or Centermark or AngularDimension => Fault.Of(RhinoReason.Declined, dimension.AnnotationType),
                _ => Fault.Of(RhinoReason.Unsupported, dimension.AnnotationType),
            };
        });
}
