using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Tables;
using Rasm.RhinoCommon.Viewport.Pages;
using Rasm.Traversals;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;

namespace Rasm.RhinoCommon.Capture;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record SectionPens(Seq<(Guid Object, SectionStyle Style, double Width)> Held, Seq<Guid> Kept) {
    internal static IO<SectionPens> Of(RhinoDoc doc, RhinoPageView page)
        => (from details in IO.lift(() => Conversions.Rows(page.GetDetailViews()))
            from hatches in details.MapM(detail => Details.Hatches(doc, detail.Id))
            from planes in IO.lift(() => toSeq(details.Bind(detail => Details.Cutting(doc, detail)).DistinctBy(static plane => plane.Id)).Strict())
            let cut = hatches.Flatten().Filter(static hatch => hatch.Pattern.FillType is HatchPatternFillType.Lines)
                .Choose(static hatch => hatch.SectionPen.Map(pen => (hatch.Object, Pen: pen)))
            from styled in toSeq(cut.GroupBy(static row => row.Object, static row => row.Pen)).Strict()
                .MapM(rows => Styled(doc, rows.Key, toSeq(rows).Distinct().Strict(), planes).Map(pen => (Object: rows.Key, Pen: pen)))
            select new SectionPens(
                styled.Choose(static row => row.Pen.Map(pen => (row.Object, pen.Style, pen.Width))).Strict(),
                styled.Filter(static row => row.Pen.IsNone).Map(static row => row.Object).Strict())).OnMainThread;

    private static IO<Option<(SectionStyle Style, double Width)>> Styled(RhinoDoc doc, Guid id, Seq<PlotWeight> pens, Seq<ClippingPlaneObject> planes)
        => Scopes.Acquired(IO.lift(() => Optional(doc.Objects.FindId(id))
                .Filter(row => pens.Count is 1 && row is not InstanceObject && !row.IsReference
                    && (planes.Count is 1 || row.Attributes.SectionAttributesSource is not ObjectSectionAttributesSource.FromSectioner))
                .Bind(row => Optional(row.Attributes.ComputedSectionStyle(doc, planes[0].Attributes, computeColors: false, Guid.Empty)))))
            .Map(found => found.Map(style => (style, pens[0].ToHost())));
}
