using System.Text.Json;
using LanguageExt.ClassInstances;
using Grasshopper2.Parameters.Special;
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
using Rhino.DocObjects;
using Rhino.FileIO;
using Rhino.Render;

namespace Rasm.Grasshopper.Solutions;

// --- [TYPES] ---------------------------------------------------------------------------

internal enum BakeFate { Kept, Written, LeftAlone, Detached }

internal sealed record BakePiece(ModelPart Part, GeometryBase Geometry, ObjectAttributes Attributes, Guid Shape, Guid Dress, ObjectMode Mode) {
    public Guid Sheet { get; init; }
}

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
    private HashMap<EqStringOrdinalIgnoreCase, string, (RenderMaterial Content, int Index)> Materials { get; init; }
    private HashMap<EqStringOrdinalIgnoreCase, string, Guid> Blocks { get; init; }

    public BakeRecord Record { get; init; } = Prior with { Materials = [], Blocks = [] };

    // --- [PIECES]

    internal IO<BakeResources> With(Seq<ModelPart> parts, int layer) {
        Seq<PartBlock> blocks = PartBlock.Within(parts);
        Seq<PartMaterial> materials = (parts + blocks.Bind(static block => block.Members)).Bind(static part => part.Materials).Distinct().Strict();
        return blocks.IsEmpty && materials.IsEmpty ? IO.pure(this) : Target switch {
            RhinoDoc document =>
                from named in IO.lift(Conversions.Unique(materials, static material => material.Name, StringComparer.OrdinalIgnoreCase))
                from dressed in named.FoldM(this, (state, material) => state.Dressed(document, material))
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
            File3dm => IO.fail<BakeResources>(Fault.Of(RhinoReason.Unsupported, (typeof(File3dm), Materials: materials.Map(static material => material.Name),
                Blocks: blocks.Map(static block => block.Metadata.Name)))),
        };
    }

    internal IO<BakePiece> Staged(ModelPart part, ObjectAttributes initial)
        => from copy in Scopes.Acquired(Calls.Of(initial.Duplicate))
           from layered in part.Layer.Bind(Conversions.Present).Traverse(path => Target.LayerNamed(path, Staging)).As().Map(found => found.Iter(index => copy.LayerIndex = index))
           from worn in IO.lift(() => part.Material.Traverse(material => Worn(material.Name)).As().Map(found =>
               found.Iter(held => (copy.MaterialSource, copy.MaterialIndex) = (ObjectMaterialSource.MaterialFromObject, held.Index))))
           from attributes in Scopes.Retained(copy, EditStage.InPlace<ObjectAttributes>().Apply(copy, part.Attributes))
           from geometry in part.Shape switch {
               GeometryBase shape => IO.pure(shape),
               BlockPlacement { Block: var block, Motion: var motion } => IO.lift(() => Blocks.Find(block.Named(part.Material)).ToFin(Fault.Of(RhinoReason.Missing, block.Metadata.Name)))
                   .Bind(id => Scopes.Acquired(Calls.Of(() => new InstanceReferenceGeometry(id, motion)))).Map(static GeometryBase (placed) => placed),
           }
           from faces in IO.lift(() => part.Faces.Traverse(face => Worn(face.Material.Name).Map(held => (face.Face, Material: held.Content.Id))).As())
           let dress = BakedContent.Of(Target.Manifest, attributes)
           select new BakePiece(part, geometry, attributes, Shape(part, geometry, faces),
               ContentKeys.Of(nameof(BakePiece.Dress), hash => hash.Id(dress).Integer((int)attributes.Mode)).Id, attributes.Mode);

    private Fin<(RenderMaterial Content, int Index)> Worn(string material) => Materials.Find(material).ToFin(Fault.Of(RhinoReason.Missing, material));

    private static Guid Shape(ModelPart part, GeometryBase geometry, Seq<(ComponentIndex Face, Guid Material)> faces)
        => ContentKeys.Of(nameof(BakePiece.Shape), hash => hash.Id(BakedContent.Of(geometry))
            .Rows(faces, static (held, face) => held.Integer((int)face.Face.ComponentIndexType).Integer(face.Face.Index).Id(face.Material))
            .Rows(part.Layout.ToSeq(), static (held, layout) => held.Id(BakedContent.Of(layout.Placement)))).Id;

    internal IO<Unit> Painted(Seq<(Guid Owner, ModelPart Part)> rows)
        => Target switch {
            RhinoDoc document => rows.Bind(static row => row.Part.Faces.Map(face => (face.Material.Name, Surface: new SurfaceTarget(row.Owner, face.Face)))).GroupBy(static row => row.Name)
                .IterM(worn => IO.lift(Worn(worn.Key)).Bind(held => new MaterialTarget.Surfaces(toSeq(worn).Map(static row => row.Surface).Strict()).Assign(document, held.Content))
                    .Map(static _ => unit)),
            File3dm => unitIO,
        };

    // --- [LAYOUT]

    internal static Seq<BakeEntry> Sheeted(Seq<BakeEntry> entries) {
        HashMap<BakeKey, Guid> sheets = toHashMap(toSeq(entries.Choose(static entry => entry.Piece.Part.Layout.Map(layout => (Entry: entry, Layout: layout)))
            .Filter(static row => row.Layout.Placement is UnfoldedPlacement).GroupBy(static row => row.Layout)).Bind(static sheet => {
                Guid id = ContentKeys.Of(nameof(BakePiece.Sheet), hash => hash.Rows(toSeq(sheet.Select(static row => row.Entry.Piece.Shape).Order()).Strict(),
                    static (held, shape) => held.Id(shape))).Id;
                return toSeq(sheet).Map(row => (row.Entry.Key, id)).Strict();
            }));
        return entries.Map(entry => sheets.Find(entry.Key).Map(id => entry with { Piece = entry.Piece with { Sheet = id } }).IfNone(entry)).Strict();
    }

    internal IO<Unit> Laid(Seq<(BakePiece Piece, Option<Guid> Owner)> rows)
        => rows.Choose(static row => row.Piece.Part.Layout.Map(layout => (row.Piece, row.Owner, Layout: layout))).GroupBy(static row => row.Layout).IterM(sheet => {
            MaterialPlacement placement = sheet.Key.Placement;
            Seq<(GeometryBase Shape, Option<Guid> Owner)> shapes = toSeq(sheet).Filter(static row => row.Owner.IsSome || row.Piece.Sheet != Guid.Empty)
                .Map(static row => (row.Piece.Geometry, row.Owner)).Strict();
            return shapes.ForAll(static row => row.Owner.IsNone) ? unitIO : Target switch {
                RhinoDoc document => (
                    from reached in IO.lift(Fault.Unless(shapes.ForAll(static row => row.Shape is not InstanceReferenceGeometry), RhinoReason.Unsupported,
                        (typeof(InstanceReferenceGeometry), placement.Shape)))
                    from laid in placement.Laid(document, None, ModelPart.Channel(placement), shapes.Map(static row => (row.Shape, Transform.Identity)).Strict())
                    from assigned in shapes.Zip(laid, static (row, placed) => row.Owner.Map(owner => (Owner: owner, Placed: placed))).Somes().Strict()
                        .IterM(row => Calls.Of(() => document.Objects.FindId(row.Owner)).Bind(row.Placed.Assign))
                    select unit).Bracket(),
                File3dm => IO.fail<Unit>(Fault.Of(RhinoReason.Unsupported, (typeof(File3dm), placement.Shape))),
            };
        });

    // --- [MATERIALS]

    private IO<BakeResources> Dressed(RhinoDoc doc, PartMaterial wanted) {
        return wanted.Appearance is StoredMaterial { Content: var stored } && stored.DocumentOwner?.RuntimeSerialNumber == doc.RuntimeSerialNumber
            ? Indexed(stored, None)
            : from held in IO.lift(() => Prior.Materials.Find(row => BakeRecord.Named(row, wanted.Name)).Bind(row => Optional(doc.RenderMaterials.Find(row.Id))
                  .Map(live => (Row: row, Live: live, Fate: Fate(Edited, edited: BakedContent.Of(live) != row.Stored, same: false)))))
              from content in held.Match(
                  Some: found => found.Fate switch {
                      BakeFate.Kept or BakeFate.LeftAlone => IO.pure(found.Live),
                      BakeFate.Written => Brought(found.Live) >> IO.lift(() => Conversions.Required(doc.RenderMaterials.Find(found.Row.Id), subject: wanted.Name)),
                      BakeFate.Detached => Made(),
                  },
                  None: Made)
              from indexed in Indexed(content, held.Filter(static found => found.Fate is BakeFate.LeftAlone).Map(static found => found.Row)
                  || Some(new BakeRecord.Resource(wanted.Name, content.Id, Guid.Empty, BakedContent.Of(content))))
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
                    Materials = Materials.AddOrUpdate(wanted.Name, (content, index)),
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
            return pieces.ForAll(static piece => piece.Part.Faces.IsEmpty && piece.Part.Layout.IsNone) ? IO.pure(members) :
                from placed in ObjectEdits.Add(doc, members)
                from painted in Painted(placed.Zip(pieces, static (id, piece) => (id, piece.Part)).Strict())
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
