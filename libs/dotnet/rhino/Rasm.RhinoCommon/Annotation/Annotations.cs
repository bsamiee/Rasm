using System.Runtime.CompilerServices;
using System.Runtime.Versioning;
using Rasm.RhinoCommon.Annotation.Styles;
using Rasm.RhinoCommon.Document.Files;
using Rasm.RhinoCommon.Document.Tables;
using Rasm.RhinoCommon.Objects;
using Rasm.RhinoCommon.Persistence;
using Rhino;
using Rhino.DocObjects;

namespace Rasm.RhinoCommon.Annotation;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Annotations {

    // --- [CREATION]

    public static IO<T> Create<T>(
        RhinoDoc doc, Option<ComponentRef<DimensionStyle>> style, Seq<Step<DimensionStyle>> overrides, Func<DimensionStyle, T?> create, [CallerMemberName] string member = "", [CallerLineNumber] int line = 0)
        where T : AnnotationBase
        => from parent in style.Match(Some: address => Rows.Find(doc.DimStyles, address), None: () => IO.lift(() => doc.DimStyles.Current))
           from annotation in Products.Transfer(() => create(parent), made =>
               Products.Of(() => made, member, line).Bind(valid => unless(overrides.IsEmpty, DimensionStyles.Override(doc, valid, overrides)).As().Map(_ => valid)), member, line)
           select annotation;

    [SupportedOSPlatform("macos")]
    public static unsafe Preference<Option<Guid>> DimensionLayer(RhinoDoc doc)
        => Preference.Of(
            Native.Call<Guid>(doc.RuntimeSerialNumber, (_, layer) => NativeMethods.rasm_rhino_document_dimension_layer_read(doc.RuntimeSerialNumber, layer)).Map(Conversions.Present),
            layer => Native.Call<Unit>(doc.RuntimeSerialNumber, (_, _) => NativeMethods.rasm_rhino_document_dimension_layer_set(doc.RuntimeSerialNumber, Conversions.Unset(layer))),
            Some(Documents.PropertiesChanged.Documents().In(doc.RuntimeSerialNumber).Signal));

    public static IO<Guid> Add(RhinoDoc doc, AnnotationBase annotation, Option<Guid> page)
        => (from held in use(doc.CreateDefaultAttributes)
            from placed in IO.lift(() => { (held.Space, held.ViewportId) = (page.IsSome ? ActiveSpace.PageSpace : ActiveSpace.ModelSpace, page.IfNone(Guid.Empty)); })
            from layer in Native.Available ? DimensionLayer(doc).Read : IO.pure(Option<Guid>.None)
            from layered in IO.lift(() => layer.Bind(dimension => Optional(doc.Layers.FindId(dimension))).Iter(row => held.LayerIndex = row.Index))
            from id in IO.lift(() => Conversions.Required(Conversions.Present(doc.Objects.Add(annotation, held))))
            select id).Bracket();

    public static IO<Guid> Measured(
        RhinoDoc doc, DetailViewObject detail, Line span, Point3d through, Option<ComponentRef<DimensionStyle>> style, Seq<Step<DimensionStyle>> overrides)
        => (from page in IO.lift(() => (Xform: detail.WorldToPageTransform, Scale: LengthUnit.Scale(doc.PageUnits, doc.ModelUnits) / detail.DetailGeometry.PageToModelRatio))
            let points = (Start: page.Xform * span.From, End: page.Xform * span.To, Line: page.Xform * through)
            from dimension in use(Create(doc, style, overrides, parent => LinearDimension.Create(
                AnnotationType.Rotated, parent, Plane.WorldXY, Vector3d.XAxis, points.Start, points.End, points.Line, Math.Atan2(points.End.Y - points.Start.Y, points.End.X - points.Start.X))))
            from measured in IO.lift(() => { (dimension.DetailMeasured, dimension.DistanceScale) = (detail.Id, page.Scale); })
            from id in Add(doc, dimension, Some(detail.Attributes.ViewportId))
            select id).Bracket();

    // --- [EDITS]

    public static IO<Unit> SaveOverrides(RhinoDoc doc, Guid id)
        => RhinoObjects.Edit<AnnotationBase>(doc, id, ObjectModes.Respected, [Step.Write<AnnotationBase>(copy => DimensionStyles.Saved(doc, copy))]);
}
