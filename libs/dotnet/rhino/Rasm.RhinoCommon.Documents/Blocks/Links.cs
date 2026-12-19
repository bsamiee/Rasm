using System.Drawing;
using QuikGraph;
using Rasm.Data.Files;
using Rasm.RhinoCommon.Documents.Annotation.Styles;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Files;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Tables;
using Rasm.Traversals;
using Rhino;
using Rhino.ApplicationSettings;
using Rhino.DocObjects;
using Rhino.FileIO;

namespace Rasm.RhinoCommon.Documents.Blocks;

// --- [MODELS] --------------------------------------------------------------------------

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

    // --- [VALUES]

    internal DefinitionLink(LinkedModel source, LinkedModel target, InstanceDefinitionGeometry definition)
        => (Source, Target, Definition, Name, UnitSystem, Status) = (source, target, definition.Id, definition.Name, definition.UnitSystem,
            Optional(definition as InstanceDefinition).Map(static row => row.ArchiveFileStatus));

    public LinkedModel Source { get; }

    public LinkedModel Target { get; }

    public Guid Definition { get; }

    public string Name { get; }

    public UnitSystem UnitSystem { get; }

    public Option<InstanceDefinitionArchiveFileStatus> Status { get; }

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
    bool VisibleInNewDetails) {
    public bool Matches(ReferencedLayerState other)
        => Conversions.Same(Color, other.Color)
            && PlotColor.Match(Some: left => other.PlotColor.Exists(right => Conversions.Same(left, right)), None: () => other.PlotColor.IsNone)
            && PlotWeightMillimeters == other.PlotWeightMillimeters
            && RenderMaterialId == other.RenderMaterialId
            && LinetypeName == other.LinetypeName
            && SectionStyleName == other.SectionStyleName
            && Visible == other.Visible
            && Locked == other.Locked
            && ModelVisible == other.ModelVisible
            && PersistentVisibility == other.PersistentVisibility
            && VisibleInNewDetails == other.VisibleInNewDetails;
}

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
                    .Map(definitions => new LinkReading(doc.ModelUnits, None, Linked(model, Conversions.Present(doc.Path), doc.FindFile, definitions)))
                    .Bracket())
                .OnMainThread,
            LinkedModel.Stored { Path: var path } => Archives.Use(
                new ArchiveSource.Located(path) {
                    Filter = Some((Tables: File3dm.TableTypeFilter.InstanceDefinition | File3dm.TableTypeFilter.Settings, Objects: File3dm.ObjectTypeFilter.InstanceReference)),
                },
                read => IO.lift(() => new LinkReading(read.Model.Settings.ModelUnits, read.Log, Linked(model, Some(path.To()), FileSettings.FindFile, read.Model.AllInstanceDefinitions)))),
            LinkedModel.Missing { Definition: var id } => IO.fail<LinkReading>(Fault.Of(RhinoReason.Missing, id)),
        };

    private static Seq<DefinitionLink> Linked(
        LinkedModel source, Option<string> holder, Func<string, string> find, System.Collections.Generic.IEnumerable<InstanceDefinitionGeometry> definitions)
        => Conversions.Rows(definitions).Filter(static definition => definition.IsLinkedType && !definition.IsReference)
            .Map(definition => (Definition: definition, Recorded: Recorded(holder, definition)))
            .Map(row => new DefinitionLink(source,
                (Resolved(row.Recorded, find, row.Definition) || row.Recorded.Head)
                    .Match<LinkedModel>(Some: static path => new LinkedModel.Stored(path), None: () => new LinkedModel.Missing(row.Definition.Id)),
                row.Definition)).Strict();

    private static Seq<FilePath> Recorded(Option<string> holder, InstanceDefinitionGeometry definition)
        => Seq(
                ResolveSourcePath(holder, definition.SourceArchive),
                ResolveSourcePath(holder, definition.SourceArchiveRelativePath))
            .Somes()
            .Choose(static path => FilePath.From(path).ToOption())
            .Distinct()
            .Strict();

    private static Option<string> ResolveSourcePath(Option<string> holder, string? raw)
        => Conversions.Present(raw).Bind(value => {
            string normalized = value.Replace('\\', Path.DirectorySeparatorChar);
            return Path.IsPathFullyQualified(normalized)
                ? Some(normalized)
                : holder.Bind(static file => Optional(Path.GetDirectoryName(file)))
                    .Filter(static folder => Path.IsPathFullyQualified(folder))
                    .Map(folder => Path.GetFullPath(normalized, folder));
        });

    private static Option<FilePath> Resolved(Seq<FilePath> recorded, Func<string, string> find, InstanceDefinitionGeometry definition)
        => recorded.Find(static path => File.Exists(path.To()))
            || (Conversions.Present(definition.SourceArchive) || Conversions.Present(definition.SourceArchiveRelativePath))
                .Bind(path => Conversions.Present(find(Path.GetFileName(path.Replace('\\', Path.DirectorySeparatorChar)))))
                .Bind(static path => FilePath.From(path).ToOption());

    // --- [AUTHORING]

    public static IO<Guid> CreateFromFile(
        RhinoDoc doc,
        FilePath path,
        DefinitionMetadata metadata,
        InstanceDefinitionUpdateType updateType = InstanceDefinitionUpdateType.Linked,
        InstanceDefinitionLayerStyle layerStyle = InstanceDefinitionLayerStyle.Reference,
        InstanceDefinitionNameConflictResolution conflict = InstanceDefinitionNameConflictResolution.KeepCurrent,
        bool skipNested = false,
        PathStyle? pathStyle = null)
        => Commits.Commit(doc, nameof(CreateFromFile),
            (from valid in IO.lift(() =>
                 (Fault.Unless(ModelComponent.IsValidComponentName(metadata.Name), RhinoReason.Unqualified, metadata.Name),
                  Conversions.Known(updateType),
                  Conversions.Known(layerStyle),
                  Conversions.Known(conflict))
                     .Apply((_, _, _, _) => unit).As())
             from existing in path.Existing
             from index in IO.lift(() => Conversions.Present(doc.InstanceDefinitions.CreateFromFile(
                     existing, metadata.Name, Conversions.Unset(metadata.Description), Conversions.Unset(metadata.Url), Conversions.Unset(metadata.UrlDescription),
                     updateType, layerStyle, conflict, skipNested))
                 .ToFin(Fault.Of(RhinoReason.Declined, path)))
             from made in IO.lift(() => Conversions.Required(doc.InstanceDefinitions[index], subject: path))
             let wantedStyle = pathStyle ?? PathStyle.Absolute
             from relinked in when(made.IsLinkedType && PathStyle.Of(made) != wantedStyle, Relink(doc, made, path, updateType, layerStyle, wantedStyle)).As()
             select made.Id),
            new Redraw.Silent()).Map(static committed => committed.Value).OnMainThread;

    public static IO<Unit> Update(RhinoDoc doc, Guid definition, FilePath path, bool updateNested = true)
        => Commits.Commit(doc, nameof(Update),
            (from existing in path.Existing
             from local in Definitions.Local(doc, definition)
             from updated in Calls.Accepted(() => doc.InstanceDefinitions.UpdateLinkedInstanceDefinition(local.Index, existing, updateNested, quiet: true))
             select updated).Bracket(),
            new Redraw.Silent()).Map(static _ => unit).OnMainThread;

    public static IO<Unit> RelinkArchive(
        RhinoDoc doc, Guid definition, FilePath path, InstanceDefinitionUpdateType type, InstanceDefinitionLayerStyle style, PathStyle paths, bool refresh = true)
        => Commits.Commit(doc, nameof(RelinkArchive),
            (from local in Definitions.Local(doc, definition)
             from relinked in Relink(doc, local, path, type, style, paths)
             from refreshed in when(refresh, Calls.Accepted(() => doc.InstanceDefinitions.RefreshLinkedBlock(local))).As()
             select refreshed).Bracket(),
            new Redraw.Silent()).Map(static _ => unit).OnMainThread;

    public static unsafe IO<Guid> CopyLinkedReference(RhinoDoc doc, Guid definition, Option<string> name = default, bool update = true)
        => Native.Available
            ? Commits.Commit(doc, nameof(CopyLinkedReference),
                IO.lift(() => Native.Value<Guid>(definition, copied => name.Match(
                    Some: held => Native.Sent(held, text => DocumentNative.rhino_block_copy_linked_reference(doc.RuntimeSerialNumber, definition, &text, update, copied)),
                    None: () => DocumentNative.rhino_block_copy_linked_reference(doc.RuntimeSerialNumber, definition, name: null, update, copied)))),
                new Redraw.Silent()).Map(static committed => committed.Value).OnMainThread
            : IO.fail<Guid>(Native.Unavailable);

    // --- [UPDATES]

    public static IO<Seq<Guid>> Update(RhinoDoc doc, Seq<LinkRepair> repairs)
        => (from definitions in Definitions.Live(doc)
            let linked = definitions.Filter(static row => row.IsLinkedType && !row.IsReference).Strict()
            from written in Commits.Commit(doc, nameof(Update), linked.MapM(definition => repairs.MapM(repair => Repaired(doc, definition, repair))
                .Map(writes => Conversions.Present(writes.Exists(static wrote => wrote), definition.Id))), new Redraw.Silent())
            select written.Value.Somes().Strict()).Bracket().OnMainThread;

    private static IO<bool> Repaired(RhinoDoc doc, InstanceDefinition definition, LinkRepair repair) {
        IO<bool> Stored(Option<FilePath> path, PathStyle style)
            => IO.lift(path.ToFin(Fault.Of(RhinoReason.Missing, definition.Id)))
                .Bind(file => Relink(doc, definition, file, definition.UpdateType, definition.LayerStyle, style)).Map(static _ => true);

        return repair switch {
            LinkRepair.Find when !string.IsNullOrWhiteSpace(definition.SourceArchive)
                && Path.IsPathFullyQualified(definition.SourceArchive) && File.Exists(definition.SourceArchive) => IO.pure(value: false),
            LinkRepair.Find => Stored(Resolved(Recorded(Conversions.Present(doc.Path), definition), doc.FindFile, definition), PathStyle.Of(definition)),
            LinkRepair.Store store when store.Style == PathStyle.Of(definition) => IO.pure(value: false),
            LinkRepair.Store store => Stored(
                ResolveSourcePath(Conversions.Present(doc.Path), definition.SourceArchive).Filter(File.Exists).Bind(static path => FilePath.From(path).ToOption()),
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
        => (from beside in IO.lift(() => paths.Beside(doc, path))
            from reference in use(Calls.Of(() => beside.Match(
                Some: relative => FileReference.CreateFromFullAndRelativePaths(path.To(), relative),
                None: () => FileReference.CreateFromFullPath(path.To()))))
            from modified in Calls.Accepted(() => doc.InstanceDefinitions.ModifySourceArchive(definition.Index, reference, type, style, quiet: true))
            select modified).Bracket();

    // --- [LAYERS]

    public static unsafe IO<Seq<LinkedLayer>> Layers(RhinoDoc doc, Guid definition, Seq<Guid> nested = default)
        => Native.Available
            ? IO.lift(() => Native.Pinned<Guid, Fin<Seq<LinkedLayer>>>(nested.ToArray(), ids => Native.Rows<rhino_linked_layer, LinkedLayer>(
                definition, static row => new LinkedLayer(row.id, Look(row.authored), Look(row.current)), rows => DocumentNative.rhino_linked_layers_read(
                    doc.RuntimeSerialNumber, definition, ids, (nuint)nested.Count, *rows)))).OnMainThread
            : IO.fail<Seq<LinkedLayer>>(Native.Unavailable);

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
            let changed = selected.Filter(static layer => !layer.Authored.Matches(layer.Current)).Strict()
            let active = doc.Layers.CurrentLayer.Id
            from shown in IO.lift(Calls.Each(changed, (layer, index) => Fault.Unless(layer.Authored.Visible || active != layer.Id, RhinoReason.Declined, layer.Id, index)))
            from written in Commits.Commit(doc, nameof(Reset), changed.MapM(layer => ResetSteps(doc, layer.Authored)
                .Bind(steps => Tables.Layers.Table.Put(doc, Some<ComponentRef<Layer>>(new ComponentRef<Layer>.ById(layer.Id)), steps).Map(static row => row.Id))),
                new Redraw.Silent())
            select written.Value).Bracket().OnMainThread;

    private static IO<Seq<Step<Layer>>> ResetSteps(RhinoDoc doc, ReferencedLayerState authored)
        => from linetype in ResolveLinetype(doc, authored)
           from section in authored.SectionStyleName.Match(
               Some: name => SectionStyles.Table.TryFind(doc, new ComponentRef<SectionStyle>.ByName(name))
                   .Map(found => found.Map(static row => LayerSteps.SectionStyle(doc, Some<ComponentRef<SectionStyle>>(new ComponentRef<SectionStyle>.ById(row.Id))))),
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

    private static IO<Option<Step<Layer>>> ResolveLinetype(RhinoDoc doc, ReferencedLayerState authored)
        => authored.LinetypeName.Bind(LinetypeRef.FromName).Match(
            Some: reference => reference switch {
                LinetypeRef.Row row => Linetypes.Table.TryFind(doc, row.Address)
                    .Map(found => found.Map(held => LayerSteps.Linetype(doc, new LinetypeRef.Row(new ComponentRef<Linetype>.ById(held.Id))))),
                LinetypeRef.Custom => IO.pure(Option<Step<Layer>>.None),
                LinetypeRef.Continuous or LinetypeRef.ByLayer or LinetypeRef.ByParent or LinetypeRef.Hidden or LinetypeRef.Dashed
                    or LinetypeRef.DashDot or LinetypeRef.Center or LinetypeRef.Border or LinetypeRef.Dots => IO.pure(Some(LayerSteps.Linetype(doc, reference))),
            },
            None: () => IO.pure(authored.LinetypeIndex < 0 ? LinetypeRef.FromHost(authored.LinetypeIndex).Map(builtIn => LayerSteps.Linetype(doc, builtIn)) : None));

    public static unsafe IO<Unit> Keep(RhinoDoc doc, Guid definition, Option<string> name = default)
        => Native.Available
            ? Commits.Commit(doc, nameof(Keep),
                IO.lift(() => Native.Value<byte>(definition, _ => name.Match(
                    Some: held => Native.Sent(held, text => DocumentNative.rhino_block_keep(doc.RuntimeSerialNumber, definition, &text)),
                    None: () => DocumentNative.rhino_block_keep(doc.RuntimeSerialNumber, definition, name: null)))),
                new Redraw.Silent()).Map(static _ => unit).OnMainThread
            : IO.fail<Unit>(Native.Unavailable);
}
