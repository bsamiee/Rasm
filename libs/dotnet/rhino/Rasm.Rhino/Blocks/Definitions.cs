using System.Drawing;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.DocObjects.Tables;
using Rhino.FileIO;

namespace Rasm.Rhino.Blocks;

// --- [TYPES] ---------------------------------------------------------------------------

[SmartEnum<int>(SwitchMethods = SwitchMapMethodsGeneration.None, MapMethods = SwitchMapMethodsGeneration.None)]
public sealed partial class ReferenceScope {
    public static readonly ReferenceScope TopLevel = new(0);
    public static readonly ReferenceScope TopLevelAndNested = new(1);
    public static readonly ReferenceScope FromOtherDefinitions = new(2);
}

// --- [MODELS] --------------------------------------------------------------------------

public sealed record Hyperlink(string Address, Option<string> Tag) {
    public Option<string> Tag { get; } = Tag.Bind(Conversions.Present);
}

public sealed record DefinitionMetadata(string Name, Option<string> Description, Option<Hyperlink> Link) {
    public Option<string> Description { get; } = Description.Bind(Conversions.Present);

    public Option<Hyperlink> Link { get; } = Link.Filter(static link => link.Address.Length > 0);

    public static DefinitionMetadata Of(InstanceDefinitionGeometry definition) =>
        new(definition.Name, Optional(definition.Description), Optional(definition.Url).Map(address => new Hyperlink(address, Optional(definition.UrlDescription))));

    internal string Url => Conversions.Unset(Link.Map(static link => link.Address));

    internal string UrlTag => Conversions.Unset(Link.Bind(static link => link.Tag));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Definitions {

    // --- [STATE]

    private const string ClippingDrawingKey = "SectionTools";

    private static readonly Ref<bool> Watching = Ref(value: false);

    private static readonly Ref<HashMap<PreviewKey, Owned<Bitmap>>> Previews = Ref(HashMap<PreviewKey, Owned<Bitmap>>());

    private sealed record PreviewKey(uint Document, int Definition, Guid Mode, DefinedViewportProjection Projection, IsometricCamera Camera, bool Decorations, Size Pixels);

    // --- [FACTS]

    extension(InstanceDefinitionArchiveFileStatus status) {
        public bool Outdated => status is InstanceDefinitionArchiveFileStatus.LinkedFileIsNewer or InstanceDefinitionArchiveFileStatus.LinkedFileIsOlder or InstanceDefinitionArchiveFileStatus.LinkedFileIsDifferent;
    }

    extension(InstanceDefinition definition) {
        public bool Hidden => definition.Name.StartsWith('*');

        public bool ClippingDrawing => Conversions.Present(definition.GetUserString(ClippingDrawingKey)).IsSome;

        public (int TopLevel, int Nested) Usage {
            get {
                definition.UseCount(out int topLevel, out int nested);
                return (topLevel, nested);
            }
        }

        public Seq<InstanceObject> References(ReferenceScope scope) => Conversions.Rows(definition.GetReferences(scope.Key));

        public Option<int> Nesting(InstanceDefinition inner) =>
            definition.Index == inner.Index ? None : Some(definition.UsesDefinition(inner.Index)).Filter(static level => level > 0);

        public IO<UInt128> Key() =>
            from members in IO.lift(() => Conversions.Rows(definition.GetObjects()).Map(static member => member.Geometry).Strict())
            from archive in IO.lift(() => definition.IsLinkedType ? ContentHash.CreateFromFile(definition.SourceArchive).Sha1ContentHash : [])
            let metadata = DefinitionMetadata.Of(definition)
            select ContentKeys.Of<InstanceDefinition>(stream => stream
                .Text(metadata.Name)
                .Rows(metadata.Description.ToSeq(), static (row, text) => row.Text(text))
                .Rows(metadata.Link.ToSeq(), static (row, link) => row.Text(link.Address).Rows(link.Tag.ToSeq(), static (tag, text) => tag.Text(text)))
                .Integer((int)definition.UpdateType)
                .Integer((int)definition.LayerStyle)
                .Integer(Convert.ToInt32(definition.SkipNestedLinkedDefinitions))
                .Integer((int)definition.UnitSystem)
                .Integer(members.Fold(0u, static (remainder, member) => member.DataCRC(remainder)))
                .Bytes(archive));

        // --- [PREVIEW]

        public IO<Bitmap> Preview(RhinoDoc doc, Guid displayMode, DefinedViewportProjection projection, IsometricCamera camera, bool decorations, Size pixels) =>
            new PreviewKey(doc.RuntimeSerialNumber, definition.Index, displayMode, projection, camera, decorations, pixels) switch {
                var key =>
                    from watched in Watched
                    from cached in IO.lift(() => Previews.Value.Find(key))
                    from held in cached.Match(
                        Some: static owned => IO.pure(owned.Value),
                        None: () => Products.Replace(Previews, key, use(Products.Of(() => definition.CreatePreviewBitmap(displayMode, projection, camera, decorations, pixels, applyDpiScaling: true)))).Scoped())
                    from copy in Products.Of(() => held.Clone() as Bitmap)
                    select copy,
            };
    }

    private static IO<Unit> Watched =>
        Watching.Exchange(static _ => true).Bind(static watching => unless(watching,
            (Products.Released(Watching.Exchange(static _ => false).Bind(static _ => Evicted(static _ => true)))
             >> Subscriptions.Inline<DocumentEventArgs>(static h => RhinoDoc.CloseDocument += h, static h => RhinoDoc.CloseDocument -= h)
                 .Attach(static args => Evicted(key => key.Document == args.DocumentSerialNumber))
             >> Subscriptions.Inline<InstanceDefinitionTableEventArgs>(static h => RhinoDoc.InstanceDefinitionTableEvent += h, static h => RhinoDoc.InstanceDefinitionTableEvent -= h)
                 .Attach(static args => Evicted(key => key.Document == args.Document.RuntimeSerialNumber && key.Definition == args.InstanceDefinitionIndex)))
            .Scoped()).As());

    private static IO<Unit> Evicted(Func<PreviewKey, bool> stale) =>
        IO.lift(() => toSeq(Previews.Value.Keys).Filter(stale).Strict()).Bind(static keys => Products.Each(keys.Map(static key => Products.Clear(Previews, key)))).Map(unit);
}
