using System.Collections.Specialized;
using System.Globalization;
using System.Text.Json;
using System.Text.Json.Nodes;
using Grasshopper2.Parameters.Special;
using LanguageExt.ClassInstances;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Attachments;
using Rasm.RhinoCommon.Documents.Blocks;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Documents.Tables;
using Rasm.RhinoCommon.Render.Content;
using Rasm.RhinoCommon.Render.Materials;
using Rasm.Storage.Digests;
using Rasm.Traversals;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.FileIO;
using Rhino.Render;
using Rhino.Render.Fields;

namespace Rasm.Grasshopper.Solutions;

// --- [TYPES] ---------------------------------------------------------------------------

internal enum BakeFate { Kept, Written, LeftAlone, Detached }

internal sealed record BakePiece(ModelPart Part, GeometryBase Geometry, ObjectAttributes Attributes, Guid Shape, Guid Dress, ObjectMode Mode) {
    public Seq<(ComponentIndex Face, RenderMaterial Material)> Faces { get; init; }
    public Seq<MaterialPlacement> Layouts { get; init; }
    public Guid Sheet { get; init; }
}

internal sealed record MaterialLook(PartMaterial Material, Option<int> Channel, Seq<MaterialUse> Uses);

internal sealed record BakeRecord {
    internal sealed record Resource(string Name, Guid Id, Guid Wanted, Guid Stored);

    private static readonly KeyName s_section = (KeyName)nameof(Bake);

    public Option<Guid> Layer { get; init; }
    public Option<Guid> Group { get; init; }
    public Seq<Resource> Materials { get; init; }
    public Seq<Resource> Blocks { get; init; }

    internal static bool Named(Resource row, string name) => string.Equals(row.Name, name, StringComparison.OrdinalIgnoreCase);

    internal static IO<BakeRecord> Read(BakeTarget target, Option<Guid> source)
        => source.Map(id => target.Text(id.ToString(), s_section).Bind(static found => IO.lift(() => found.Traverse(static text =>
                DictionaryCodec.Decoded(nameof(BakeRecord), () => JsonSerializer.Deserialize(text, DictionaryCodec.Info<BakeRecord>()))).As()))
            .Map(static found => found.IfNone(static () => new BakeRecord()))).IfNone(static () => IO.pure(new BakeRecord()));

    internal IO<Unit> Write(BakeTarget target, Option<Guid> source, BakeRecord prior, EditTransaction staging)
        => source.Filter(_ => this != prior).Traverse(id =>
            target.WriteText(id.ToString(), s_section, JsonSerializer.Serialize(this, DictionaryCodec.Info<BakeRecord>()), staging)).As().Map(static _ => unit);
}

internal sealed record BakeResources(BakeTarget Target, StashOverwriteMode Edited, BakeRecord Prior, EditTransaction Staging) {
    private HashMap<MaterialUse, int> Channels { get; init; }
    private HashMap<MaterialUse, (RenderMaterial Content, int Index)> Materials { get; init; }
    private HashMap<EqStringOrdinalIgnoreCase, string, Guid> Blocks { get; init; }

    public BakeRecord Record { get; init; } = Prior with { Materials = [], Blocks = [] };

    // --- [PIECES]

    internal IO<BakeResources> With(Seq<ModelPart> parts, int layer) {
        Seq<PartBlock> blocks = PartBlock.Within(parts);
        Seq<ModelPart> worn = (parts + blocks.Bind(static block => block.Members)).Strict();
        BakeResources laid = this with { Channels = ModelPart.Channels(worn) };
        Seq<MaterialLook> looks = laid.Looks(worn);
        return blocks.IsEmpty && looks.IsEmpty ? IO.pure(laid) : Target switch {
            RhinoDoc document =>
                from named in IO.lift(Conversions.Unique(looks, static look => look.Material.Name, StringComparer.OrdinalIgnoreCase))
                from dressed in named.FoldM(laid, (state, look) => state.Dressed(document, look))
                from inherited in Scopes.Acquired(Calls.Of(document.CreateDefaultAttributes))
                from parented in IO.lift(() => {
                    inherited.LayerIndex = layer;
                    inherited.ColorSource = ObjectColorSource.ColorFromParent;
                    inherited.LinetypeSource = ObjectLinetypeSource.LinetypeFromParent;
                    inherited.MaterialSource = ObjectMaterialSource.MaterialFromParent;
                    inherited.PlotColorSource = ObjectPlotColorSource.PlotColorFromParent;
                    inherited.PlotWeightSource = ObjectPlotWeightSource.PlotWeightFromParent;
                })
                from defined in blocks.GroupBy(static block => block.Metadata.Name, StringComparer.OrdinalIgnoreCase)
                    .FoldM(dressed, (state, variants) => state.Defined(document, variants.Key, toSeq(variants).Strict(), inherited))
                select defined,
            File3dm => IO.fail<BakeResources>(Fault.Of(RhinoReason.Unsupported, (typeof(File3dm), Materials: looks.Map(static look => look.Material.Name),
                Blocks: blocks.Map(static block => block.Metadata.Name)))),
        };
    }

    internal IO<BakePiece> Staged(ModelPart part, ObjectAttributes initial)
        => from stands in IO.lift(Fault.Unless(part.Sheet.IsNone || part.Shape is not (BlockPlacement or InstanceReferenceGeometry), RhinoReason.Unsupported,
               (typeof(InstanceReferenceGeometry), nameof(ModelPart.Placement))))
           from copy in Scopes.Acquired(Calls.Of(initial.Duplicate))
           from layered in part.Layer.Bind(Conversions.Present).Traverse(path => Target.LayerNamed(path, Staging)).As().Map(found => found.Iter(index => copy.LayerIndex = index))
           from worn in IO.lift(() => part.Material.Traverse(material => Worn(part, material)).As().Map(found =>
               found.Iter(held => (copy.MaterialSource, copy.MaterialIndex) = (ObjectMaterialSource.MaterialFromObject, held.Index))))
           from attributes in Scopes.Retained(copy, EditStage.InPlace<ObjectAttributes>().Apply(copy, part.Attributes))
           from geometry in part.Shape switch {
               GeometryBase shape => IO.pure(shape),
               BlockPlacement { Block: var block, Motion: var motion } => IO.lift(() => Blocks.Find(block.Named(part.Material)).ToFin(Fault.Of(RhinoReason.Missing, block.Metadata.Name)))
                   .Bind(id => Scopes.Acquired(Calls.Of(() => new InstanceReferenceGeometry(id, motion)))).Map(static GeometryBase (placed) => placed),
           }
           from faces in IO.lift(() => part.Faces.Traverse(face => Worn(part, face.Material).Map(held => (face.Face, Material: held.Content))).As())
           let layouts = Layouts(part)
           let dress = BakedContent.Of(Target.Manifest, attributes)
           let shape = ContentKeys.Of(nameof(BakePiece.Shape), hash => hash.Id(BakedContent.Of(geometry))
               .Rows(faces, static (held, face) => held.Integer((int)face.Face.ComponentIndexType).Integer(face.Face.Index).Id(face.Material.Id))
               .Rows(layouts, static (held, at) => held.Id(BakedContent.Of(at)))).Id
           select new BakePiece(part, geometry, attributes, shape,
               ContentKeys.Of(nameof(BakePiece.Dress), hash => hash.Id(dress).Integer((int)attributes.Mode)).Id, attributes.Mode) { Faces = faces, Layouts = layouts };

    private Fin<(RenderMaterial Content, int Index)> Worn(ModelPart part, PartMaterial material)
        => Materials.Find(Use(part, material)).ToFin(Fault.Of(RhinoReason.Missing, material.Name));

    internal IO<Unit> Painted(Seq<(Guid Owner, BakePiece Piece)> rows)
        => Target switch {
            RhinoDoc document => rows.Bind(static row => row.Piece.Faces.Map(face => (face.Material, Surface: new SurfaceTarget(row.Owner, face.Face)))).GroupBy(static row => row.Material.Id)
                .IterM(worn => new MaterialTarget.Surfaces(toSeq(worn).Map(static row => row.Surface).Strict()).Assign(document, worn.First().Material).Map(static _ => unit)),
            File3dm => unitIO,
        };

    // --- [LAYOUT]

    private MaterialUse Use(ModelPart part, PartMaterial material) {
        MaterialUse use = part.Use(material);
        return use with { Channel = use.Channel.Map(first => first + Channels.Find(use).IfNone(0)) };
    }

    private Seq<MaterialPlacement> Layouts(ModelPart part)
        => part.Sheet.ToSeq().Bind(sheet => part.Materials.Map(material => Use(part, material)) switch {
            [] => Seq(sheet.At with { Channel = Some(ModelPart.Channel(sheet.At)) }),
            var uses => toSeq(uses.DistinctBy(static use => use.Channel)).Map(use => sheet.At with { Width = use.Width, Channel = use.Channel }),
        }).Strict();

    internal static Seq<BakeEntry> Sheeted(Seq<BakeEntry> entries) {
        HashMap<(Option<string> Body, MaterialPlacement At), Guid> sheets = toHashMap(toSeq(entries
            .Choose(static entry => entry.Piece.Part.Sheet.Filter(static sheet => sheet.At.JoinsShapes).Map(sheet => (Sheet: sheet, entry.Piece.Shape))).GroupBy(static row => row.Sheet))
            .Map(static sheet => (sheet.Key, ContentKeys.Of(nameof(BakePiece.Sheet), hash => hash.Rows(toSeq(sheet.Select(static row => row.Shape).Order()).Strict(),
                static (held, shape) => held.Id(shape))).Id)));
        return entries.Map(entry => entry.Piece.Part.Sheet.Bind(sheets.Find).Map(id => entry with { Piece = entry.Piece with { Sheet = id } }).IfNone(entry)).Strict();
    }

    internal IO<Unit> Laid(Seq<(BakePiece Piece, Option<Guid> Owner)> rows)
        => rows.Choose(static row => row.Piece.Part.Sheet.Map(sheet => (row.Piece, row.Owner, Sheet: sheet))).GroupBy(static row => row.Sheet)
            .IterM(sheet => toSeq(sheet).Filter(static row => row.Owner.IsSome).Bind(static row => row.Piece.Layouts).Distinct().Strict()
                .IterM(at => Laid(at, toSeq(sheet).Map(row => (row.Piece.Geometry, Owner: row.Owner.Filter(_ => row.Piece.Layouts.Exists(held => held == at))))
                    .Filter(row => at.JoinsShapes || row.Owner.IsSome).Strict())));

    private IO<Unit> Laid(MaterialPlacement at, Seq<(GeometryBase Shape, Option<Guid> Owner)> shapes)
        => Target switch {
            RhinoDoc document => (
                from laid in at.Laid(document, None, ModelPart.Channel(at), shapes.Map(static row => (row.Shape, Transform.Identity)).Strict())
                from assigned in shapes.Zip(laid, static (row, placed) => row.Owner.Map(owner => (Owner: owner, Placed: placed))).Somes().Strict()
                    .IterM(row => Calls.Of(() => document.Objects.FindId(row.Owner)).Bind(row.Placed.Assign))
                select unit).Bracket(),
            File3dm => IO.fail<Unit>(Fault.Of(RhinoReason.Unsupported, (typeof(File3dm), at.Shape))),
        };

    // --- [MATERIALS]

    private Seq<MaterialLook> Looks(Seq<ModelPart> parts) {
        ILookup<string, MaterialUse> uses = parts.Filter(static part => part.Shape is not BlockPlacement { Block.Inherits: false })
            .Bind(part => part.Materials.Map(material => Use(part, material))).Distinct().ToLookup(static use => use.Material, StringComparer.Ordinal);
        return parts.Bind(static part => part.Materials).Distinct().Bind(material => {
            MaterialUse plain = new(material.Name);
            return toSeq(uses[material.Name].DefaultIfEmpty(plain).OrderBy(static use => use.Channel.IfNone(-1))
                    .GroupBy(use => use.Channel.Map(channel => material.Appearance.Mapped(channel, use.Width)).IfNone(material.Appearance)))
                .Map((look, index) => new MaterialLook(new PartMaterial(index is 0 ? material.Name : $"{material.Name} ({index + 1})", look.Key),
                    look.Key == material.Appearance ? None : look.First().Channel, index is 0 ? toSeq(look).Add(plain) : toSeq(look)));
        }).Strict();
    }

    private IO<BakeResources> Dressed(RhinoDoc doc, MaterialLook look) {
        PartMaterial wanted = look.Material;
        Guid asked = ContentKeys.Of(nameof(MaterialLook.Channel), hash => hash.Rows(look.Channel.ToSeq(), static (held, channel) => held.Integer(channel))).Id;
        return wanted.Appearance is StoredMaterial { Content: var stored } && stored.DocumentOwner?.RuntimeSerialNumber == doc.RuntimeSerialNumber
            ? Indexed(stored, None)
            : from held in IO.lift(() => Prior.Materials.Find(row => BakeRecord.Named(row, wanted.Name)).Bind(row => Optional(doc.RenderMaterials.Find(row.Id))
                  .Map(live => (Row: row, Live: live, Fate: Fate(Edited, edited: BakedContent.Of(live) != row.Stored, same: false) switch {
                      BakeFate.LeftAlone when row.Wanted != asked => BakeFate.Detached,
                      var fate => fate,
                  }))))
              from content in held.Match(
                  Some: found => found.Fate switch {
                      BakeFate.Kept or BakeFate.LeftAlone => IO.pure(found.Live),
                      BakeFate.Written => Brought(found.Live) >> IO.lift(() => Conversions.Required(doc.RenderMaterials.Find(found.Row.Id), subject: wanted.Name)),
                      BakeFate.Detached => Made(),
                  },
                  None: Made)
              from indexed in Indexed(content, held.Filter(static found => found.Fate is BakeFate.LeftAlone).Map(static found => found.Row)
                  || Some(new BakeRecord.Resource(wanted.Name, content.Id, asked, BakedContent.Of(content))))
              select indexed;

        IO<RenderMaterial> Made() => Contents.Add(doc, wanted.Appearance.Create(doc, Some(wanted.Name)));

        IO<Unit> Brought(RenderMaterial live) => wanted.Appearance switch {
            StoredMaterial { Content: var source } when BakedContent.Of(source) == BakedContent.Of(live) => unitIO,
            StoredMaterial => Exchanged(live),
            var appearance => appearance.Write(live) | @catch(static error => error.Only(RhinoReason.Mismatched), _ => Exchanged(live)),
        };

        IO<Unit> Exchanged(RenderMaterial live)
            => Contents.Pending(wanted.Appearance.Create(doc, Some(wanted.Name))).Bind(made => Contents.Replace(live, new ContentReplacement.With(made))).Map(static _ => unit);

        IO<BakeResources> Indexed(RenderMaterial content, Option<BakeRecord.Resource> row)
            => use(doc.CreateDefaultAttributes).Bind(scratch => EditStage.InPlace<ObjectAttributes>().Apply(scratch, [AttributeSteps.Material(doc, content.Id)]))
                .Map(static scratch => scratch.MaterialIndex).Bracket().Map(index => this with {
                    Materials = look.Uses.Fold(Materials, (held, use) => held.AddOrUpdate(use, (content, index))),
                    Record = Record with { Materials = Record.Materials + row.ToSeq() },
                });
    }

    // --- [BLOCKS]

    private IO<BakeResources> Defined(RhinoDoc doc, string name, Seq<PartBlock> variants, ObjectAttributes inherited) {
        return (from staged in variants.MapM(variant => Keyed(variant, inherited))
                from agreed in IO.lift(Fault.Unless(staged.Map(static variant => variant.Key).Distinct().Count is 1, RhinoReason.Repeated, name))
                let wanted = staged[0]
                let recorded = Prior.Blocks.Find(row => BakeRecord.Named(row, name))
                from live in recorded.Traverse(row => Definitions.Find(doc, row.Id)).As().Map(static found => found.Flatten())
                from held in IO.lift(() => recorded.Bind(row => live.Map(definition => (Row: row, Metadata: DefinitionMetadata.Of(definition),
                    Fate: Fate(Edited, edited: BakedContent.Of(doc.Manifest, definition) != row.Stored, same: row.Wanted == wanted.Key)))))
                from resource in held.Match(
                    Some: found => found.Fate switch {
                        BakeFate.Kept or BakeFate.LeftAlone => IO.pure(found.Row),
                        BakeFate.Written => Members(wanted.Pieces).Bind(members => Definitions.ModifyGeometry(doc, found.Row.Id, members))
                            >> unless(found.Metadata == wanted.Metadata with { Name = found.Metadata.Name },
                                Definitions.ModifyMetadata(doc, found.Row.Id, wanted.Metadata with { Name = found.Metadata.Name })).As()
                            >> Closed(found.Row.Id, wanted.Key),
                        BakeFate.Detached => Made(wanted.Metadata, wanted.Pieces, wanted.Key),
                    },
                    None: () => Made(wanted.Metadata, wanted.Pieces, wanted.Key))
                select this with { Blocks = Blocks.AddOrUpdate(name, resource.Id), Record = Record with { Blocks = Record.Blocks.Add(resource) } }).Bracket();

        IO<BakeRecord.Resource> Made(DefinitionMetadata metadata, Seq<BakePiece> pieces, Guid wanted)
            => from taken in Definitions.Find(doc, name)
               from free in taken.IsSome ? Definitions.GetUnusedName(doc, Some(name)) : IO.pure(name)
               from members in Members(pieces)
               from added in Definitions.Add(doc, metadata with { Name = free }, Point3d.Origin, members)
               from closed in Closed(added, wanted)
               select closed;

        IO<BakeRecord.Resource> Closed(Guid id, Guid wanted)
            => Definitions.Find(doc, id).Bind(found => IO.lift(found.ToFin(Fault.Of(RhinoReason.Missing, name))))
                .Map(finished => new BakeRecord.Resource(name, id, wanted, BakedContent.Of(doc.Manifest, finished)));

        IO<Seq<GeometryPair>> Members(Seq<BakePiece> pieces) {
            Seq<GeometryPair> members = pieces.Map(static piece => new GeometryPair(piece.Geometry, Some(piece.Attributes))).Strict();
            return pieces.ForAll(static piece => piece.Faces.IsEmpty && piece.Layouts.IsEmpty) ? IO.pure(members) :
                from placed in ObjectEdits.Add(doc, members)
                from painted in Painted(placed.Zip(pieces).Strict())
                from laid in Laid(pieces.Zip(placed, static (piece, id) => (piece, Some(id))).Strict())
                from finished in placed.MapM(id =>
                    from found in Calls.Of(() => doc.Objects.FindId(id))
                    from geometry in Scopes.Acquired(Calls.Copied(found.Geometry))
                    from attributes in Scopes.Acquired(Calls.Of(found.Attributes.Duplicate))
                    select new GeometryPair(geometry, Some(attributes)))
                from cleared in ObjectEdits.Remove(doc, new ObjectTarget.Ids(placed), Prune.Delete, Some(ObjectModes.Ignored))
                select finished;
        }
    }

    private IO<(DefinitionMetadata Metadata, Seq<BakePiece> Pieces, Guid Key)> Keyed(PartBlock block, ObjectAttributes inherited)
        => from pieces in block.Members.MapM(member => Staged(member, inherited))
           let metadata = block.Metadata
           select (metadata, pieces, ContentKeys.Of(nameof(PartBlock), hash => hash
               .Text(Conversions.Unset(metadata.Description)).Text(Conversions.Unset(metadata.Url)).Text(Conversions.Unset(metadata.UrlDescription))
               .Rows(pieces, static (held, piece) => held.Id(piece.Shape).Id(piece.Dress))).Id);

    internal IO<BakeRecord> Settled()
        => Target switch {
            RhinoDoc document =>
                from blocks in Prior.Blocks.Filter(row => !Record.Blocks.Exists(kept => BakeRecord.Named(kept, row.Name))).Rev().FilterM(row => Remaining(document, row))
                from materials in IO.lift(() => Prior.Materials.Filter(row => !Record.Materials.Exists(kept => BakeRecord.Named(kept, row.Name))
                    && document.RenderMaterials.Find(row.Id) is not null).Strict())
                select Record with { Materials = Record.Materials + materials, Blocks = blocks.Rev() + Record.Blocks },
            File3dm => IO.pure(Record),
        };

    private static IO<bool> Remaining(RhinoDoc doc, BakeRecord.Resource row)
        => Definitions.Find(doc, row.Id).Bind(found => found.Match(
            Some: definition => BakedContent.Of(doc.Manifest, definition) == row.Stored
                ? Definitions.Remove(doc, row.Id, Prune.Delete).Map(static _ => false) | @catch(static error => error.Only(RhinoReason.Taken), static _ => IO.pure(value: true))
                : IO.pure(value: true),
            None: static () => IO.pure(value: false))).Bracket();

    // --- [DECISIONS]

    internal static BakeFate Fate(StashOverwriteMode mode, bool edited, bool same)
        => (edited, same, mode) switch {
            (false, true, _) => BakeFate.Kept,
            (false, false, _) or (true, _, StashOverwriteMode.Overwrite) => BakeFate.Written,
            (true, _, StashOverwriteMode.Skip) => BakeFate.LeftAlone,
            (true, _, StashOverwriteMode.Sever) => BakeFate.Detached,
        };
}

internal sealed record BakedContent(Guid Shape, Guid Dress, Guid Sheet, Guid Stored, ObjectMode Mode) {

    // --- [OBJECTS]

    internal static Guid Of(ManifestTable rows, RhinoObject owner)
        => ContentKeys.Of(nameof(RhinoObject), hash => hash.Id(Of(owner.Geometry)).Id(Of(rows, owner.Attributes))
            .Rows(Conversions.Rows(owner.SubobjectMaterialComponents), (held, part) => held.Integer((int)part.ComponentIndexType).Integer(part.Index)
                .Id(owner.GetRenderMaterial(part)?.Id ?? Guid.Empty))
            .Rows(toSeq(owner.GetTextureChannels()).Strict(), (held, channel) => {
                using TextureMapping? mapping = owner.GetTextureMapping(channel);
                return held.Integer(channel).Id(mapping?.Id ?? Guid.Empty);
            })).Id;

    internal static Guid Of(ManifestTable rows, File3dmObject owner)
        => ContentKeys.Of(nameof(RhinoObject), hash => hash.Id(Of(owner.Geometry)).Id(Of(rows, owner.Attributes))).Id;

    internal static Guid Of(ManifestTable rows, InstanceDefinition definition)
        => ContentKeys.Of(nameof(InstanceDefinition), hash => hash
            .Rows(Conversions.Rows(definition.GetObjects()).Map(member => Of(rows, member)).Strict(), static (held, member) => held.Id(member))).Id;

    // --- [SHAPES]

    internal static Guid Of(GeometryBase shape)
        => ContentKeys.Of(shape.GetType().Name, hash => ((shape.DataCRC(0u), shape.DataCRC(1u)) switch {
            (0u, 1u) when shape.ToJSON(options: null) is var json => hash.Text(JsonNode.Parse(json)?["data"]?.ToString() ?? json),
            (var crc, _) => hash.Integer(crc).Rows(Conversions.Rows(shape.GetBoundingBox(accurate: false).GetCorners()),
                static (held, corner) => held.Number(corner.X).Number(corner.Y).Number(corner.Z)),
        }).Rows(Texts(shape.UserStringCount, shape.GetUserStrings), static (held, row) => held.Text(row.Key).Text(row.Value))).Id;

    // --- [ATTRIBUTES]

    internal static Guid Of(ManifestTable rows, ObjectAttributes attributes)
        => ContentKeys.Of(nameof(ObjectAttributes), hash => {
            using SectionStyle? section = attributes.GetCustomSectionStyle();
            return hash.Text(attributes.Name ?? "").Text(attributes.Url ?? "").Id(Row<Layer>(rows, attributes.LayerIndex))
                .Integer(attributes.WireDensity).Integer(attributes.DisplayOrder)
                .Integer((int)attributes.ColorSource).Integer(attributes.ObjectColor.ToArgb())
                .Integer((int)attributes.LinetypeSource).Id(Row<Linetype>(rows, attributes.LinetypeIndex)).Number(attributes.LinetypePatternScale)
                .Integer((int)attributes.PlotColorSource).Integer(attributes.PlotColor.ToArgb())
                .Integer((int)attributes.PlotWeightSource).Number(attributes.PlotWeight)
                .Integer((int)attributes.MaterialSource).Id(Conversions.Unset(Found<Material>(rows, attributes.MaterialIndex)
                    .Filter(_ => attributes.MaterialSource is ObjectMaterialSource.MaterialFromObject).Map(static row => row.RenderMaterialInstanceId)))
                .Integer((int)attributes.SectionAttributesSource).Id(Row<SectionStyle>(rows, attributes.SectionStyleIndex))
                .Rows(Optional(section).ToSeq(), (held, style) => held.Id(Row<HatchPattern>(rows, style.HatchIndex)).Number(style.HatchRotationRadians).Number(style.HatchScale))
                .Rows(Texts(attributes.UserStringCount, attributes.GetUserStrings), static (held, row) => held.Text(row.Key).Text(row.Value));
        }).Id;

    private static Option<T> Found<T>(ManifestTable rows, int index) where T : ModelComponent => Conversions.Present(index).Bind(at => Optional(rows.FindIndex<T>(at)));

    private static Guid Row<T>(ManifestTable rows, int index) where T : ModelComponent => Conversions.Unset(Found<T>(rows, index).Map(static row => row.Id));

    private static Seq<(string Key, string Value)> Texts(int count, Func<NameValueCollection> read) {
        NameValueCollection held = count is 0 ? [] : read();
        return toSeq(Conversions.Rows(held.AllKeys).Order(StringComparer.Ordinal)).Map(key => (key, held[key] ?? "")).Strict();
    }

    // --- [MATERIALS]

    internal static Guid Of(RenderContent content)
        => ContentKeys.Of(nameof(RenderContent), hash => hash.Rows(Contents.Tree(content), static (tree, part) => tree.Id(part.TypeId).Text(part.ChildSlotName ?? "")
            .Rows(toSeq(part.Fields.Cast<Field>().Select(static field => (field.Name, Value: Stated(field.ValueAsObject()))).OrderBy(static row => row.Name, StringComparer.Ordinal)).Strict(),
                static (held, row) => held.Text(row.Name).Text(row.Value)))).Id;

    internal static Guid Of(MaterialPlacement placement)
        => ContentKeys.Of(placement.GetType().Name, JsonSerializer.SerializeToUtf8Bytes(placement, placement.GetType(), DictionaryCodec.Options)).Id;

    private static string Stated(object? value)
        => value switch {
            string text when Path.IsPathFullyQualified(text) => Path.GetFileName(text),
            byte[] bytes => Convert.ToBase64String(bytes),
            Color4f color => string.Create(CultureInfo.InvariantCulture, $"{color.R} {color.G} {color.B} {color.A}"),
            _ => string.Create(CultureInfo.InvariantCulture, $"{value}"),
        };
}
