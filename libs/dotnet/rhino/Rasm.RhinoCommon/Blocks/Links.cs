using System.Collections.Generic;
using System.Drawing;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using System.Runtime.Versioning;
using QuikGraph;
using Rasm.RhinoCommon.Document;
using Rasm.RhinoCommon.Document.Files;
using Rasm.RhinoCommon.Persistence;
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

public sealed record LinkReading(UnitSystem UnitSystem, Option<string> Log, Seq<DefinitionLink> Links);

public sealed record LinkClosure(LinkedModel Root, ArrayBidirectionalGraph<LinkedModel, DefinitionLink> Graph, HashMap<LinkedModel, Fin<LinkReading>> Readings) {
    public Seq<(DefinitionLink Link, Error Error)> Broken
        => toSeq(Graph.Edges).Choose(edge => Readings[edge.Target].Match(
            Succ: static _ => Option<(DefinitionLink Link, Error Error)>.None, Fail: error => Some((Link: edge, Error: error))));

    public Seq<DefinitionLink> Stale => toSeq(Graph.Edges).Filter(static edge => edge.Outdated);

    public Seq<(DefinitionLink Link, UnitSystem FileUnits)> Mismatched
        => from edge in toSeq(Graph.Edges)
           from reading in Readings[edge.Target].ToSeq()
           where reading.UnitSystem != edge.UnitSystem
           select (Link: edge, FileUnits: reading.UnitSystem);
}

public sealed record LayerLook(Color Color, bool Visible, int LinetypeIndex);

public sealed record LinkedLayer(Guid Id, LayerLook Authored, LayerLook Current);

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Links {

    // --- [LAYERS]

    [SupportedOSPlatform("macos")]
    public static IO<Seq<LinkedLayer>> Layers(RhinoDoc doc, Guid definition, Seq<Guid> nested = default)
        => IO.lift(() => DocumentRows.Read<Seq<LinkedLayer>>(definition, context => ReadLayers(doc, definition, nested, context))).OnUiThread();

    [SupportedOSPlatform("macos")]
    private static unsafe rasm_rhino_status ReadLayers(RhinoDoc doc, Guid definition, Seq<Guid> nested, nint context) {
        Guid[] path = [.. nested];
        fixed (Guid* ids = path)
            return NativeMethods.rasm_rhino_document_linked_layers_read(doc.RuntimeSerialNumber, definition, ids, (nuint)path.Length, (void*)context, &ReceiveLayers);
    }

    [UnmanagedCallersOnly(CallConvs = [typeof(CallConvCdecl)])]
    private static unsafe void ReceiveLayers(void* context, rasm_rhino_linked_layer* rows, nuint count)
        => DocumentRows.Receive(context, () => toSeq(new ReadOnlySpan<rasm_rhino_linked_layer>(rows, checked((int)count)).ToArray())
            .Map(static row => new LinkedLayer(row.id, Look(row.authored), Look(row.current))).Strict());

    private static LayerLook Look(rasm_rhino_layer_look row)
        => new(Color.FromArgb(unchecked((int)row.color.argb)), row.visible is not 0, row.linetype_index);

    [SupportedOSPlatform("macos")]
    public static IO<Unit> Reset(RhinoDoc doc, Guid definition, Seq<Guid> nested = default, Option<Seq<Guid>> layers = default)
        => (from owner in use(Products.Of(() => doc.InstanceDefinitions.Find(definition, ignoreDeletedInstanceDefinitions: true)))
            from linked in IO.lift(Fault.Unless(owner.IsLinkedType, RhinoReason.Unsupported, definition))
            from current in Layers(doc, definition, nested)
            let byId = toHashMap(current.Map(static layer => (layer.Id, layer)))
            from selected in IO.lift(layers.Match(
                Some: ids => ids.Distinct().Traverse(id => byId.Find(id).ToFin(Fault.Of(RhinoReason.Missing, id))).As(),
                None: () => current))
            from staged in selected.Filter(static layer => layer.Authored != layer.Current).TraverseM(layer =>
                from copy in use(Products.Of(() => doc.Layers.FindId(layer.Id)))
                from canModify in IO.lift(Fault.Unless(layer.Authored.Visible || copy.Index != doc.Layers.CurrentLayerIndex, RhinoReason.Declined, layer.Id))
                from prepared in IO.lift(() => {
                    copy.EnsurePrivateCopy();
                    copy.Color = layer.Authored.Color;
                    copy.IsVisible = layer.Authored.Visible;
                    copy.LinetypeIndex = layer.Authored.LinetypeIndex;
                })
                select (layer.Id, Layer: copy)).As()
            from committed in unless(staged.IsEmpty, Commits.Commit(doc, LocalText.Of("Reset Linked Layer Properties").Local,
                new RedrawPolicy.Suppressed(Deferred: true, RepaintLayers: true),
                staged.TraverseM(row => Products.Accepted(() => doc.Layers.Modify(row.Layer, row.Id, quiet: true))).As()).Map(unit)).As()
            select unit).Bracket().OnUiThread();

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
                .Map(doc => new LinkReading(doc.ModelUnitSystem, None, Linked(opened, Conversions.Present(doc.Path), doc.InstanceDefinitions.GetList(ignoreDeleted: true)))),
            stored: static stored => IO.lift(() => InputPath.Of(stored.Path)).Bind(path => Archives.Read(
                new ArchiveSource.Located(path, File3dm.TableTypeFilter.InstanceDefinition | File3dm.TableTypeFilter.Settings, File3dm.ObjectTypeFilter.InstanceReference),
                read => IO.lift(() => new LinkReading(read.Model.Settings.ModelUnitSystem, read.Log, Linked(stored, Some(stored.Path), read.Model.AllInstanceDefinitions))))));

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

    public static IO<Committed<Seq<Guid>>> Update(RhinoDoc doc, bool repair, Option<bool> relative, bool reload, string name, RedrawPolicy redraw)
        => IO.lift(() => Conversions.Rows(doc.InstanceDefinitions.GetList(ignoreDeleted: true)).Filter(static definition => definition.IsLinkedType && !definition.IsReference)
            .Map(definition => (definition.Id, Writes: Pending(doc, definition, repair, relative, reload))).Filter(static row => !row.Writes.IsEmpty).Strict())
            .Bind(pending => Commits.Commit(doc, name, redraw, pending.TraverseM(static row => row.Writes.TraverseM(static write => write).As().Map(_ => row.Id)).As()));

    internal static IO<Unit> Relink(RhinoDoc doc, InstanceDefinition definition, InputPath path, InstanceDefinitionUpdateType type, InstanceDefinitionLayerStyle style, bool relative)
        => (from folder in IO.lift(() => relative
             ? Conversions.Present(doc.Path).Bind(static held => Optional(Path.GetDirectoryName(held))).ToFin(Fault.Of(RhinoReason.Unqualified, doc.Name)).Map(Some)
             : Option<string>.None)
            from reference in use(Products.Of(() => FileReference.CreateFromFullAndRelativePaths(path, folder.Map(held => Path.GetRelativePath(held, path)).ValueUnsafe())))
            from modified in Products.Accepted(() => doc.InstanceDefinitions.ModifySourceArchive(definition.Index, reference, type, style, quiet: true))
            select modified).Bracket();

    private static Seq<IO<Unit>> Pending(RhinoDoc doc, InstanceDefinition definition, bool repair, Option<bool> relative, bool reload)
        => (Found: File.Exists(definition.SourceArchive), Relative: Conversions.Present(definition.SourceArchiveRelativePath).IsSome) switch {
            var held => [
                .. (held.Found ? Conversions.Present(relative.Exists(wanted => wanted != held.Relative), definition.SourceArchive)
                    : repair ? Resolved(Conversions.Present(doc.Path), definition)
                    : None).Bind(static path => InputPath.Of(path).ToOption())
                    .Map(path => Relink(doc, definition, path, definition.UpdateType, definition.LayerStyle, relative.IfNone(held.Relative))).ToSeq(),
                .. Conversions.Present(reload && definition.ArchiveFileStatus.Outdated, Products.Accepted(() => doc.InstanceDefinitions.RefreshLinkedBlock(definition))).ToSeq(),
            ],
        };
}
