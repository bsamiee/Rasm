using QuikGraph;
using Rasm.RhinoCommon.Document.Files;
using Rasm.RhinoCommon.Document.Tables;
using Rhino;
using Rhino.DocObjects;
using Rhino.FileIO;

namespace Rasm.RhinoCommon.Persistence;

// --- [MODELS] --------------------------------------------------------------------------

[RegularUnion(SwitchMethods = SwitchMapMethodsGeneration.None, MapMethods = SwitchMapMethodsGeneration.None)]
public abstract partial record ArchiveSource {
    public sealed record Located(InputPath Path, File3dm.TableTypeFilter Tables, File3dm.ObjectTypeFilter Objects) : ArchiveSource {
        internal override IO<ArchiveRead> Open()
            => IO.lift(Fin<ArchiveRead> () => File3dm.ReadWithLog(Path, Tables, Objects, out string log) is { } model
                ? new ArchiveRead(model, Conversions.Present(log))
                : Fault.Of(RhinoReason.Unreadable, Path, inner: Error.New(log)));
    }

    public sealed record Buffered(Arr<byte> Bytes) : ArchiveSource {
        internal override IO<ArchiveRead> Open()
            => IO.lift(() => Conversions.Required(File3dm.FromByteArray([.. Bytes])).Map(static model => new ArchiveRead(model, None)));
    }

    internal abstract IO<ArchiveRead> Open();
}

public sealed record ArchiveRead(File3dm Model, Option<string> Log);

[SmartEnum(SwitchMethods = SwitchMapMethodsGeneration.None, MapMethods = SwitchMapMethodsGeneration.None)]
public sealed partial class RelationKind {
    public static readonly RelationKind OnLayer = new(ModelComponentType.Layer);
    public static readonly RelationKind UsesMaterial = new(ModelComponentType.Material);
    public static readonly RelationKind UsesLinetype = new(ModelComponentType.LinePattern);
    public static readonly RelationKind UsesHatchPattern = new(ModelComponentType.HatchPattern);
    public static readonly RelationKind UsesDimensionStyle = new(ModelComponentType.DimStyle);
    public static readonly RelationKind InGroup = new(ModelComponentType.Group);
    public static readonly RelationKind InstanceOf = new(ModelComponentType.InstanceDefinition);
    public static readonly RelationKind MemberOf = new(ModelComponentType.InstanceDefinition);
    public static readonly RelationKind ChildOf = new(ModelComponentType.Layer);
    public static readonly RelationKind LayerMaterial = new(ModelComponentType.Material);
    public static readonly RelationKind LayerLinetype = new(ModelComponentType.LinePattern);

    public ModelComponentType Target { get; }
}

public sealed record ComponentRelation(ComponentIdentity Source, ComponentIdentity Target, RelationKind Kind) : IEdge<ComponentIdentity>;

public sealed record DanglingLink(Guid Source, RelationKind Kind, Either<int, Guid> Reference);

public sealed record ArchiveGraph(IBidirectionalGraph<ComponentIdentity, ComponentRelation> Components, Seq<DanglingLink> Dangling, HashMap<Guid, string> Sources) {
    private static readonly FrozenSet<ModelComponentType> s_targets = RelationKind.Items.Select(static kind => kind.Target).ToFrozenSet();

    public Seq<ComponentIdentity> Unreferenced
        => toSeq(Components.Vertices.Where(vertex => s_targets.Contains(vertex.Type) && Components.IsInEdgesEmpty(vertex))).Strict();

    public HashMap<RelationKind, int> Coverage
        => LanguageExt.HashMap.createRange(Components.Edges.CountBy(static edge => edge.Kind));
}

public sealed record ObjectFinding(Guid Id, Option<string> Log);

public sealed record ArchiveDiff(
    HashSet<ComponentIdentity> Added,
    HashSet<ComponentIdentity> Removed,
    HashSet<ComponentRelation> Linked,
    HashSet<ComponentRelation> Unlinked) {
    public static ArchiveDiff Of(ArchiveGraph before, ArchiveGraph after)
        => new(
            toHashSet(after.Components.Vertices.Where(vertex => !before.Components.ContainsVertex(vertex))),
            toHashSet(before.Components.Vertices.Where(vertex => !after.Components.ContainsVertex(vertex))),
            toHashSet(after.Components.Edges.Where(edge => !before.Components.ContainsEdge(edge))),
            toHashSet(before.Components.Edges.Where(edge => !after.Components.ContainsEdge(edge))));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Archives {

    // --- [SCOPES]

    public static IO<T> Read<T>(ArchiveSource source, Func<ArchiveRead, IO<T>> body)
        => use(source.Open(), static read => IO.lift(read.Model.Dispose)).Bind(body).Bracket();

    // --- [READS]

    public static IO<ArchiveGraph> Graph(File3dm archive)
        => from rows in IO.lift(() => Seq<System.Collections.Generic.IEnumerable<ModelComponent>>(
                   archive.AllLayers, archive.AllMaterials, archive.AllLinetypes, archive.AllHatchPatterns, archive.AllDimStyles, archive.AllGroups, archive.AllInstanceDefinitions, archive.Objects)
               .SelectMany(static table => Conversions.Rows(table))
               .Select(static row => (Identity: ComponentIdentity.Of(row), row.Index, row.IsSystemComponent, Links: Links(row), Source: Source(row))).ToArray())
           let vertices = rows.Where(static row => !row.IsSystemComponent).ToArray()
           let byId = vertices.ToLookup(static row => row.Identity.Id, static row => row.Identity)
           let byIndex = vertices.ToLookup(static row => (row.Identity.Type, row.Index), static row => row.Identity)
           let links = toSeq(rows.SelectMany(static row => row.Links).Select(link => (
                   from source in Optional(byId[link.Source].FirstOrDefault())
                   from target in Optional(link.Reference.Match(
                       Left: index => byIndex[(link.Kind.Target, index)].FirstOrDefault(),
                       Right: id => byId[id].FirstOrDefault(found => found.Type == link.Kind.Target)))
                   select new ComponentRelation(source, target, link.Kind)).ToEither(link)).ToArray()).PartitionSequence()
           let edges = links.Rights.ToLookup(static edge => edge.Source)
           select new ArchiveGraph(vertices.Select(static row => row.Identity).ToBidirectionalGraph(vertex => edges[vertex], allowParallelEdges: true), links.Lefts, toHashMap(toSeq(rows).Choose(static row => row.Source)));

    public static IO<Transform> Scaling(File3dm archive, RhinoDoc doc)
        => IO.lift(() => Conversions.Required(Conversions.Present(LengthUnit.Scale(archive.Settings.ModelUnits, doc.ModelUnits)).Filter(static scale => scale > 0d))
            .Map(static scale => Transform.Scale(Point3d.Origin, scale)));

    public static IO<Seq<ObjectFinding>> Verify(File3dm archive)
        => IO.lift(() => Conversions.Rows(archive.Objects).Choose(static item => item.Geometry switch {
            null => Some(new ObjectFinding(item.Id, None)),
            var geometry => geometry.IsValidWithLog(out string log) ? None : Some(new ObjectFinding(item.Id, Some(log))),
        }).Strict());

    // --- [WRITES]

    public static IO<Unit> Embed(File3dm archive, InputPath path)
        => Products.Accepted(() => archive.EmbeddedFiles.Add(path));

    public static IO<Seq<OutputPath>> Extract(File3dm archive, string folder)
        => from candidates in IO.lift(() => Conversions.Rows(archive.EmbeddedFiles)
            .Traverse(file => OutputPath.Of(Path.Join(folder, Path.GetFileName(file.Filename.Replace('\\', Path.AltDirectorySeparatorChar)))).Map(path => (File: file, Path: path)))
            .As())
           from rows in IO.lift(Conversions.Unique(candidates, static row => (string)row.Path, StringComparer.OrdinalIgnoreCase))
           from saved in IO.lift(Products.Each(rows, static (row, index) => Fault.Unless(row.File.SaveToFile(row.Path), RhinoReason.Unwritable, (string)row.Path, index)))
           select rows.Map(static row => row.Path);

    public static IO<StepOutcome> Persist(File3dm archive, OutputPath path, File3dmWriteOptions options)
        => StepOutcome.Write(path, target => IO.lift(() =>
            archive.WriteWithLog(target, options, out string log) ? Fin.Succ(unit) : Fault.Of(RhinoReason.Unwritable, target, inner: Error.New(log))));

    // --- [REFERENCES]

    private static Seq<DanglingLink> Links(ModelComponent component)
        => component switch {
            File3dmObject { Id: var id, Attributes: var held, Geometry: var geometry } => Seq(
                    Link(id, RelationKind.OnLayer, held.LayerIndex),
                    Link(id, RelationKind.UsesMaterial, Conversions.Present(held.MaterialSource is ObjectMaterialSource.MaterialFromObject, held.MaterialIndex).Bind(Conversions.Present)),
                    Link(id, RelationKind.UsesLinetype, Conversions.Present(held.LinetypeSource is ObjectLinetypeSource.LinetypeFromObject, held.LinetypeIndex).Bind(Conversions.Present)),
                    geometry switch {
                        Hatch hatch => Link(id, RelationKind.UsesHatchPattern, hatch.PatternIndex),
                        AnnotationBase annotation => Link(id, RelationKind.UsesDimensionStyle, annotation.DimensionStyleId),
                        InstanceReferenceGeometry placed => Link(id, RelationKind.InstanceOf, placed.ParentIdefId),
                        _ => None,
                    }).Somes() + Conversions.Rows(held.GetGroupList()).Choose(group => Link(id, RelationKind.InGroup, group)).Strict(),
            Layer layer => Seq(
                Link(layer.Id, RelationKind.ChildOf, layer.ParentLayerId),
                Link(layer.Id, RelationKind.LayerMaterial, layer.RenderMaterialIndex),
                Link(layer.Id, RelationKind.LayerLinetype, layer.LinetypeIndex)).Somes(),
            InstanceDefinitionGeometry definition => Conversions.Rows(definition.GetObjectIds()).Choose(member => Link(member, RelationKind.MemberOf, definition.Id)).Strict(),
            _ => [],
        };

    private static Option<(Guid Id, string Archive)> Source(ModelComponent component)
        => component is InstanceDefinitionGeometry { IsLinkedType: true } definition ? Some((definition.Id, definition.SourceArchive)) : None;

    private static Option<DanglingLink> Link(Guid source, RelationKind kind, int index) => Link(source, kind, Conversions.Present(index));

    private static Option<DanglingLink> Link(Guid source, RelationKind kind, Option<int> index) => index.Map(held => new DanglingLink(source, kind, held));

    private static Option<DanglingLink> Link(Guid source, RelationKind kind, Guid id) => Conversions.Present(id).Map(held => new DanglingLink(source, kind, held));
}
