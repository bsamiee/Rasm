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
        => from layers in IO.lift(() => Conversions.Rows(archive.AllLayers))
           from definitions in IO.lift(() => Conversions.Rows(archive.AllInstanceDefinitions))
           from indexed in IO.lift(() => Seq<System.Collections.Generic.IEnumerable<ModelComponent>>(
                   layers, archive.AllMaterials, archive.AllLinetypes, archive.AllHatchPatterns, archive.AllDimStyles, archive.AllGroups, definitions)
               .SelectMany(static table => table).Where(static component => !component.IsSystemComponent)
               .Select(static component => (Identity: ComponentIdentity.Of(component), component.Index)).ToArray())
           from placed in IO.lift(() => (from item in archive.Objects
                                         let identity = ComponentIdentity.Of(item)
                                         select (Identity: identity, References: Reference.Of(identity.Id, item.Attributes, item.Geometry))).ToArray())
           from owned in IO.lift(() => layers.SelectMany(static layer => Reference.Of(layer)).Concat(definitions.SelectMany(static definition => Reference.Of(definition))).ToArray())
           let byId = indexed.Select(static row => row.Identity).Concat(placed.Select(static row => row.Identity)).ToDictionary(static identity => identity.Id)
           let byIndex = indexed.ToFrozenDictionary(static row => (row.Identity.Type, row.Index), static row => row.Identity)
           let links = placed.SelectMany(static row => row.References).Concat(owned).Where(static reference => reference.Stated)
               .Select(reference => (Reference: reference, Edge: reference.Resolved(byId, byIndex))).ToArray()
           from graph in IO.lift(() => {
               BidirectionalGraph<ComponentIdentity, ComponentRelation> held = new(allowParallelEdges: true, byId.Count);
               held.AddVertexRange(byId.Values);
               held.AddEdgeRange(toSeq(links).Choose(static link => link.Edge));
               return held;
           })
           select new ArchiveGraph(
               graph,
               toSeq(links.Where(static link => link.Edge.IsNone).Select(static link => link.Reference.Dangling)).Strict(),
               toHashMap(definitions.Filter(static definition => definition.IsLinkedType).Map(static definition => (definition.Id, definition.SourceArchive))));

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

    private readonly record struct Reference(RelationKind Kind, Guid Source, int Index, Guid Id) {
        private Reference(RelationKind kind, Guid source, int index) : this(kind, source, index, Guid.Empty) { }

        private Reference(RelationKind kind, Guid source, Guid id) : this(kind, source, -1, id) { }

        public bool Stated => Index >= 0 || Id != Guid.Empty;

        public DanglingLink Dangling => new(Source, Kind, Index >= 0 ? Left<int, Guid>(Index) : Right<int, Guid>(Id));

        public static Reference[] Of(Guid source, ObjectAttributes attributes, GeometryBase? geometry) => [
            new(RelationKind.OnLayer, source, attributes.LayerIndex),
            new(RelationKind.UsesMaterial, source, attributes.MaterialSource is ObjectMaterialSource.MaterialFromObject ? attributes.MaterialIndex : -1),
            new(RelationKind.UsesLinetype, source, attributes.LinetypeSource is ObjectLinetypeSource.LinetypeFromObject ? attributes.LinetypeIndex : -1),
            geometry switch {
                Hatch hatch => new(RelationKind.UsesHatchPattern, source, hatch.PatternIndex),
                AnnotationBase annotation => new(RelationKind.UsesDimensionStyle, source, annotation.DimensionStyleId),
                InstanceReferenceGeometry placed => new(RelationKind.InstanceOf, source, placed.ParentIdefId),
                _ => new(RelationKind.InstanceOf, source, Guid.Empty),
            },
            .. (attributes.GetGroupList() ?? []).Select(group => new Reference(RelationKind.InGroup, source, group)),
        ];

        public static Reference[] Of(Layer layer) => [
            new(RelationKind.ChildOf, layer.Id, layer.ParentLayerId),
            new(RelationKind.LayerMaterial, layer.Id, layer.RenderMaterialIndex),
            new(RelationKind.LayerLinetype, layer.Id, layer.LinetypeIndex),
        ];

        public static Reference[] Of(InstanceDefinitionGeometry definition)
            => [.. (definition.GetObjectIds() ?? []).Select(member => new Reference(RelationKind.MemberOf, member, definition.Id))];

        public Option<ComponentRelation> Resolved(System.Collections.Generic.Dictionary<Guid, ComponentIdentity> byId, FrozenDictionary<(ModelComponentType Type, int Index), ComponentIdentity> byIndex)
            => byId.TryGetValue(Source, out ComponentIdentity? source)
                && (Index >= 0 ? byIndex.TryGetValue((Kind.Target, Index), out ComponentIdentity? target) : byId.TryGetValue(Id, out target) && target.Type == Kind.Target)
                ? new ComponentRelation(source, target, Kind)
                : None;
    }
}
