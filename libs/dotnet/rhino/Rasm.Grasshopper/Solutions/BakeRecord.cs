using System.Collections.Specialized;
using System.Globalization;
using System.Text.Json;
using System.Text.Json.Nodes;
using Grasshopper2.Bake;
using Grasshopper2.Parameters.Special;
using LanguageExt.ClassInstances;
using Rasm.RhinoCommon;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Attachments;
using Rasm.RhinoCommon.Documents.Blocks;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Documents.Tables;
using Rasm.RhinoCommon.Documents.Units;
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

internal sealed record BakePiece(
    ModelPart Part, GeometryBase Geometry, ObjectAttributes Attributes, Seq<(ComponentIndex Face, Guid Material)> Faces, Seq<MaterialPlacement> Layouts,
    Guid Shape, Guid Dress, ObjectMode Mode, Guid Sheet = default);

internal sealed record MaterialLook(PartMaterial Material, Option<int> Channel, Seq<MaterialUse> Uses);

internal sealed record BakeRecord {
    internal sealed record Resource(string Name, Guid Id, Guid Wanted, Guid Stored);

    internal sealed record Row(Guid Id, int Twig, int Item, int Part, Seq<int> Path, Option<Guid> PartId, BakedContent Content) {
        internal static Row Of(Guid id, BakeEntry entry, BakedContent content)
            => new(id, entry.Key.TwigIndex, entry.Key.ItemIndex, entry.Key.PartIndex, toSeq(entry.Site.Path.ToArray()).Strict(), entry.Piece.Part.Id, content);

        internal BakedObject At(BakeKey process, BakeDataState state)
            => new(process.WithIndices(Twig, Item, Part), Id, state, Some(new Grasshopper2.Data.Site(new Grasshopper2.Data.Path([.. Path]), Item)), PartId) { Content = Some(Content) };
    }

    private static readonly KeyName s_section = (KeyName)nameof(Bake);

    public Option<Guid> Layer { get; init; }
    public Option<Guid> Group { get; init; }
    public Seq<Resource> Materials { get; init; }
    public Seq<Resource> Blocks { get; init; }
    public Seq<Row> Objects { get; init; }

    internal static IO<BakeRecord> Read(BakeTarget target, Option<Guid> source)
        => source.Traverse(id => UserText.Get(target.Text, id.ToString(), Some(s_section))).As()
            .Bind(static found => IO.lift(() => found.Flatten().Traverse(static text => RhinoJson.Decoded<BakeRecord>(nameof(BakeRecord), text)).As()))
            .Map(static found => found.IfNone(static () => new BakeRecord()));

    internal IO<Unit> Write(BakeTarget target, Option<Guid> source, BakeRecord prior, EditTransaction staging)
        => source.Filter(_ => this != prior).Traverse(id => {
            string entry = id.ToString();
            IO<Unit> Put(Option<string> text) => UserText.Write(target.Text, HashMap<EqStringOrdinalIgnoreCase, string, Option<string>>((entry, text)), Some(s_section));
            IO<Unit> write = Put(Some(JsonSerializer.Serialize(this, RhinoJson.Options)));
            return target is File3dm ? staging.Apply(UserText.Get(target.Text, entry, Some(s_section)), write, (held, _) => Put(held)) : write;
        }).As().Map(static _ => unit);

    internal Seq<BakedObject> Standing(Seq<(BakedObject Object, Func<Guid> Content)> found) {
        HashMap<Guid, Row> rows = toHashMap(Objects.Map(static row => (row.Id, row)));
        return found.Map(held => rows.Find(held.Object.Id).Match(
            Some: row => row.At(held.Object.Key, row.Content.Stored == held.Content() ? BakeDataState.Valid : BakeDataState.Expired),
            None: () => held.Object)).Strict();
    }

    internal Seq<BakedObject> Gone(BakeKey process, Seq<BakedObject> standing) {
        HashSet<Guid> ids = toHashSet(standing.Map(static row => row.Id));
        return Objects.Filter(row => !ids.Contains(row.Id)).Map(row => row.At(process, BakeDataState.Expired)).Strict();
    }
}

internal sealed record BakeResources(BakeTarget Target, StashOverwriteMode Edited, BakeRecord Prior, EditTransaction Staging) {
    private static readonly PartMaterial s_unpainted = new("Default", new PhysicalMaterial());

    private HashMap<MaterialUse, int> Channels { get; init; }
    private HashMap<MaterialUse, (Guid Id, int Index)> Materials { get; init; }
    private HashMap<EqStringOrdinalIgnoreCase, string, Guid> Blocks { get; init; }
    private ILookup<string, BakeRecord.Resource> PriorMaterials { get; } = Prior.Materials.ToLookup(static row => row.Name, StringComparer.OrdinalIgnoreCase);
    private ILookup<string, BakeRecord.Resource> PriorBlocks { get; } = Prior.Blocks.Rev().ToLookup(static row => row.Name, StringComparer.OrdinalIgnoreCase);
    private HashMap<Guid, Guid> FileBlocks { get; } = Target is File3dm file
        ? toHashMap(Prior.Blocks.Choose(row => Optional(file.AllInstanceDefinitions.FindId(row.Id)).Map(block => (row.Id, BakedContent.Of(file, block))))) : default;

    private BakeRecord Record { get; init; } = Prior with { Materials = [], Blocks = [] };
    public Seq<Error> Losses { get; private init; }

    // --- [PIECES]

    internal IO<BakeResources> With(Seq<ModelPart> parts, int layer) {
        Seq<PartBlock> blocks = PartBlock.Within(parts);
        Seq<ModelPart> worn = (parts + blocks.Bind(static block => block.Members)).Map(Fitted).Strict();
        BakeResources laid = Target is File3dm ? this with { Losses = Lost(worn) } : this with { Channels = ModelPart.Channels(worn) };
        return from looks in IO.lift(() => Conversions.Unique(laid.Looks(worn), static look => look.Material.Name, StringComparer.OrdinalIgnoreCase))
               from dressed in laid.Dressed(looks)
               from defined in blocks.IsEmpty ? IO.pure(dressed) : Scopes.Acquired(IO.lift(Target.CreateAttributes)).Bind(inherited => {
                   inherited.LayerIndex = layer;
                   inherited.ColorSource = ObjectColorSource.ColorFromParent;
                   inherited.LinetypeSource = ObjectLinetypeSource.LinetypeFromParent;
                   inherited.MaterialSource = ObjectMaterialSource.MaterialFromParent;
                   inherited.PlotColorSource = ObjectPlotColorSource.PlotColorFromParent;
                   inherited.PlotWeightSource = ObjectPlotWeightSource.PlotWeightFromParent;
                   return blocks.GroupBy(static block => block.Metadata.Name, StringComparer.OrdinalIgnoreCase)
                       .FoldM(dressed, (state, variants) => state.Defined(variants, inherited));
               }).Bracket()
               select defined;
    }

    private ModelPart Fitted(ModelPart part)
        => Target is File3dm && part.Material.IsNone && !part.Faces.IsEmpty ? part with { Material = Some(s_unpainted) } : part;

    private static Seq<Error> Lost(Seq<ModelPart> parts)
        => Seq((Choice: nameof(ModelPart.Placement), Stated: parts.Exists(static part => part.Sheet.IsSome)),
                (Choice: nameof(ModelPart.Faces), Stated: parts.Exists(static part => part.Shape is SubD && !part.Faces.IsEmpty)))
            .Filter(static row => row.Stated).Map<Error>(static row => Fault.Of(RhinoReason.Unsupported, (typeof(File3dm), row.Choice))).Strict();

    internal IO<BakePiece> Staged(ModelPart stated, ObjectAttributes initial) {
        ModelPart part = Fitted(stated);
        return from stands in IO.lift(Fault.Unless(part.Sheet.IsNone || part.Shape is not (BlockPlacement or InstanceReferenceGeometry), RhinoReason.Unsupported,
                   (typeof(InstanceReferenceGeometry), nameof(ModelPart.Placement))))
               from copy in Scopes.Acquired(IO.lift(() => Conversions.Required(initial.Duplicate())))
               from layered in part.Layer.Bind(Conversions.Present).Traverse(path => Target.LayerNamed(path, Staging)).As().Map(found => found.Iter(index => copy.LayerIndex = index))
               from worn in IO.lift(() => part.Material.Traverse(material => Worn(part, material)).As().Map(found =>
                   found.Iter(held => (copy.MaterialSource, copy.MaterialIndex) = (ObjectMaterialSource.MaterialFromObject, held.Index))))
               from attributes in Scopes.Retained(copy, EditStage.InPlace<ObjectAttributes>().Apply(copy, part.Attributes))
               from geometry in part.Shape switch {
                   GeometryBase shape => IO.pure(shape),
                   BlockPlacement { Block: var block, Motion: var motion } => IO.lift(() => Blocks.Find(block.Named(part.Material)).ToFin(Fault.Of(RhinoReason.Missing, block.Metadata.Name)))
                       .Bind(id => Scopes.Acquired(Calls.Of(() => new InstanceReferenceGeometry(id, motion)))).Map(static GeometryBase (placed) => placed),
               }
               from faces in IO.lift(() => part.Faces.Traverse(face => Worn(part, face.Material).Map(held => (face.Face, Material: held.Id))).As())
               let layouts = Layouts(part)
               let dress = BakedContent.Of(Target.Manifest, attributes)
               let shape = ContentKeys.Of(nameof(BakePiece.Shape), hash => hash.Id(BakedContent.Of(geometry))
                   .Rows(faces, static (held, face) => held.Integer((int)face.Face.ComponentIndexType).Integer(face.Face.Index).Id(face.Material))
                   .Rows(layouts, static (held, at) => held.Id(BakedContent.Of(at)))).Id
               select new BakePiece(part, geometry, attributes, faces, layouts, shape,
                   ContentKeys.Of(nameof(BakePiece.Dress), hash => hash.Id(dress).Integer((int)attributes.Mode)).Id, attributes.Mode);
    }

    private Fin<(Guid Id, int Index)> Worn(ModelPart part, PartMaterial material)
        => Materials.Find(Use(part, material)).ToFin(Fault.Of(RhinoReason.Missing, material.Name));

    internal IO<Unit> Painted(Seq<(Guid Owner, BakePiece Piece)> rows)
        => Target switch {
            RhinoDoc document => rows.Bind(static row => row.Piece.Faces.Map(face => (face.Material, Surface: new SurfaceTarget(row.Owner, face.Face)))).GroupBy(static row => row.Material)
                .IterM(worn => IO.lift(() => Conversions.Required(document.RenderMaterials.Find(worn.Key), subject: worn.Key))
                    .Bind(material => new MaterialTarget.Surfaces(toSeq(worn).Map(static row => row.Surface).Strict()).Assign(document, material)).Map(static _ => unit)),
            File3dm => unitIO,
        };

    // --- [LAYOUT]

    private MaterialUse Use(ModelPart part, PartMaterial material) {
        MaterialUse use = Target is File3dm ? new(material.Name) : part.Use(material);
        return Channels.Find(use).Map(offset => use with { Channel = use.Channel.Map(first => first + offset) }).IfNone(use);
    }

    private Seq<MaterialPlacement> Layouts(ModelPart part)
        => Target is File3dm ? [] : part.Sheet.ToSeq().Bind(sheet => part.Materials.Map(material => Use(part, material)) switch {
            [] => Seq(sheet.At with { Channel = Some(sheet.At.ChannelOn()) }),
            var uses => toSeq(uses.DistinctBy(static use => use.Channel)).Map(use => sheet.At with { Width = use.Width, Channel = use.Channel }),
        }).Strict();

    internal static Seq<BakeEntry> Sheeted(Seq<BakeEntry> entries) {
        HashMap<(Option<string> Body, MaterialPlacement At), Guid> sheets = toHashMap(toSeq(entries
            .Choose(static entry => entry.Piece.Part.Sheet.Filter(static sheet => sheet.At.JoinsShapes).Map(sheet => (Sheet: sheet, entry.Piece.Shape))).GroupBy(static row => row.Sheet))
            .Map(static sheet => (sheet.Key, ContentKeys.Of(nameof(BakePiece.Sheet), hash => hash.Rows(toSeq(sheet.Select(static row => row.Shape).Order()).Strict(),
                static (held, shape) => held.Id(shape))).Id)));
        return sheets.IsEmpty ? entries : entries.Map(entry => entry.Piece.Part.Sheet.Bind(sheets.Find)
            .Map(id => entry with { Piece = entry.Piece with { Sheet = id } }).IfNone(entry)).Strict();
    }

    internal IO<Unit> Laid(Seq<(BakePiece Piece, Option<Guid> Owner)> rows)
        => Target is not RhinoDoc document ? unitIO : rows.Choose(static row => row.Piece.Part.Sheet.Map(sheet => (row.Piece, row.Owner, Sheet: sheet))).GroupBy(static row => row.Sheet)
            .IterM(sheet => toSeq(sheet).Filter(static row => row.Owner.IsSome).Bind(static row => row.Piece.Layouts).Distinct().Strict()
                .IterM(at => Laid(document, at, toSeq(sheet).Map(row => (row.Piece.Geometry, Owner: row.Owner.Filter(_ => row.Piece.Layouts.Exists(held => held == at))))
                    .Filter(row => at.JoinsShapes || row.Owner.IsSome).Strict())));

    private static IO<Unit> Laid(RhinoDoc document, MaterialPlacement at, Seq<(GeometryBase Shape, Option<Guid> Owner)> shapes)
        => (from laid in at.Laid(document, None, at.ChannelOn(), shapes.Map(static row => (row.Shape, Transform.Identity)).Strict())
            from assigned in shapes.Zip(laid, static (row, placed) => row.Owner.Map(owner => (Owner: owner, Placed: placed))).Somes().Strict()
                .IterM(row => Calls.Of(() => document.Objects.FindId(row.Owner)).Bind(row.Placed.Assign))
            select unit).Bracket();

    // --- [RESOURCES]

    private static IO<BakeRecord.Resource> Carried(
        ILookup<string, BakeRecord.Resource> prior, string name, Guid wanted, Func<BakeRecord.Resource, bool, BakeFate> rule, Func<Guid, IO<Option<Guid>>> stored, Func<Option<Guid>, IO<Guid>> write) {
        return prior[name].Take(1).PickM(row => stored(row.Id).Map(held => held.Map(digest => (Row: row, Fate: rule(row, digest != row.Stored)))))
            .Bind(found => found.Filter(static held => held.Fate is BakeFate.Kept or BakeFate.LeftAlone).Match(
                Some: static held => IO.pure(held.Row),
                None: () => write(found.Filter(static held => held.Fate is BakeFate.Written).Map(static held => held.Row.Id)).Bind(Recorded)));

        IO<BakeRecord.Resource> Recorded(Guid id)
            => stored(id).Bind(made => IO.lift(made.ToFin(Fault.Of(RhinoReason.Missing, name)))).Map(digest => new BakeRecord.Resource(name, id, wanted, digest));
    }

    private IO<(Seq<BakeRecord.Resource> Going, Seq<BakeRecord.Resource> Staying)> Leaving(
        Seq<BakeRecord.Resource> prior, Seq<BakeRecord.Resource> kept, Func<Guid, IO<Option<Guid>>> stored) {
        HashSet<Guid> ids = toHashSet(kept.Map(static held => held.Id));
        FrozenSet<string> names = kept.Map(static held => held.Name).ToFrozenSet(StringComparer.OrdinalIgnoreCase);
        return prior.Filter(row => !ids.Contains(row.Id)).Strict()
            .ChooseM(row => stored(row.Id).Map(found => found.Map(digest => (Row: row, Fate: Fate(Edited, edited: digest != row.Stored, same: false)))))
            .Map(rows => (rows.Filter(static row => row.Fate is BakeFate.Written).Map(static row => row.Row).Strict(),
                rows.Filter(row => row.Fate is BakeFate.LeftAlone && !names.Contains(row.Row.Name)).Map(static row => row.Row).Strict()));
    }

    internal IO<IO<Unit>> Settled(Seq<BakeRecord.Row> objects, Option<Guid> source, BakeRecord prior)
        => from blocks in Leaving(Prior.Blocks, Record.Blocks, BlockContent).Bracket()
           from materials in Leaving(Prior.Materials, Record.Materials, Target.MaterialContent)
           from left in Target switch {
               RhinoDoc document =>
                   from placed in blocks.Going.Rev().FilterM(row => Definitions.Remove(document, row.Id, Prune.Delete).Map(static _ => false)
                       | @catch(static error => error.Only(RhinoReason.Taken), static _ => IO.pure(value: true)))
                   from purged in materials.Going.IsEmpty ? IO.pure(Seq<Guid>())
                       : Contents.Purge(document, RenderContentKind.Material, Some(materials.Going.Map(static row => row.Id).Strict()))
                   let removed = toHashSet(purged)
                   select (Blocks: placed.Rev(), Materials: materials.Going.Filter(row => !removed.Contains(row.Id)).Strict(), Cleared: unitIO),
               File3dm file => IO.lift(() => BakeTarget.Clearing(file, blocks.Going, materials.Going, Record.Blocks, toSeq(Record.Materials.Except(Prior.Materials)))),
           }
           let record = Record with { Objects = objects, Materials = Record.Materials + materials.Staying + left.Materials, Blocks = blocks.Staying + left.Blocks + Record.Blocks }
           from written in record.Write(Target, source, prior, Staging)
           select left.Cleared;

    internal static BakeFate Fate(StashOverwriteMode mode, bool edited, bool same)
        => (edited, same, mode) switch {
            (false, true, _) => BakeFate.Kept,
            (false, false, _) or (true, _, StashOverwriteMode.Overwrite) => BakeFate.Written,
            (true, _, StashOverwriteMode.Skip) => BakeFate.LeftAlone,
            (true, _, StashOverwriteMode.Sever) => BakeFate.Detached,
        };

    // --- [MATERIALS]

    private Seq<MaterialLook> Looks(Seq<ModelPart> parts) {
        ILookup<string, MaterialUse> uses = parts.Filter(static part => part.Shape is not BlockPlacement { Block.Inherits: false })
            .Bind(part => part.Materials.Map(material => Use(part, material))).Distinct().ToLookup(static use => use.Material, StringComparer.Ordinal);
        return parts.Bind(static part => part.Materials).Distinct().Bind(material => {
            MaterialUse plain = new(material.Name);
            return toSeq(uses[material.Name].DefaultIfEmpty(plain).OrderBy(static use => Conversions.Unset(use.Channel))
                    .GroupBy(use => use.Channel.Map(channel => material.Appearance.Mapped(channel, use.Width)).IfNone(material.Appearance)))
                .Map((look, index) => new MaterialLook(new PartMaterial(index is 0 ? material.Name : string.Create(CultureInfo.InvariantCulture, $"{material.Name} ({index + 1})"), look.Key),
                    look.Key == material.Appearance ? None : look.First().Channel, index is 0 ? toSeq(look).Add(plain) : toSeq(look)));
        }).Strict();
    }

    private IO<BakeResources> Dressed(Seq<MaterialLook> looks) {
        return looks.IsEmpty ? IO.pure(this) : Target switch {
            RhinoDoc document => looks.FoldM(this, (state, look) => state.Dressed(document, look)),
            File3dm file => IO.lift(() => DocumentUnits.Of(file.Settings)).Bind(units =>
                new DocumentSource.Holding([], Some(units)).Use(scratch => looks.FoldM(this, (state, look) => Filed(file, scratch, state, look)))),
        };

        IO<BakeResources> Filed(File3dm file, RhinoDoc scratch, BakeResources state, MaterialLook look)
            => from made in IO.lift(() => Conversions.Required(look.Material.Appearance.Simulated(scratch).Last, subject: look.Material.Name)).Flatten()
               let wanted = BakedContent.Of(made)
               from kept in Carried(PriorMaterials, look.Material.Name, wanted, (row, edited) => Fate(Edited, edited, row.Wanted == wanted), Target.MaterialContent,
                   _ => BakeTarget.Filed(file, look.Material.Name, made, Staging))
               from index in IO.lift(() => Conversions.Required(file.AllMaterials.FindId(kept.Id), subject: kept.Name).Map(static live => live.Index))
               select state.Wearing(look, (kept.Id, index), Some(kept));
    }

    private BakeResources Wearing(MaterialLook look, (Guid Id, int Index) worn, Option<BakeRecord.Resource> row)
        => this with {
            Materials = Materials.AddOrUpdateRange(look.Uses.Map(use => (use, worn))),
            Record = Record with { Materials = Record.Materials + row.ToSeq() },
        };

    private IO<BakeResources> Dressed(RhinoDoc doc, MaterialLook look) {
        PartMaterial wanted = look.Material;
        Guid asked = ContentKeys.Of(nameof(MaterialLook.Channel), hash => hash.Optional(look.Channel, static (held, channel) => held.Integer(channel))).Id;
        return from kept in wanted.Appearance is StoredMaterial { Content: var stored } && stored.DocumentOwner?.RuntimeSerialNumber == doc.RuntimeSerialNumber
                   ? IO.pure((stored.Id, Recorded: Option<BakeRecord.Resource>.None))
                   : Carried(PriorMaterials, wanted.Name, asked,
                       (row, edited) => Fate(row.Wanted == asked || Edited is not StashOverwriteMode.Skip ? Edited : StashOverwriteMode.Sever, edited, same: false),
                       Target.MaterialContent, held => held.Match(Some: Brought, None: () => Contents.Add(doc, wanted.Appearance.Create(doc, Some(wanted.Name))).Map(static made => made.Id)))
                       .Map(static row => (row.Id, Recorded: Some(row)))
               from index in Contents.MaterialIndex(doc, kept.Id)
               select Wearing(look, (kept.Id, index), kept.Recorded);

        IO<Guid> Brought(Guid id)
            => (from live in IO.lift(() => Conversions.Required(doc.RenderMaterials.Find(id), subject: wanted.Name))
                from written in wanted.Appearance switch {
                    StoredMaterial { Content: var source } when BakedContent.Of(source) == BakedContent.Of(live) => unitIO,
                    StoredMaterial => Exchanged(live),
                    var appearance => appearance.Write(live) | @catch(static error => error.Only(RhinoReason.Mismatched), _ => Exchanged(live)),
                }
                select id).Bracket();

        IO<Unit> Exchanged(RenderMaterial live)
            => Contents.Pending(wanted.Appearance.Create(doc, Some(wanted.Name))).Bind(made => Contents.Replace(live, made)).Map(static _ => unit);
    }

    // --- [BLOCKS]

    private IO<Option<Guid>> BlockContent(Guid id)
        => Target switch {
            RhinoDoc document => Definitions.Find(document, id).Map(found => found.Map(row => BakedContent.Of(document.Manifest, row))),
            File3dm file => IO.lift(() => FileBlocks.Find(id) || Optional(file.AllInstanceDefinitions.FindId(id)).Map(row => BakedContent.Of(file, row))),
        };

    private IO<BakeResources> Defined(IGrouping<string, PartBlock> variants, ObjectAttributes inherited)
        => (from staged in variants.MapM(variant => Keyed(variant, inherited))
            let wanted = staged[0]
            from agreed in IO.lift(Fault.Unless(staged.ForAll(variant => variant.Key == wanted.Key), RhinoReason.Repeated, variants.Key))
            from kept in Carried(PriorBlocks, variants.Key, wanted.Key, (row, edited) => Fate(Edited, edited, row.Wanted == wanted.Key), BlockContent, held => Target switch {
                RhinoDoc document => Defined(document, wanted.Metadata, wanted.Pieces, held),
                File3dm file => BakeTarget.Defined(file, wanted.Metadata, wanted.Pieces, held, Staging),
            })
            select this with { Blocks = Blocks.AddOrUpdate(variants.Key, kept.Id), Record = Record with { Blocks = Record.Blocks.Add(kept) } }).Bracket();

    private IO<Guid> Defined(RhinoDoc doc, DefinitionMetadata metadata, Seq<BakePiece> pieces, Option<Guid> held)
        => Members(doc, pieces).Bind(members => held.Match(
               Some: id => from shaped in Definitions.ModifyGeometry(doc, id, members)
                           from found in Definitions.Find(doc, id).Bind(found => IO.lift(found.ToFin(Fault.Of(RhinoReason.Missing, metadata.Name))))
                           let live = DefinitionMetadata.Of(found)
                           from described in unless(live == metadata with { Name = live.Name }, Definitions.ModifyMetadata(doc, id, metadata with { Name = live.Name })).As()
                           select id,
               None: () => Definitions.Find(doc, metadata.Name)
                   .Bind(taken => taken.IsSome ? Definitions.GetUnusedName(doc, Some(metadata.Name)) : IO.pure(metadata.Name))
                   .Bind(free => Definitions.Add(doc, metadata with { Name = free }, Point3d.Origin, members))));

    private IO<Seq<GeometryPair>> Members(RhinoDoc doc, Seq<BakePiece> pieces) {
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

    private IO<(DefinitionMetadata Metadata, Seq<BakePiece> Pieces, Guid Key)> Keyed(PartBlock block, ObjectAttributes inherited)
        => from pieces in block.Members.MapM(member => Staged(member, inherited))
           let metadata = block.Metadata
           select (metadata, pieces, ContentKeys.Of(nameof(PartBlock), hash => hash
               .Text(Conversions.Unset(metadata.Description)).Text(Conversions.Unset(metadata.Url)).Text(Conversions.Unset(metadata.UrlDescription))
               .Rows(pieces, static (held, piece) => held.Id(piece.Shape).Id(piece.Dress))).Id);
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

    internal static Guid Of(File3dm file, File3dmObject owner) {
        Seq<(ComponentIndex Face, int Channel)> faces = ComponentContent.FaceChannels(owner.Geometry);
        using Material? palette = faces.IsEmpty ? null : file.AllMaterials.FindFromAttributes(owner.Attributes);
        return ContentKeys.Of(nameof(RhinoObject), hash => faces.Fold(hash.Id(Of(owner.Geometry)).Id(Of(file.Manifest, owner.Attributes)),
            (held, row) => held.Integer(row.Face.Index).Integer(row.Channel).Id(palette?.MaterialChannelIdFromIndex(row.Channel) ?? Guid.Empty))).Id;
    }

    internal static Guid Of(ManifestTable rows, InstanceDefinition definition) => Of(Conversions.Rows(definition.GetObjects()).Map(member => Of(rows, member)));

    internal static Guid Of(File3dm file, InstanceDefinitionGeometry definition)
        => Of(toSeq(definition.GetObjectIds()).Choose(id => Optional(file.Objects.FindId(id))).Map(member => Of(file, member)));

    private static Guid Of(Seq<Guid> members) => ContentKeys.Of(nameof(InstanceDefinition), hash => hash.Rows(members.Strict(), static (held, member) => held.Id(member))).Id;

    internal static Guid Of(GeometryBase shape)
        => ContentKeys.Of(shape.GetType().Name, hash => (shape.DataCRC(0u) switch {
            0u when shape.DataCRC(1u) is 1u && shape.ToJSON(options: null) is var json => hash.Text(JsonNode.Parse(json)?["data"]?.ToString() ?? json),
            var crc => hash.Integer(crc).Rows(Conversions.Rows(shape.GetBoundingBox(accurate: false).GetCorners()),
                static (held, corner) => held.Number(corner.X).Number(corner.Y).Number(corner.Z)),
        }).Rows(Texts(shape.UserStringCount is 0 ? null : shape.GetUserStrings()), static (held, row) => held.Text(row.Key).Text(row.Value))).Id;

    // --- [ATTRIBUTES]

    internal static Guid Of(ManifestTable rows, ObjectAttributes attributes)
        => ContentKeys.Of(nameof(ObjectAttributes), hash => {
            using SectionStyle? section = attributes.GetCustomSectionStyle();
            return hash.Text(Conversions.Unset(Optional(attributes.Name))).Text(Conversions.Unset(Optional(attributes.Url))).Id(Row<Layer>(rows, attributes.LayerIndex))
                .Integer(attributes.WireDensity).Integer(attributes.DisplayOrder)
                .Integer((int)attributes.ColorSource).Integer(attributes.ObjectColor.ToArgb())
                .Integer((int)attributes.LinetypeSource).Id(Row<Linetype>(rows, attributes.LinetypeIndex)).Number(attributes.LinetypePatternScale)
                .Integer((int)attributes.PlotColorSource).Integer(attributes.PlotColor.ToArgb())
                .Integer((int)attributes.PlotWeightSource).Number(attributes.PlotWeight)
                .Integer((int)attributes.MaterialSource).Id(Conversions.Unset(Found<Material>(rows, attributes.MaterialIndex)
                    .Filter(_ => attributes.MaterialSource is ObjectMaterialSource.MaterialFromObject).Map(static row => Conversions.Present(row.RenderMaterialInstanceId).IfNone(row.Id))))
                .Integer((int)attributes.SectionAttributesSource).Id(Row<SectionStyle>(rows, attributes.SectionStyleIndex))
                .Optional(Optional(section), (held, style) => held.Id(Row<HatchPattern>(rows, style.HatchIndex)).Number(style.HatchRotationRadians).Number(style.HatchScale))
                .Rows(Texts(attributes.UserStringCount is 0 ? null : attributes.GetUserStrings()), static (held, row) => held.Text(row.Key).Text(row.Value));
        }).Id;

    private static Option<T> Found<T>(ManifestTable rows, int index) where T : ModelComponent => Conversions.Present(index).Bind(at => Optional(rows.FindIndex<T>(at)));

    private static Guid Row<T>(ManifestTable rows, int index) where T : ModelComponent => Conversions.Unset(Found<T>(rows, index).Map(static row => row.Id));

    private static Seq<(string Key, string Value)> Texts(NameValueCollection? held)
        => held is null ? [] : toSeq(held.AllKeys.OfType<string>().Order(StringComparer.Ordinal)).Choose(key => Optional(held[key]).Map(value => (key, value))).Strict();

    // --- [MATERIALS]

    internal static Guid Of(RenderContent content)
        => ContentKeys.Of(nameof(RenderContent), hash => hash.Rows(Contents.Tree(content), static (tree, part) => tree.Id(part.TypeId).Text(Conversions.Unset(Optional(part.ChildSlotName)))
            .Rows(toSeq(part.Fields.Cast<Field>().Where(field => part is not IAppearanceContent held || held.States(field.Name))
                .Select(static field => (field.Name, Value: Stated(field.ValueAsObject()))).OrderBy(static row => row.Name, StringComparer.Ordinal)).Strict(),
                static (held, row) => held.Text(row.Name).Text(row.Value)))).Id;

    internal static Guid Of(Material material) {
        using Material surface = new(material);
        surface.ToPhysicallyBased();
        return ContentKeys.Of(nameof(Material), hash => hash
            .Bytes(JsonSerializer.SerializeToUtf8Bytes(PhysicalMaterial.Surface(surface.PhysicallyBased, LengthUnit.Meters, 1d, []), RhinoJson.Options))
            .Rows(MaterialTexture.Read(material, static (texture, reference) => (texture.TextureType, texture.Enabled, File: Path.GetFileName(reference?.FullPath),
                Mapping: toSeq(texture.UvwTransform.ToDoubleArray(rowDominant: true)).Strict())), static (held, texture) => held
                .Integer((int)texture.TextureType).Flag(texture.Enabled).Text(Conversions.Unset(Optional(texture.File)))
                .Rows(texture.Mapping, static (row, value) => row.Number(value)))).Id;
    }

    internal static Guid Of(MaterialPlacement placement)
        => ContentKeys.Of(placement.GetType().Name, JsonSerializer.SerializeToUtf8Bytes(placement, placement.GetType(), RhinoJson.Options)).Id;

    private static string Stated(object? value)
        => value switch {
            string text when Path.IsPathFullyQualified(text) => Path.GetFileName(text),
            byte[] bytes => Convert.ToBase64String(bytes),
            Color4f color => string.Create(CultureInfo.InvariantCulture, $"{color.R} {color.G} {color.B} {color.A}"),
            _ => string.Create(CultureInfo.InvariantCulture, $"{value}"),
        };
}
