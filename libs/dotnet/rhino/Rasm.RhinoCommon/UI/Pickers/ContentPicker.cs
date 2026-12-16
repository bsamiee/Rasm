using System.Linq.Expressions;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Render.Content;
using Rasm.RhinoCommon.UI.Styling;
using Rasm.UI;
using Rasm.UI.Editing.Properties;
using Rasm.UI.Interfaces;
using Rhino;
using Rhino.Render;
using SkiaSharp;

namespace Rasm.RhinoCommon.UI.Pickers;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record ContentPicker(Bound<Picked<Guid>> Value, ContentBrowser Browser) : View.Component {
    public override View Drawn(Context context) => Picker.Drawn(Value, static picked => picked.Name, Chosen);

    public static Field<TState, Picked<Guid>> Of<TState>(Expression<Func<TState, Picked<Guid>>> member, ContentBrowser browser) where TState : notnull
        => Row.Of(member) with {
            Control = new FieldForm<Picked<Guid>>.Drawn(bound => new ContentPicker(bound, browser)),
            Face = static (_, picked) => new Item<Picked<Guid>>(picked.Name) { Picture = Some<ItemPicture>(ItemPicture.Live.Of(picked.Value, size => Icon(picked.Value, size))) },
        };

    private IO<Picked<Guid>> Chosen(RhinoDoc doc)
        => from picked in (Browser with { Instance = Value.Value.Map(static picked => picked.Value) | Browser.Instance }).Show(doc)
           from id in IO.lift(() => picked.Contents.Head.ToFin(Errors.Cancelled))
           let existing = new ContentSource.Existing(id)
           from source in picked.Choice switch {
               Utilities.ContentNewExistingResults.New => IO.pure<ContentSource>(new ContentSource.Type(id)),
               Utilities.ContentNewExistingResults.Copy => Contents.Resolve(doc, Browser.Kinds, existing).Map(static ContentSource (found) => new ContentSource.Copy(found)),
               Utilities.ContentNewExistingResults.Instance => Contents.Resolve(doc, Browser.Kinds, existing).Map(static ContentSource (found) => new ContentSource.Instance(found)),
               Utilities.ContentNewExistingResults.Reference => IO.pure<ContentSource>(existing),
               Utilities.ContentNewExistingResults.None => IO.fail<ContentSource>(Errors.Cancelled),
               _ => IO.fail<ContentSource>(Fault.Of(RhinoReason.Unsupported, picked.Choice)),
           }
           from content in Contents.Resolve(doc, Browser.Kinds, source).OnMainThread
           select new Picked<Guid>(content.Id, content.DisplayName);

    private static IO<SKImage> Icon(Guid id, SKSizeI size)
        => new DocumentSource.Modeless().Use(doc => Drawn(doc, id, size).OnMainThread);

    private static IO<SKImage> Drawn(RhinoDoc doc, Guid id, SKSizeI size)
        => (from content in IO.lift(() => Conversions.Required(RenderContent.FromId(doc, id), subject: id))
            from bitmap in use(IO.lift(() => Conversions.Present(
                content.DynamicIcon(new System.Drawing.Size(size.Width, size.Height), out System.Drawing.Bitmap drawn, DynamicIconUsage.General), drawn)
                .ToFin(Fault.Of(RhinoReason.Declined, id))))
            from picture in IO.lift(() => Icons.Pixels(bitmap))
            select picture).Bracket();
}
