using System.Linq.Expressions;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.UI;
using Rasm.UI.Editing.Properties;
using Rasm.UI.Interfaces;
using Rhino;
using Rhino.Render;
using SkiaSharp;

namespace Rasm.RhinoCommon.UI.Pickers;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record ContentPicker(Bound<Picked<Guid>> Value, RenderContentKind Kinds) : View.Component {
    public Utilities.ContentNewExistingFlags Flags { get; init; }

    public override View Drawn(Context context) => Picked<Guid>.Drawn(Value, Chosen);

    public static Field<TState, Picked<Guid>> Of<TState>(Expression<Func<TState, Picked<Guid>>> member, RenderContentKind kinds) where TState : notnull
        => Row.Of(member) with {
            Control = new FieldForm<Picked<Guid>>.Drawn(bound => new ContentPicker(bound, kinds)),
            Face = static (_, picked) => new Item<Picked<Guid>>(picked.Name) { Picture = Some<ItemPicture>(new ItemPicture.Live(picked.Value, size => Icon(picked.Value, size))) },
        };

    private IO<Picked<Guid>> Chosen(RhinoDoc doc)
        => from chosen in IO.lift(() => Utilities.ShowContentNewExistingBrowser(
                   doc, Guid.Empty, Conversions.Unset(Value.Value.Map(static picked => picked.Value)), Kinds, Flags, "", [], [], out Guid[] ids) switch {
                       Utilities.ContentNewExistingResults.None => Errors.Cancelled,
                       Utilities.ContentNewExistingResults.New or Utilities.ContentNewExistingResults.Copy or Utilities.ContentNewExistingResults.Instance
                           or Utilities.ContentNewExistingResults.Reference => toSeq(ids).Head.ToFin(Errors.Cancelled),
                   })
           from content in Products.Of(() => RenderContent.FromId(doc, chosen))
           select new Picked<Guid>(chosen, content.DisplayName);

    private static IO<SKImage> Icon(Guid id, SKSizeI size)
        => new DocumentSource.Modeless().Use(doc =>
            (from content in Products.Of(() => RenderContent.FromId(doc, id))
             from bitmap in use(IO.lift(() => Conversions.Present(
                 content.DynamicIcon(new System.Drawing.Size(size.Width, size.Height), out System.Drawing.Bitmap drawn, DynamicIconUsage.General), drawn)
                 .ToFin(Fault.Of(RhinoReason.Declined, id))))
             from encoded in use(static () => new MemoryStream())
             from saved in IO.lift(() => bitmap.Save(encoded, System.Drawing.Imaging.ImageFormat.Png))
             select SKImage.FromEncodedData(encoded.ToArray())).Bracket());
}
