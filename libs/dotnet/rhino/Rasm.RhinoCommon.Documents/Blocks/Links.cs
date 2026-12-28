using System.ComponentModel;
using System.Drawing;
using QuikGraph;
using Rasm.Storage.Files;
using Rasm.RhinoCommon.Documents.Attachments;
using Rasm.RhinoCommon.Documents.Tables;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Files;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.Traversals;
using Rhino;
using Rhino.ApplicationSettings;
using Rhino.DocObjects;
using Rhino.FileIO;

namespace Rasm.RhinoCommon.Documents.Blocks;

// --- [TYPES] ---------------------------------------------------------------------------

public closed record LinkedModel {
    public sealed record Opened(uint Document) : LinkedModel;

    public sealed record Stored(FilePath Path) : LinkedModel;

    public sealed record Missing(Guid Definition) : LinkedModel;
}

public sealed record DefinitionLink(
    LinkedModel Source, LinkedModel Target, Guid Definition, string Name, UnitSystem UnitSystem, Option<InstanceDefinitionArchiveFileStatus> Status) : IEdge<LinkedModel> {
    public bool Outdated => Status.Exists(static status => status.Outdated);
}

public sealed record LinkClosure(
    LinkedModel Root, ArrayBidirectionalGraph<LinkedModel, DefinitionLink> Graph,
    HashMap<LinkedModel, Fin<(LengthUnit Unit, Option<string> Log, Seq<DefinitionLink> Links)>> Readings) {
    public Seq<(DefinitionLink Link, Error Error)> Broken
        => toSeq(Graph.Edges).Choose(edge => Readings[edge.Target].Match(
            Succ: static _ => Option<(DefinitionLink Link, Error Error)>.None, Fail: error => Some((Link: edge, Error: error))));

    public Seq<DefinitionLink> Stale => toSeq(Graph.Edges).Filter(static edge => edge.Outdated);

    public Seq<(DefinitionLink Link, LengthUnit FileUnit)> Mismatched
        => from edge in toSeq(Graph.Edges)
           from reading in Readings[edge.Target].ToSeq()
           where !LengthUnit.IsKnownLengthUnit(edge.UnitSystem, out LengthUnit held) || held != reading.Unit
           select (Link: edge, FileUnit: reading.Unit);
}

[Description("What a layer of a linked file is drawn with, as the file states it or as the model holds it now")]
public sealed record LinkedLayer(
    Guid Id,
    Color Color,
    Option<Color> PlotColor,
    double PlotWeightMillimeters,
    Option<Guid> RenderMaterialId,
    Option<string> LinetypeName,
    Option<string> SectionStyleName,
    int LinetypeIndex,
    bool Visible,
    bool Locked,
    bool ModelVisible,
    bool PersistentVisibility,
    bool VisibleInNewDetails);

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Links {

    // --- [CLOSURE]

    public static IO<LinkClosure> Closure(LinkedModel root)
        => GraphSearch.Reach([root], Read, static (_, reading) => reading.Links.Map(static edge => edge.Target))
            .Map(reached => new LinkClosure(root, reached.Vertices.ToBidirectionalGraph(vertex =>
                reached.Readings[vertex].ToSeq().Bind(static reading => reading.Links)).ToArrayBidirectionalGraph(), reached.Readings));

    private static IO<(LengthUnit Unit, Option<string> Log, Seq<DefinitionLink> Links)> Read(LinkedModel model)
        => model switch {
            LinkedModel.Opened { Document: var serial } => IO.lift(() => Conversions.Required(RhinoDoc.FromRuntimeSerialNumber(serial), subject: serial))
                .Bind(doc => Definitions.Live(doc)
                    .Map(definitions => (Unit: doc.ModelUnits, Log: Option<string>.None, Links: Linked(model, doc.SavedFile, doc.FindFile, definitions)))
                    .Bracket())
                .OnMainThread,
            LinkedModel.Stored { Path: var path } => Archives.Use(
                path,
                read => IO.lift(() => (Unit: read.Model.Settings.ModelUnits, read.Log, Links: Linked(model, Some(path), FileSettings.FindFile, read.Model.AllInstanceDefinitions))),
                Some((Tables: File3dm.TableTypeFilter.InstanceDefinition | File3dm.TableTypeFilter.Settings, Objects: File3dm.ObjectTypeFilter.InstanceReference))),
            LinkedModel.Missing { Definition: var id } => IO.fail<(LengthUnit Unit, Option<string> Log, Seq<DefinitionLink> Links)>(Fault.Of(RhinoReason.Missing, id)),
        };

    private static Seq<DefinitionLink> Linked(
        LinkedModel source, Option<FilePath> holder, Func<string, string?> find, System.Collections.Generic.IEnumerable<InstanceDefinitionGeometry> definitions)
        => Conversions.Rows(definitions).Filter(static definition => definition.IsLinkedType && !definition.IsReference)
            .Map(definition => {
                Option<string> full = Conversions.Present(definition.SourceArchive);
                Option<string> relative = Conversions.Present(definition.SourceArchiveRelativePath);
                Option<FilePath> resolved = References.Resolve(full, relative, holder, Some(find))
                    || References.Candidates(full, relative, holder).Head;
                return new DefinitionLink(source,
                    resolved.Match<LinkedModel>(Some: static path => new LinkedModel.Stored(path), None: () => new LinkedModel.Missing(definition.Id)),
                    definition.Id, definition.Name, definition.UnitSystem, Optional(definition as InstanceDefinition).Map(static row => row.ArchiveFileStatus));
            }).Strict();

    // --- [AUTHORING]

    public static IO<Guid> CreateFromFile(
        RhinoDoc doc, PlannedDefinition.FromFile source, InstanceDefinitionNameConflictResolution conflict = InstanceDefinitionNameConflictResolution.KeepCurrent)
        => Commits.Write(doc,
            (from valid in IO.lift(() =>
                 (Fault.Unless(ModelComponent.IsValidComponentName(source.Metadata.Name), RhinoReason.Unqualified, source.Metadata.Name),
                  Conversions.Known(source.Update),
                  Conversions.Known(source.Layers),
                  Conversions.Known(conflict))
                     .Apply((_, _, _, _) => unit).As())
             from held in Definitions.Find(doc, source.Metadata.Name)
             from made in Load(doc, source, held, conflict)
             select made.Id).Bracket());

    internal static IO<InstanceDefinition> Load(
        RhinoDoc doc, PlannedDefinition.FromFile source, Option<InstanceDefinition> replaced, InstanceDefinitionNameConflictResolution conflict)
        => from existing in source.Path.Existing
           let metadata = source.Metadata
           from made in Definitions.Defined(doc, replaced, IO.lift(() => Conversions.Present(doc.InstanceDefinitions.CreateFromFile(
                   existing, metadata.Name, Conversions.Unset(metadata.Description), Conversions.Unset(metadata.Url), Conversions.Unset(metadata.UrlDescription),
                   source.Update, source.Layers, conflict, source.SkipNested))
               .ToFin(Fault.Of(RhinoReason.Declined, source.Path))), source.Path)
           from pointed in when(made.IsLinkedType && made.HasRelativePath != source.Relative, Relink(doc, made, source.Path, source.Update, source.Layers, source.Relative)).As()
           select made;

    public static IO<Unit> Update(RhinoDoc doc, Guid definition, FilePath path, bool updateNested = true)
        => Definitions.Edit(doc, definition, local => path.Existing.Bind(existing => Resourced(doc, local,
            Calls.Accepted(() => doc.InstanceDefinitions.UpdateLinkedInstanceDefinition(local.Index, existing, updateNested, quiet: true)))));

    public static IO<Unit> RelinkArchive(
        RhinoDoc doc, Guid definition, FilePath path, InstanceDefinitionUpdateType type, InstanceDefinitionLayerStyle style, bool relative, bool refresh = true)
        => Definitions.Edit(doc, definition, local => Relink(doc, local, path, type, style, relative)
            >> when(refresh, Calls.Accepted(() => doc.InstanceDefinitions.RefreshLinkedBlock(local))).As());

    [Description("Makes a linked block one of the model's own. What instances keep for its pieces stays with them")]
    public static IO<Unit> Own(RhinoDoc doc, Guid definition)
        => Definitions.Edit(doc, definition, local =>
            from names in PlacedRecord.Load(() => [local]) >> IO.lift(() => PlacedRecord.Names(local)).OnMainThread
            from freed in Own(doc, local)
            from named in Definitions.EditMembers(doc, definition, member => names[member.Id] == member.Id ? [] : [PlacedRecord.Name.Save<ObjectAttributes>(names[member.Id])])
            select named);

    internal static IO<Unit> Own(RhinoDoc doc, InstanceDefinition row)
        => Resourced(doc, row, Calls.Accepted(() => doc.InstanceDefinitions.DestroySourceArchive(row, quiet: true)));

    public static unsafe IO<Guid> CopyLinkedReference(RhinoDoc doc, Guid definition, Option<string> name = default, bool update = true)
        => Native.Available
            ? Commits.Write(doc, EditTransaction.Created(
                IO.lift(() => Native.Value<Guid>(definition, copy => Native.Sent(name, text =>
                    DocumentNative.rhino_block_linked_copy(doc.RuntimeSerialNumber, definition, text, update, copy)))),
                made => Definitions.Remove(doc, made, Prune.Delete, deleteReferences: true)))
            : IO.fail<Guid>(Native.Unavailable);

    public static unsafe IO<Unit> Keep(RhinoDoc doc, Guid definition, Option<string> name = default)
        => Native.Available
            ? Commits.Write(doc,
                IO.lift(() => Native.Value<Unit>(definition, _ => Native.Sent(name, text =>
                    DocumentNative.rhino_block_promote(doc.RuntimeSerialNumber, definition, text)))))
            : IO.fail<Unit>(Native.Unavailable);

    // --- [UPDATES]

    [Description("""
        Finds each linked file that moved, beside the document or in Rhino's search paths, stores its path relative or whole as asked, and loads each file that changed.
        Answers the blocks it wrote. One file it cannot find or read refuses all of it
        """)]
    public static IO<Seq<Guid>> Update(RhinoDoc doc, bool find = true, HostSetting relative = HostSetting.Kept, bool reload = true)
        => (from definitions in Definitions.Live(doc)
            let linked = definitions.Filter(static row => row.IsLinkedType && !row.IsReference).Strict()
            from written in Commits.Write(doc, linked.MapM(definition => Repaired(doc, definition, find, relative, reload).Map(wrote => Conversions.Present(wrote, definition.Id))))
            select written.Somes().Strict()).Bracket().OnMainThread;

    private static IO<bool> Repaired(RhinoDoc doc, InstanceDefinition definition, bool find, HostSetting relative, bool reload)
        => from beside in IO.lift(() => relative.Apply(definition.HasRelativePath, static kept => kept))
           from pointed in IO.lift(() => beside != definition.HasRelativePath
               || (find && !(Path.IsPathFullyQualified(definition.SourceArchive ?? "") && File.Exists(definition.SourceArchive))))
           from stored in when(pointed, IO.lift(() => References.Resolve(Conversions.Present(definition.SourceArchive), Conversions.Present(definition.SourceArchiveRelativePath),
                       doc.SavedFile, Conversions.Present<Func<string, string?>>(find, doc.FindFile)).ToFin(Fault.Of(RhinoReason.Missing, definition.Id)))
               .Bind(file => Relink(doc, definition, file, definition.UpdateType, definition.LayerStyle, beside))).As()
           from status in IO.lift(() => reload ? definition.ArchiveFileStatus : InstanceDefinitionArchiveFileStatus.LinkedFileIsUpToDate)
           from loaded in status switch {
               InstanceDefinitionArchiveFileStatus.LinkedFileNotFound => IO.fail<Unit>(Fault.Of(RhinoReason.Missing, definition.SourceArchive)),
               InstanceDefinitionArchiveFileStatus.LinkedFileNotReadable => IO.fail<Unit>(Fault.Of(RhinoReason.Unreadable, definition.SourceArchive)),
               _ => when(status.Outdated, Calls.Accepted(() => doc.InstanceDefinitions.RefreshLinkedBlock(definition))).As(),
           }
           select pointed || status.Outdated;

    internal static IO<Unit> Relink(RhinoDoc doc, InstanceDefinition definition, FilePath path, InstanceDefinitionUpdateType type, InstanceDefinitionLayerStyle style, bool relative)
        => Resourced(doc, definition, Pointed(doc, definition.Index, path, type, style, relative));

    private static IO<Unit> Pointed(RhinoDoc doc, int index, FilePath path, InstanceDefinitionUpdateType type, InstanceDefinitionLayerStyle style, bool relative)
        => (from beside in IO.lift(() => Beside(doc, path, relative))
            from reference in use(Calls.Of(() => beside.Match(
                Some: stored => FileReference.CreateFromFullAndRelativePaths(path.To(), stored),
                None: () => FileReference.CreateFromFullPath(path.To()))))
            from modified in Calls.Accepted(() => doc.InstanceDefinitions.ModifySourceArchive(index, reference, type, style, quiet: true))
            select modified).Bracket();

    internal static Fin<Option<string>> Beside(RhinoDoc doc, FilePath path, bool relative)
        => Conversions.Present(relative, path).Traverse(file => doc.SavedFile.Map(held => Path.GetRelativePath(held.Folder, file.To())).Filter(static beside => !Path.IsPathRooted(beside))
            .ToFin(Fault.Of(RhinoReason.Unqualified, (doc.Name, path)))).As();

    internal static IO<T> Resourced<T>(RhinoDoc doc, InstanceDefinition row, IO<T> write) {
        (int index, bool linked, string archive, InstanceDefinitionUpdateType type, InstanceDefinitionLayerStyle style, bool relative) =
            (row.Index, row.IsLinkedType, row.SourceArchive, row.UpdateType, row.LayerStyle, row.HasRelativePath);
        return EditTransaction.Recorded(write, _ => Definitions.At(doc, index).Bind(live => (linked, live.IsLinkedType) switch {
            (true, _) => IO.lift(() => FilePath.From(archive)).Bind(path => Pointed(doc, index, path, type, style, relative))
                >> Calls.Accepted(() => doc.InstanceDefinitions.RefreshLinkedBlock(live)),
            (false, true) => Calls.Accepted(() => doc.InstanceDefinitions.DestroySourceArchive(live, quiet: true)),
            (false, false) => unitIO,
        }));
    }

    // --- [LAYERS]

    public static unsafe IO<Seq<(LinkedLayer Authored, LinkedLayer Current)>> Layers(RhinoDoc doc, Guid definition, Seq<Guid> nested = default)
        => IO.lift(() => Native.Refusing(refused => Native.Pinned(nested, ids => Native.Rows<rhino_linked_layer, (LinkedLayer Authored, LinkedLayer Current)>(
            definition, static row => (Settings(row.id, row.reference_file), Settings(row.id, row.current)), rows => DocumentNative.rhino_block_linked_layers_read(
                doc.RuntimeSerialNumber, definition, ids, (nuint)nested.Count, *rows, refused))))).OnMainThread;

    private static LinkedLayer Settings(Guid id, rhino_layer_settings row)
        => new(
            id,
            Native.Argb(row.color),
            row.has_plot_color ? Some(Native.Argb(row.plot_color)) : None,
            row.plot_weight_mm,
            Conversions.Present(row.render_material_id),
            Conversions.Present(Native.Text(row.linetype_name)),
            Conversions.Present(Native.Text(row.section_style_name)),
            row.linetype_index,
            row.visible,
            row.locked,
            row.model_visible,
            row.persistent_visibility,
            row.new_detail_on);

    public static IO<Seq<Guid>> Reset(RhinoDoc doc, Guid definition, Seq<Guid> nested = default, Option<Seq<Guid>> layers = default)
        => (from owner in Definitions.Local(doc, definition)
            from linked in IO.lift(Fault.Unless(owner.IsLinkedType, RhinoReason.Unsupported, definition))
            from current in Layers(doc, definition, nested)
            let byId = toHashMap(current.Map(static layer => (layer.Current.Id, layer)))
            from selected in IO.lift(layers.Match(
                Some: ids => ids.Distinct().Traverse(id => byId.Find(id).ToFin(Fault.Of(RhinoReason.Missing, id))).As(),
                None: () => current))
            let changed = selected.Filter(static layer => layer.Authored with { LinetypeIndex = layer.Current.LinetypeIndex } != layer.Current).Strict()
            let active = doc.Layers.CurrentLayer.Id
            from shown in IO.lift(Calls.Each(changed, (layer, index) => Fault.Unless(layer.Authored.Visible || active != layer.Current.Id, RhinoReason.Declined, layer.Current.Id, index)))
            from written in Commits.Write(doc, changed.MapM(layer => ResetSteps(doc, layer.Authored)
                .Bind(steps => Tables.Layers.Table.Put(doc, layer.Current.Id, steps).Map(static row => row.Id))))
            select written).Bracket().OnMainThread;

    private static IO<Seq<Step<Layer>>> ResetSteps(RhinoDoc doc, LinkedLayer authored)
        => from linetype in authored.LinetypeName.Bind(LinetypeRef.FromName).Match(
               Some: reference => reference switch {
                   ComponentRef<Linetype> address => Linetypes.Table.TryFind(doc, address)
                       .Map(found => found.Map(held => LayerSteps.Linetype(doc, new ComponentRef<Linetype>(held.Id)))),
                   BuiltInLinetype => IO.pure(Some(LayerSteps.Linetype(doc, reference))),
                   Linetype => IO.pure(Option<Step<Layer>>.None),
               },
               None: () => IO.pure(authored.LinetypeIndex < 0 ? LinetypeRef.FromHost(authored.LinetypeIndex).Map(builtIn => LayerSteps.Linetype(doc, builtIn)) : None))
           from section in authored.SectionStyleName.Match(
               Some: name => SectionStyles.Table.TryFind(doc, name)
                   .Map(found => found.Map(row => LayerSteps.SectionStyle(doc, Some<ComponentRef<SectionStyle>>(row.Id)))),
               None: () => IO.pure(Some(LayerSteps.SectionStyle(doc, None))))
           let material = authored.RenderMaterialId.Match(
               Some: id => doc.RenderMaterials.Find(id) is not null ? Some(LayerSteps.Material(doc, Some(id))) : None,
               None: () => Some(LayerSteps.Material(doc, None)))
           select Seq(
               Step.Set(static (Layer row) => row.Color, authored.Color),
               LayerSteps.PlotColor(authored.PlotColor),
               Step.Set(static (Layer row) => row.PlotWeight, authored.PlotWeightMillimeters),
               LayerSteps.Visible(authored.Visible, persistent: authored.PersistentVisibility == authored.Visible),
               LayerSteps.Locked(authored.Locked),
               LayerSteps.ModelVisible(Some(authored.ModelVisible)),
               Step.Set(static (Layer row) => row.PerViewportIsVisibleInNewDetails, authored.VisibleInNewDetails))
               + linetype.ToSeq()
               + section.ToSeq()
               + material.ToSeq();
}
