using System.Drawing;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;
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
                from image in Products.Of(() => local.CreatePreviewBitmap(displayMode, projection, camera, decorations, pixels, applyDpiScaling: true))
                select image).Bracket().OnUiThread();
    }
}
