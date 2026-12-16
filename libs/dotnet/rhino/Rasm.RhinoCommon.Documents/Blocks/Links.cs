using System.Collections.Generic;
using System.Drawing;
using QuikGraph;
using Rasm.Data.Files;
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

[TypeShape(InferClosedTypePolymorphism = true)]
public closed record LinkedModel {
    public sealed record Opened(uint Document) : LinkedModel;

    public sealed record Stored(string Path) : LinkedModel;
}

[SmartEnum]
public sealed partial class PathStyle {
    public static readonly PathStyle Absolute = new(static (_, _) => Option<string>.None);
    public static readonly PathStyle Relative = new(static (doc, path) =>
        Conversions.Present(doc.Path).Bind(static held => Optional(Path.GetDirectoryName(held))).ToFin(Fault.Of(RhinoReason.Unqualified, doc.Name)).Map(folder => Some(Path.GetRelativePath(folder, path.To()))));

    [UseDelegateFromConstructor]
    internal partial Fin<Option<string>> Beside(RhinoDoc doc, FilePath path);

    internal static PathStyle Of(InstanceDefinitionGeometry definition) => Conversions.Present(definition.SourceArchiveRelativePath).IsSome ? Relative : Absolute;
}

[TypeShape(InferClosedTypePolymorphism = true)]
public closed record LinkRepair {
    public sealed record Find : LinkRepair;

    public sealed record Store(PathStyle Style) : LinkRepair;

    public sealed record Reload : LinkRepair;
}

public sealed record DefinitionLink : IEdge<LinkedModel> {

    // --- [VALUES]

    internal DefinitionLink(LinkedModel source, LinkedModel.Stored target, InstanceDefinitionGeometry definition)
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

public sealed record LayerLook(Color Color, bool Visible, int LinetypeIndex);

public sealed record LinkedLayer(Guid Id, LayerLook Authored, LayerLook Current);

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Links {

    // --- [CLOSURE]

    public static IO<LinkClosure> Closure(LinkedModel root)
        => GraphTraversals.Reached(root, Read, static reading => reading.Links).Map(reached => new LinkClosure(root, reached.Graph, reached.Readings));

    private static IO<LinkReading> Read(LinkedModel model)
        => model switch {
            LinkedModel.Opened { Document: var serial } => IO.lift(() => Conversions.Required(RhinoDoc.FromRuntimeSerialNumber(serial), subject: serial))
                .Map(doc => new LinkReading(doc.ModelUnits, None, Linked(model, Conversions.Present(doc.Path), doc.FindFile, doc.InstanceDefinitions.GetList(ignoreDeleted: true))))
                .OnMainThread,
            LinkedModel.Stored { Path: var stored } => IO.lift(FilePath.From(stored)).Bind(path => Archives.Use(
                new ArchiveSource.Located(path) {
                    Filter = Some((Tables: File3dm.TableTypeFilter.InstanceDefinition | File3dm.TableTypeFilter.Settings, Objects: File3dm.ObjectTypeFilter.InstanceReference)),
                },
                read => IO.lift(() => new LinkReading(read.Model.Settings.ModelUnits, read.Log, Linked(model, Some(stored), FileSettings.FindFile, read.Model.AllInstanceDefinitions))))),
        };

    private static Seq<DefinitionLink> Linked(LinkedModel source, Option<string> holder, Func<string, string> find, IEnumerable<InstanceDefinitionGeometry> definitions)
        => Conversions.Rows(definitions).Filter(static definition => definition.IsLinkedType && !definition.IsReference)
            .Map(definition => new DefinitionLink(source, new LinkedModel.Stored(Resolved(holder, find, definition).IfNone(definition.SourceArchive)), definition)).Strict();

    private static Option<string> Resolved(Option<string> holder, Func<string, string> find, InstanceDefinitionGeometry definition)
        => Conversions.Present(definition.SourceArchive).Filter(File.Exists)
        || (from relative in Conversions.Present(definition.SourceArchiveRelativePath)
            from folder in holder.Bind(static path => Optional(Path.GetDirectoryName(path)))
            select Path.GetFullPath(relative.Replace('\\', Path.DirectorySeparatorChar), folder)).Filter(File.Exists)
        || Conversions.Present(definition.SourceArchive).Bind(path => Conversions.Present(find(Path.GetFileName(path.Replace('\\', Path.DirectorySeparatorChar)))));

    // --- [UPDATES]

    public static IO<Seq<Guid>> Update(RhinoDoc doc, Seq<LinkRepair> repairs)
        => from linked in IO.lift(() => Conversions.Rows(doc.InstanceDefinitions.GetList(ignoreDeleted: true)).Filter(static definition => definition.IsLinkedType && !definition.IsReference).Strict())
           from written in linked.MapM(definition => repairs.MapM(repair => Repaired(doc, definition, repair)).Map(writes => Conversions.Present(writes.Exists(static wrote => wrote), definition.Id)))
           select written.Somes().Strict();

    private static IO<bool> Repaired(RhinoDoc doc, InstanceDefinition definition, LinkRepair repair)
        => IO.lift(() => (repair, Source: Conversions.Present(definition.SourceArchive).Filter(File.Exists)) switch {
            (LinkRepair.Find, { IsSome: true }) => None,
            (LinkRepair.Find, _) => Resolved(Conversions.Present(doc.Path), doc.FindFile, definition).Bind(static found => FilePath.From(found).ToOption())
                .Map(found => Relink(doc, definition, found, definition.UpdateType, definition.LayerStyle, PathStyle.Of(definition))),
            (LinkRepair.Store { Style: var style }, var source) => source.Filter(_ => PathStyle.Of(definition) != style).Bind(static found => FilePath.From(found).ToOption())
                .Map(found => Relink(doc, definition, found, definition.UpdateType, definition.LayerStyle, style)),
            (LinkRepair.Reload, _) => Conversions.Present(definition.ArchiveFileStatus.Outdated, Products.Accepted(() => doc.InstanceDefinitions.RefreshLinkedBlock(definition))),
        })
            .Bind(static write => write.Traverse(static held => held).As().Map(static wrote => wrote.IsSome));

    internal static IO<Unit> Relink(RhinoDoc doc, InstanceDefinition definition, FilePath path, InstanceDefinitionUpdateType type, InstanceDefinitionLayerStyle style, PathStyle paths)
        => (from beside in IO.lift(() => paths.Beside(doc, path))
            from reference in use(Products.Of(() => FileReference.CreateFromFullAndRelativePaths(path.To(), beside.ValueUnsafe())))
            from modified in Products.Accepted(() => doc.InstanceDefinitions.ModifySourceArchive(definition.Index, reference, type, style, quiet: true))
            select modified).Bracket();

    // --- [LAYERS]

    public static unsafe IO<Seq<LinkedLayer>> Layers(RhinoDoc doc, Guid definition, Seq<Guid> nested = default)
        => IO.lift(() => Native.Rows<rasm_rhino_linked_layer, LinkedLayer>(definition, static row => new LinkedLayer(row.id, Look(row.authored), Look(row.current)), rows => {
            fixed (Guid* ids = nested.AsSpan())
                return DocumentNative.rasm_rhino_linked_layers_read(doc.RuntimeSerialNumber, definition, ids, (nuint)nested.Count, *rows);
        })).OnMainThread;

    private static LayerLook Look(rasm_rhino_layer_look row) => new(Native.Argb(row.color), row.visible, row.linetype_index);

    public static IO<Seq<Guid>> Reset(RhinoDoc doc, Guid definition, Seq<Guid> nested = default, Option<Seq<Guid>> layers = default)
        => (from owner in use(Products.Of(() => doc.InstanceDefinitions.Find(definition, ignoreDeletedInstanceDefinitions: true)))
            from linked in IO.lift(Fault.Unless(owner.IsLinkedType, RhinoReason.Unsupported, definition))
            from current in Layers(doc, definition, nested)
            let byId = toHashMap(current.Map(static layer => (layer.Id, layer)))
            from selected in IO.lift(layers.Match(
                Some: ids => ids.Distinct().Traverse(id => byId.Find(id).ToFin(Fault.Of(RhinoReason.Missing, id))).As(),
                None: () => current))
            from written in selected.Filter(static layer => layer.Authored != layer.Current).MapM(layer =>
                from shown in IO.lift(() => Fault.Unless(layer.Authored.Visible || doc.Layers.CurrentLayer.Id != layer.Id, RhinoReason.Declined, layer.Id))
                from put in Tables.Layers.Table.Put(doc, Some<ComponentRef<Layer>>(new ComponentRef<Layer>.ById(layer.Id)), [
                    Step.Set<Layer, Color>(static row => row.Color, static (row, color) => row.Color = color, layer.Authored.Color),
                    Step.Set<Layer, bool>(static row => row.IsVisible, static (row, visible) => row.IsVisible = visible, layer.Authored.Visible),
                    Step.Set<Layer, int>(static row => row.LinetypeIndex, static (row, index) => row.LinetypeIndex = index, layer.Authored.LinetypeIndex),
                ])
                select put.Id)
            select written).Bracket().OnMainThread;

    public static unsafe IO<Unit> Keep(RhinoDoc doc, Guid definition, Option<string> name = default)
        => IO.lift(() => Native.Value<byte>(definition, _ => name.Match(
                Some: held => Native.Sent(held, text => DocumentNative.rasm_rhino_block_keep(doc.RuntimeSerialNumber, definition, &text)),
                None: () => DocumentNative.rasm_rhino_block_keep(doc.RuntimeSerialNumber, definition, name: null))))
            .Map(static _ => unit).OnMainThread;
}
