using System.Drawing;
using QuikGraph;
using Rasm.Storage.Files;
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

[SmartEnum]
public sealed partial class PathStyle {
    public static readonly PathStyle Absolute = new(static (_, _) => Option<string>.None);
    public static readonly PathStyle Relative = new(static (doc, path) =>
        Conversions.Present(doc.Path).Bind(static held => Optional(Path.GetDirectoryName(held))).Filter(static folder => Path.IsPathFullyQualified(folder))
            .Map(folder => Path.GetRelativePath(folder, path.To())).Filter(static relative => !Path.IsPathRooted(relative))
            .ToFin(Fault.Of(RhinoReason.Unqualified, (doc.Name, path))).Map(static relative => Some(relative)));

    [UseDelegateFromConstructor]
    internal partial Fin<Option<string>> Beside(RhinoDoc doc, FilePath path);

    public static PathStyle Of(InstanceDefinitionGeometry definition) => Conversions.Present(definition.SourceArchiveRelativePath).IsSome ? Relative : Absolute;
}

public closed record LinkRepair {
    public sealed record Find : LinkRepair;

    public sealed record Store(PathStyle Style) : LinkRepair;

    public sealed record Reload : LinkRepair;
}

public sealed record DefinitionLink : IEdge<LinkedModel> {
    public LinkedModel Source { get; }

    public LinkedModel Target { get; }

    public Guid Definition { get; }

    public string Name { get; }

    public UnitSystem UnitSystem { get; }

    public Option<InstanceDefinitionArchiveFileStatus> Status { get; }

    internal DefinitionLink(LinkedModel source, LinkedModel target, InstanceDefinitionGeometry definition)
        => (Source, Target, Definition, Name, UnitSystem, Status) = (source, target, definition.Id, definition.Name, definition.UnitSystem,
            Optional(definition as InstanceDefinition).Map(static row => row.ArchiveFileStatus));

    public bool Outdated => Status.Exists(static status => status.Outdated);
}

public sealed record LinkReading(LengthUnit Unit, Option<string> Log, Seq<DefinitionLink> Links);

public sealed record LinkClosure(LinkedModel Root, ArrayBidirectionalGraph<LinkedModel, DefinitionLink> Graph, HashMap<LinkedModel, Fin<LinkReading>> Readings) {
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

public sealed record ReferencedLayerState(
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

public sealed record LinkedLayer(Guid Id, ReferencedLayerState Authored, ReferencedLayerState Current);

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Links {

    // --- [CLOSURE]

    public static IO<LinkClosure> Closure(LinkedModel root)
        => GraphSearch.Reach([root], Read, static (_, reading) => reading.Links.Map(static edge => edge.Target))
            .Map(reached => new LinkClosure(root, reached.Vertices.ToBidirectionalGraph(vertex =>
                reached.Readings[vertex].ToSeq().Bind(static reading => reading.Links)).ToArrayBidirectionalGraph(), reached.Readings));

    private static IO<LinkReading> Read(LinkedModel model)
        => model switch {
            LinkedModel.Opened { Document: var serial } => IO.lift(() => Conversions.Required(RhinoDoc.FromRuntimeSerialNumber(serial), subject: serial))
                .Bind(doc => Definitions.Live(doc)
                    .Map(definitions => new LinkReading(doc.ModelUnits, None,
                        Linked(model, Conversions.Present(doc.Path).Bind(static path => FilePath.From(path).ToOption()), doc.FindFile, definitions)))
                    .Bracket())
                .OnMainThread,
            LinkedModel.Stored { Path: var path } => Archives.Use(
                path,
                read => IO.lift(() => new LinkReading(read.Model.Settings.ModelUnits, read.Log, Linked(model, Some(path), FileSettings.FindFile, read.Model.AllInstanceDefinitions))),
                Some((Tables: File3dm.TableTypeFilter.InstanceDefinition | File3dm.TableTypeFilter.Settings, Objects: File3dm.ObjectTypeFilter.InstanceReference))),
            LinkedModel.Missing { Definition: var id } => IO.fail<LinkReading>(Fault.Of(RhinoReason.Missing, id)),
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
                    definition);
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
           from pointed in when(made.IsLinkedType && PathStyle.Of(made) != source.Paths, Relink(doc, made, source.Path, source.Update, source.Layers, source.Paths)).As()
           select made;

    public static IO<Unit> Update(RhinoDoc doc, Guid definition, FilePath path, bool updateNested = true)
        => Definitions.Edit(doc, definition, local => path.Existing.Bind(existing => Resourced(doc, local,
            Calls.Accepted(() => doc.InstanceDefinitions.UpdateLinkedInstanceDefinition(local.Index, existing, updateNested, quiet: true)))));

    public static IO<Unit> RelinkArchive(
        RhinoDoc doc, Guid definition, FilePath path, InstanceDefinitionUpdateType type, InstanceDefinitionLayerStyle style, PathStyle paths, bool refresh = true)
        => Definitions.Edit(doc, definition, local => Relink(doc, local, path, type, style, paths)
            >> when(refresh, Calls.Accepted(() => doc.InstanceDefinitions.RefreshLinkedBlock(local))).As());

    public static IO<Unit> Own(RhinoDoc doc, Guid definition) => Definitions.Edit(doc, definition, local => Own(doc, local));

    internal static IO<Unit> Own(RhinoDoc doc, InstanceDefinition row)
        => Resourced(doc, row, Calls.Accepted(() => doc.InstanceDefinitions.DestroySourceArchive(row, quiet: true)));

    public static unsafe IO<Guid> CopyLinkedReference(RhinoDoc doc, Guid definition, Option<string> name = default, bool update = true)
        => Native.Available
            ? Commits.Write(doc, EditTransaction.Created(
                IO.lift(() => Native.Value<Guid>(definition, copied => name.Match(
                    Some: held => Native.Sent(held, text => DocumentNative.rhino_block_copy_linked_reference(doc.RuntimeSerialNumber, definition, &text, update, copied)),
                    None: () => DocumentNative.rhino_block_copy_linked_reference(doc.RuntimeSerialNumber, definition, name: null, update, copied)))),
                made => Definitions.Remove(doc, made, Prune.Delete, deleteReferences: true)))
            : IO.fail<Guid>(Native.Unavailable);

    public static unsafe IO<Unit> Keep(RhinoDoc doc, Guid definition, Option<string> name = default)
        => Native.Available
            ? Commits.Write(doc,
                IO.lift(() => Native.Value<byte>(definition, _ => name.Match(
                    Some: held => Native.Sent(held, text => DocumentNative.rhino_block_keep(doc.RuntimeSerialNumber, definition, &text)),
                    None: () => DocumentNative.rhino_block_keep(doc.RuntimeSerialNumber, definition, name: null))))).Map(static _ => unit)
            : IO.fail<Unit>(Native.Unavailable);

    // --- [UPDATES]

    public static IO<Seq<Guid>> Update(RhinoDoc doc, Seq<LinkRepair> repairs)
        => (from definitions in Definitions.Live(doc)
            let linked = definitions.Filter(static row => row.IsLinkedType && !row.IsReference).Strict()
            from written in Commits.Write(doc, linked.MapM(definition => repairs.MapM(repair => Repaired(doc, definition, repair))
                .Map(writes => Conversions.Present(writes.Exists(static wrote => wrote), definition.Id))))
            select written.Somes().Strict()).Bracket().OnMainThread;

    private static IO<bool> Repaired(RhinoDoc doc, InstanceDefinition definition, LinkRepair repair) {
        Option<FilePath> holder = Conversions.Present(doc.Path).Bind(static path => FilePath.From(path).ToOption());

        IO<bool> Stored(Option<FilePath> path, PathStyle style)
            => IO.lift(path.ToFin(Fault.Of(RhinoReason.Missing, definition.Id)))
                .Bind(file => Relink(doc, definition, file, definition.UpdateType, definition.LayerStyle, style)).Map(static _ => true);

        return repair switch {
            LinkRepair.Find when !string.IsNullOrWhiteSpace(definition.SourceArchive)
                && Path.IsPathFullyQualified(definition.SourceArchive) && File.Exists(definition.SourceArchive) => IO.pure(value: false),
            LinkRepair.Find => Stored(
                References.Resolve(Conversions.Present(definition.SourceArchive), Conversions.Present(definition.SourceArchiveRelativePath), holder, Some<Func<string, string?>>(doc.FindFile)),
                PathStyle.Of(definition)),
            LinkRepair.Store store when store.Style == PathStyle.Of(definition) => IO.pure(value: false),
            LinkRepair.Store store => Stored(
                References.Resolve(Conversions.Present(definition.SourceArchive), Conversions.Present(definition.SourceArchiveRelativePath), holder),
                store.Style),
            LinkRepair.Reload => definition.ArchiveFileStatus switch {
                InstanceDefinitionArchiveFileStatus.LinkedFileNotFound => IO.fail<bool>(Fault.Of(RhinoReason.Missing, definition.SourceArchive)),
                InstanceDefinitionArchiveFileStatus.LinkedFileNotReadable => IO.fail<bool>(Fault.Of(RhinoReason.Unreadable, definition.SourceArchive)),
                var status when status.Outdated => Calls.Accepted(() => doc.InstanceDefinitions.RefreshLinkedBlock(definition)).Map(static _ => true),
                _ => IO.pure(value: false),
            },
        };
    }

    internal static IO<Unit> Relink(RhinoDoc doc, InstanceDefinition definition, FilePath path, InstanceDefinitionUpdateType type, InstanceDefinitionLayerStyle style, PathStyle paths)
        => Resourced(doc, definition, Pointed(doc, definition.Index, path, type, style, paths));

    private static IO<Unit> Pointed(RhinoDoc doc, int index, FilePath path, InstanceDefinitionUpdateType type, InstanceDefinitionLayerStyle style, PathStyle paths)
        => (from beside in IO.lift(() => paths.Beside(doc, path))
            from reference in use(Calls.Of(() => beside.Match(
                Some: relative => FileReference.CreateFromFullAndRelativePaths(path.To(), relative),
                None: () => FileReference.CreateFromFullPath(path.To()))))
            from modified in Calls.Accepted(() => doc.InstanceDefinitions.ModifySourceArchive(index, reference, type, style, quiet: true))
            select modified).Bracket();

    internal static IO<T> Resourced<T>(RhinoDoc doc, InstanceDefinition row, IO<T> write) {
        (int index, bool linked, string archive, InstanceDefinitionUpdateType type, InstanceDefinitionLayerStyle style, PathStyle paths) =
            (row.Index, row.IsLinkedType, row.SourceArchive, row.UpdateType, row.LayerStyle, PathStyle.Of(row));
        return EditTransaction.Recorded(write, _ => Definitions.At(doc, index).Bind(live => (linked, live.IsLinkedType) switch {
            (true, _) => IO.lift(() => FilePath.From(archive)).Bind(path => Pointed(doc, index, path, type, style, paths))
                >> Calls.Accepted(() => doc.InstanceDefinitions.RefreshLinkedBlock(live)),
            (false, true) => Calls.Accepted(() => doc.InstanceDefinitions.DestroySourceArchive(live, quiet: true)),
            (false, false) => unitIO,
        }));
    }

    // --- [LAYERS]

    public static unsafe IO<Seq<LinkedLayer>> Layers(RhinoDoc doc, Guid definition, Seq<Guid> nested = default)
        => IO.lift(() => Native.Pinned(nested, ids => Native.Rows<rhino_linked_layer, LinkedLayer>(
            definition, static row => new LinkedLayer(row.id, Look(row.authored), Look(row.current)), rows => DocumentNative.rhino_linked_layers_read(
                doc.RuntimeSerialNumber, definition, ids, (nuint)nested.Count, *rows)))).OnMainThread;

    private static ReferencedLayerState Look(rhino_layer_look row)
        => new(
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
            let byId = toHashMap(current.Map(static layer => (layer.Id, layer)))
            from selected in IO.lift(layers.Match(
                Some: ids => ids.Distinct().Traverse(id => byId.Find(id).ToFin(Fault.Of(RhinoReason.Missing, id))).As(),
                None: () => current))
            let changed = selected.Filter(static layer => layer.Authored with { LinetypeIndex = layer.Current.LinetypeIndex } != layer.Current).Strict()
            let active = doc.Layers.CurrentLayer.Id
            from shown in IO.lift(Calls.Each(changed, (layer, index) => Fault.Unless(layer.Authored.Visible || active != layer.Id, RhinoReason.Declined, layer.Id, index)))
            from written in Commits.Write(doc, changed.MapM(layer => ResetSteps(doc, layer.Authored)
                .Bind(steps => Tables.Layers.Table.Put(doc, layer.Id, steps).Map(static row => row.Id))))
            select written).Bracket().OnMainThread;

    private static IO<Seq<Step<Layer>>> ResetSteps(RhinoDoc doc, ReferencedLayerState authored)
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
               LayerSteps.Color(authored.Color),
               LayerSteps.PlotColor(authored.PlotColor),
               LayerSteps.PlotWeight(PlotWeight.FromHost(authored.PlotWeightMillimeters)),
               LayerSteps.Visible(authored.Visible, persistent: authored.PersistentVisibility == authored.Visible),
               LayerSteps.Locked(authored.Locked),
               LayerSteps.ModelVisible(Some(authored.ModelVisible)),
               LayerSteps.VisibleInNewDetails(authored.VisibleInNewDetails))
               + linetype.ToSeq()
               + section.ToSeq()
               + material.ToSeq();
}
