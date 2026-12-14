using System.Collections.Generic;
using System.Drawing;
using System.Runtime.Versioning;
using QuikGraph;
using Rasm.RhinoCommon.Document;
using Rasm.RhinoCommon.Document.Files;
using Rasm.RhinoCommon.Persistence;
using Rasm.Traversals;
using Rhino;
using Rhino.ApplicationSettings;
using Rhino.DocObjects;
using Rhino.FileIO;
using Rhino.Runtime.InteropWrappers;

namespace Rasm.RhinoCommon.Blocks;

// --- [MODELS] --------------------------------------------------------------------------

[RegularUnion(MapMethods = SwitchMapMethodsGeneration.None)]
public abstract partial record LinkedModel {
    public sealed record Opened(uint Document) : LinkedModel;

    public sealed record Stored(string Path) : LinkedModel;
}

[SmartEnum]
public sealed partial class PathStyle {
    public static readonly PathStyle Absolute = new(static (_, _) => Fin.Succ(Option<string>.None));
    public static readonly PathStyle Relative = new(static (doc, path) =>
        Conversions.Present(doc.Path).Bind(static held => Optional(Path.GetDirectoryName(held))).ToFin(Fault.Of(RhinoReason.Unqualified, doc.Name)).Map(folder => Some(Path.GetRelativePath(folder, path))));

    [UseDelegateFromConstructor]
    internal partial Fin<Option<string>> Beside(RhinoDoc doc, string path);

    internal static PathStyle Of(InstanceDefinitionGeometry definition) => Conversions.Present(definition.SourceArchiveRelativePath).IsSome ? Relative : Absolute;
}

[RegularUnion(MapMethods = SwitchMapMethodsGeneration.None, ConversionFromValue = ConversionOperatorsGeneration.None)]
public abstract partial record LinkRepair {
    public sealed record Find : LinkRepair;

    public sealed record Store(PathStyle Style) : LinkRepair;

    public sealed record Reload : LinkRepair;
}

public sealed record DefinitionLink : IEdge<LinkedModel> {

    // --- [VALUES]

    public LinkedModel Source { get; }
    public LinkedModel Target { get; }
    public Guid Definition { get; }
    public string Name { get; }
    public UnitSystem UnitSystem { get; }
    public Option<InstanceDefinitionArchiveFileStatus> Status { get; }
    public bool Outdated => Status.Exists(static status => status.Outdated);

    // --- [CONSTRUCTION]

    internal DefinitionLink(LinkedModel source, LinkedModel.Stored target, InstanceDefinitionGeometry definition)
        => (Source, Target, Definition, Name, UnitSystem, Status) = (source, target, definition.Id, definition.Name, definition.UnitSystem,
            Optional(definition as InstanceDefinition).Map(static row => row.ArchiveFileStatus));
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

    // --- [LAYERS]

    [SupportedOSPlatform("macos")]
    public static IO<Seq<LinkedLayer>> Layers(RhinoDoc doc, Guid definition, Seq<Guid> nested = default)
        => IO.lift(() => NativeRows.Read<rasm_rhino_linked_layer, LinkedLayer>(
            definition, static row => new LinkedLayer(row.id, Look(row.authored), Look(row.current)), context => ReadLayers(doc, definition, nested, context))).OnUiThread();

    [SupportedOSPlatform("macos")]
    private static unsafe rasm_rhino_status ReadLayers(RhinoDoc doc, Guid definition, Seq<Guid> nested, nint context) {
        fixed (Guid* ids = nested.AsSpan())
            return NativeMethods.rasm_rhino_document_linked_layers_read(doc.RuntimeSerialNumber, definition, ids, (nuint)nested.Count, (void*)context, &NativeRows.Delivered);
    }

    private static LayerLook Look(rasm_rhino_layer_look row)
        => new(Color.FromArgb(unchecked((int)row.color.argb)), row.visible is not 0, row.linetype_index);

    [SupportedOSPlatform("macos")]
    public static IO<Committed<Seq<Guid>>> Reset(RhinoDoc doc, Guid definition, Seq<Guid> nested = default, Option<Seq<Guid>> layers = default)
        => (from owner in use(Products.Of(() => doc.InstanceDefinitions.Find(definition, ignoreDeletedInstanceDefinitions: true)))
            from linked in IO.lift(Fault.Unless(owner.IsLinkedType, RhinoReason.Unsupported, definition))
            from current in Layers(doc, definition, nested)
            let byId = toHashMap(current.Map(static layer => (layer.Id, layer)))
            from selected in IO.lift(layers.Match(
                Some: ids => ids.Distinct().Traverse(id => byId.Find(id).ToFin(Fault.Of(RhinoReason.Missing, id))).As(),
                None: () => current))
            from staged in selected.Filter(static layer => layer.Authored != layer.Current).MapM(layer =>
                from copy in use(Products.Of(() => doc.Layers.FindId(layer.Id)))
                from canModify in IO.lift(Fault.Unless(layer.Authored.Visible || copy.Index != doc.Layers.CurrentLayerIndex, RhinoReason.Declined, layer.Id))
                from prepared in IO.lift(() => {
                    copy.EnsurePrivateCopy();
                    copy.Color = layer.Authored.Color;
                    copy.IsVisible = layer.Authored.Visible;
                    copy.LinetypeIndex = layer.Authored.LinetypeIndex;
                })
                select (layer.Id, Layer: copy))
            from committed in staged.IsEmpty
                ? IO.pure(new Committed<Seq<Guid>>([], None))
                : Commits.Commit(doc, LocalText.Of("Reset Linked Layer Properties").Local, new RedrawPolicy.Suppressed(Deferred: true, RepaintLayers: true),
                    staged.MapM(row => Products.Accepted(() => doc.Layers.Modify(row.Layer, row.Id, quiet: true)).Map(_ => row.Id)))
            select committed).Bracket().OnUiThread();

    [SupportedOSPlatform("macos")]
    public static unsafe IO<Unit> Keep(RhinoDoc doc, Guid definition, Option<string> name = default)
        => IO.lift(() => {
            using StringWrapper? text = name.Map(static held => new StringWrapper(held)).ValueUnsafe();
            return NativeMethods.rasm_rhino_document_block_keep(doc.RuntimeSerialNumber, definition, (void*)(text?.ConstPointer ?? 0)).ToFin(definition, unit);
        }).OnUiThread();

    // --- [CLOSURE]

    public static IO<LinkClosure> Closure(LinkedModel root)
        => Graphs.Reached(root, Read, static reading => reading.Links).Map(reached => new LinkClosure(root, reached.Graph, reached.Readings));

    private static IO<LinkReading> Read(LinkedModel model)
        => model.Switch(
            opened: static opened => IO.lift(() => Conversions.Required(RhinoDoc.FromRuntimeSerialNumber(opened.Document)))
                .Map(doc => new LinkReading(doc.ModelUnits, None, Linked(opened, Conversions.Present(doc.Path), doc.InstanceDefinitions.GetList(ignoreDeleted: true)))),
            stored: static stored => IO.lift(() => InputPath.Of(stored.Path)).Bind(path => Archives.Read(
                new ArchiveSource.Located(path, File3dm.TableTypeFilter.InstanceDefinition | File3dm.TableTypeFilter.Settings, File3dm.ObjectTypeFilter.InstanceReference),
                read => IO.lift(() => new LinkReading(read.Model.Settings.ModelUnits, read.Log, Linked(stored, Some(stored.Path), read.Model.AllInstanceDefinitions))))));

    private static Seq<DefinitionLink> Linked(LinkedModel source, Option<string> holder, IEnumerable<InstanceDefinitionGeometry> definitions)
        => Conversions.Rows(definitions).Filter(static definition => definition.IsLinkedType && !definition.IsReference)
            .Map(definition => new DefinitionLink(source, new LinkedModel.Stored(Resolved(holder, definition).IfNone(definition.SourceArchive)), definition)).Strict();

    private static Option<string> Resolved(Option<string> holder, InstanceDefinitionGeometry definition)
        => Conversions.Present(definition.SourceArchive).Filter(File.Exists)
        || (from relative in Conversions.Present(definition.SourceArchiveRelativePath)
            from folder in holder.Bind(static path => Optional(Path.GetDirectoryName(path)))
            select Path.GetFullPath(relative.Replace('\\', Path.DirectorySeparatorChar), folder)).Filter(File.Exists)
        || Conversions.Present(definition.SourceArchive).Bind(static path => Conversions.Present(FileSettings.FindFile(Path.GetFileName(path.Replace('\\', Path.DirectorySeparatorChar)))));

    // --- [UPDATES]

    public static IO<Committed<Seq<Guid>>> Update(RhinoDoc doc, Seq<LinkRepair> repairs, string name, RedrawPolicy redraw)
        => Commits.Commit(doc, name, redraw,
            from linked in IO.lift(() => Conversions.Rows(doc.InstanceDefinitions.GetList(ignoreDeleted: true)).Filter(static definition => definition.IsLinkedType && !definition.IsReference).Strict())
            from written in linked.MapM(definition => repairs.MapM(repair => Repaired(doc, definition, repair)).Map(writes => Conversions.Present(writes.Exists(static wrote => wrote), definition.Id)))
            select written.Somes().Strict());

    private static IO<bool> Repaired(RhinoDoc doc, InstanceDefinition definition, LinkRepair repair)
        => IO.lift(() => repair.Switch(
                (Document: doc, Definition: definition, Source: Conversions.Present(definition.SourceArchive).Filter(File.Exists)),
                find: static (state, _) => from path in state.Source.IsSome ? None : Resolved(Conversions.Present(state.Document.Path), state.Definition)
                                           from found in InputPath.Of(path).ToOption()
                                           select Relink(state.Document, state.Definition, found, state.Definition.UpdateType, state.Definition.LayerStyle, PathStyle.Of(state.Definition)),
                store: static (state, store) => from path in state.Source.Filter(_ => PathStyle.Of(state.Definition) != store.Style)
                                                from found in InputPath.Of(path).ToOption()
                                                select Relink(state.Document, state.Definition, found, state.Definition.UpdateType, state.Definition.LayerStyle, store.Style),
                reload: static (state, _) => Conversions.Present(
                    state.Definition.ArchiveFileStatus.Outdated, Products.Accepted(() => state.Document.InstanceDefinitions.RefreshLinkedBlock(state.Definition)))))
            .Bind(static write => write.Match(Some: static held => held.Map(static _ => true), None: static () => IO.pure(value: false)));

    internal static IO<Unit> Relink(RhinoDoc doc, InstanceDefinition definition, InputPath path, InstanceDefinitionUpdateType type, InstanceDefinitionLayerStyle style, PathStyle paths)
        => (from beside in IO.lift(() => paths.Beside(doc, path))
            from reference in use(Products.Of(() => FileReference.CreateFromFullAndRelativePaths(path, beside.ValueUnsafe())))
            from modified in Products.Accepted(() => doc.InstanceDefinitions.ModifySourceArchive(definition.Index, reference, type, style, quiet: true))
            select modified).Bracket();
}
