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

        public IO<UInt128> Key(RhinoDoc doc)
            => from members in IO.lift(() => Conversions.Rows(definition.GetObjects()).Map(member => Member(doc, member)).Strict())
               from archive in IO.lift(() => definition.IsLinkedType ? ContentHash.CreateFromFile(definition.SourceArchive).Sha1ContentHash : [])
               let metadata = DefinitionMetadata.Of(definition)
               select ContentKeys.Of("instance-definition", stream => stream
                   .Text(metadata.Name)
                   .Rows(metadata.Description.ToSeq(), static (row, text) => row.Text(text))
                   .Rows(metadata.Url.ToSeq(), static (row, text) => row.Text(text))
                   .Rows(metadata.UrlDescription.ToSeq(), static (row, text) => row.Text(text))
                   .Integer((int)definition.UpdateType)
                   .Integer((int)definition.LayerStyle)
                   .Integer(Convert.ToInt32(definition.SkipNestedLinkedDefinitions))
                   .Integer((int)definition.UnitSystem)
                   .Rows(members, static (row, member) => row.Integer(member.Shape).Text(member.Dress).Rows(member.References, static (held, text) => held.Text(text)))
                   .Bytes(archive));

        // --- [PREVIEW]

        public IO<Bitmap> Preview(RhinoDoc doc, Guid displayMode, DefinedViewportProjection projection, IsometricCamera camera, bool decorations, Size pixels)
            => (from id in IO.lift(() => definition.Id)
                from local in use(IO.lift(() => Conversions.Required(doc.InstanceDefinitions.FindId(id), subject: id)))
                from image in Products.Of(() => local.CreatePreviewBitmap(displayMode, projection, camera, decorations, pixels, applyDpiScaling: true))
                select image).Bracket().OnUiThread();
    }

    private static (uint Shape, string Dress, Seq<string> References) Member(RhinoDoc doc, RhinoObject member) {
        using ObjectAttributes dress = member.Attributes.Duplicate();
        Seq<string> references = [
            Conversions.Unset(Optional(doc.Layers.FindIndex(dress.LayerIndex)).Map(static row => row.FullPath)),
            Conversions.Unset(Optional(doc.Linetypes.FindIndex(dress.LinetypeIndex)).Map(static row => row.Name)),
            Conversions.Unset(Optional(doc.Materials.FindIndex(dress.MaterialIndex)).Map(static row => $"{row.Id}")),
        ];
        (dress.ObjectId, dress.LayerIndex, dress.LinetypeIndex, dress.MaterialIndex) = (Guid.Empty, 0, -1, -1);
        dress.RemoveFromAllGroups();
        return (member.Geometry.DataCRC(0u), dress.ToJSON(new SerializationOptions()), references);
    }
}
