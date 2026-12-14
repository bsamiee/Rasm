using System.Drawing;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.DocObjects.Tables;
using Rhino.FileIO;

namespace Rasm.RhinoCommon.Blocks;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record DefinitionMetadata(string Name) {
    public Option<string> Description { get; init => field = value.Bind(Conversions.Present); }

    public Option<string> Url { get; init => field = value.Bind(Conversions.Present); }

    public Option<string> UrlDescription { get; init => field = value.Bind(Conversions.Present); }

    public static DefinitionMetadata Of(InstanceDefinitionGeometry definition)
        => new(definition.Name) { Description = Optional(definition.Description), Url = Optional(definition.Url), UrlDescription = Optional(definition.UrlDescription) };
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Definitions {

    // --- [STATE]

    private static readonly Ref<bool> s_watching = Ref(value: false);

    private static readonly Ref<HashMap<PreviewKey, Owned<(Size Pixels, Bitmap Image)>>> s_previews = Ref(HashMap<PreviewKey, Owned<(Size Pixels, Bitmap Image)>>());

    private sealed record PreviewKey(uint Document, int Definition, Guid Mode, DefinedViewportProjection Projection, IsometricCamera Camera, bool Decorations);

    // --- [FACTS]

    extension(InstanceDefinitionArchiveFileStatus status) {
        public bool Outdated => status is InstanceDefinitionArchiveFileStatus.LinkedFileIsNewer or InstanceDefinitionArchiveFileStatus.LinkedFileIsOlder or InstanceDefinitionArchiveFileStatus.LinkedFileIsDifferent;
    }

    extension(InstanceDefinition definition) {
        public bool Hidden => definition.Name.StartsWith('*');

        public bool ClippingDrawing => Conversions.Present(definition.GetUserString("SectionTools")).IsSome;

        public IO<UInt128> Key()
            => from members in IO.lift(() => Conversions.Rows(definition.GetObjects()).Map(static member => member.Geometry).Strict())
               from archive in IO.lift(() => definition.IsLinkedType ? ContentHash.CreateFromFile(definition.SourceArchive).Sha1ContentHash : [])
               let metadata = DefinitionMetadata.Of(definition)
               select ContentKeys.Of<InstanceDefinition>(stream => stream
                   .Text(metadata.Name)
                   .Rows(metadata.Description.ToSeq(), static (row, text) => row.Text(text))
                   .Rows(metadata.Url.ToSeq(), static (row, text) => row.Text(text))
                   .Rows(metadata.UrlDescription.ToSeq(), static (row, text) => row.Text(text))
                   .Integer((int)definition.UpdateType)
                   .Integer((int)definition.LayerStyle)
                   .Integer(Convert.ToInt32(definition.SkipNestedLinkedDefinitions))
                   .Integer((int)definition.UnitSystem)
                   .Integer(members.Fold(0u, static (remainder, member) => member.DataCRC(remainder)))
                   .Bytes(archive));

        // --- [PREVIEW]

        public IO<Bitmap> Preview(RhinoDoc doc, Guid displayMode, DefinedViewportProjection projection, IsometricCamera camera, bool decorations, Size pixels)
            => (from id in IO.lift(() => definition.Id)
                from local in use(IO.lift(() => Conversions.Required(doc.InstanceDefinitions.FindId(id), subject: id)))
                from watched in Watched
                let key = new PreviewKey(doc.RuntimeSerialNumber, local.Index, displayMode, projection, camera, decorations)
                from held in s_previews.Value.Find(key).Filter(owned => owned.Value.Pixels == pixels).Match(
                    Some: static owned => IO.pure(owned.Value),
                    None: () => Products.Replace(s_previews, key,
                        use(Products.Of(() => local.CreatePreviewBitmap(displayMode, projection, camera, decorations, pixels, applyDpiScaling: true))).Map(image => (Pixels: pixels, Image: image))).Scoped())
                from copy in Products.Of(() => held.Image.Clone() as Bitmap)
                select copy).Bracket().OnUiThread();
    }

    private static IO<Unit> Watched
        => s_watching.Exchange(static _ => true).Bind(static watching => unless(watching,
            (Products.Released(s_watching.Exchange(static _ => false).Bind(static _ => Evicted(static _ => true)))
             >> Subscriptions.Inline<DocumentEventArgs>(static h => RhinoDoc.CloseDocument += h, static h => RhinoDoc.CloseDocument -= h)
                 .Attach(static args => Evicted(key => key.Document == args.DocumentSerialNumber))
             >> Subscriptions.Inline<InstanceDefinitionTableEventArgs>(static h => RhinoDoc.InstanceDefinitionTableEvent += h, static h => RhinoDoc.InstanceDefinitionTableEvent -= h)
                 .Attach(static args => Evicted(key => key.Document == args.Document.RuntimeSerialNumber && key.Definition == args.InstanceDefinitionIndex)))
            .Scoped()).As());

    private static IO<Unit> Evicted(Func<PreviewKey, bool> stale)
        => IO.lift(() => toSeq(s_previews.Value.Keys).Filter(stale).Strict()).Bind(static keys => Products.Each(keys.Map(static key => Products.Clear(s_previews, key)))).Map(unit);
}
