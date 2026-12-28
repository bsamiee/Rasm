using System.Linq.Expressions;
using Rasm.Editing.Fields;
using Rasm.RhinoCommon.Display.Drawing;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Render.Content;
using Rasm.RhinoCommon.UI.StockDialogs;
using Rasm.RhinoCommon.UI.Styling;
using Rasm.Skia.Controls.Forms;
using Rasm.Skia.Controls.Images;
using Rhino;
using Rhino.Render;
using SkiaSharp;

namespace Rasm.RhinoCommon.UI.Pickers;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class ContentPicker {
    public static Field<TState, Picked<Guid>> Of<TState>(Expression<Func<TState, Picked<Guid>>> member, ContentBrowser browser) where TState : notnull
        => Picker.Of(member, (value, doc) => Chosen(browser with { Instance = value.Value.Map(static picked => picked.Value) | browser.Instance }, doc), static picked => picked.Name) with {
            Face = static (_, picked) => new Item<Picked<Guid>>(picked.Name).Styled(picture: Some<ItemPicture>(new ItemPicture.Live(picked.Value, size => Icon(picked.Value, size)))),
        };

    private static IO<Picked<Guid>> Chosen(ContentBrowser browser, RhinoDoc doc)
        => from picked in browser.Show(doc)
           from id in IO.lift(() => picked.Contents.Head.ToFin(Errors.Cancelled))
           let existing = Contents.Find<RenderContent>(doc, id)
           from content in picked.Choice switch {
               Utilities.ContentNewExistingResults.New => Contents.Add(doc, Contents.Create(doc, new ContentSource.Type(id))),
               Utilities.ContentNewExistingResults.Copy => existing.Bind(found => Contents.Add(doc, Contents.Create(doc, new ContentSource.Copy(found)))),
               Utilities.ContentNewExistingResults.Instance => existing.Bind(found => Contents.Add(doc, Contents.Create(doc, new ContentSource.Instance(found)))),
               Utilities.ContentNewExistingResults.Reference => existing,
               Utilities.ContentNewExistingResults.None => IO.fail<RenderContent>(Errors.Cancelled),
           }
           select new Picked<Guid>(content.Id, content.DisplayName);

    private static IO<SKImage> Icon(Guid id, SKSizeI size) => new DocumentSource.Modeless().Use(doc => Drawn(doc, id, size).OnMainThread);

    private static IO<SKImage> Drawn(RhinoDoc doc, Guid id, SKSizeI size)
        => (from content in IO.lift(() => Conversions.Required(RenderContent.FromId(doc, id), subject: id))
            from bitmap in use(IO.lift(() => Conversions.Present(
                content.DynamicIcon(new System.Drawing.Size(size.Width, size.Height), out System.Drawing.Bitmap drawn, DynamicIconUsage.General), drawn)
                .ToFin(Fault.Of(RhinoReason.Declined, id))))
            from picture in BitmapImages.Of(bitmap)
            select picture).Bracket();
}
