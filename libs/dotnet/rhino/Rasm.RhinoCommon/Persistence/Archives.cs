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

    // --- [KINDS]

    public static readonly RelationKind OnLayer = From<File3dmObject>(ModelComponentType.Layer, static item => At(item.Attributes.LayerIndex));
    public static readonly RelationKind UsesMaterial = From<File3dmObject>(ModelComponentType.Material, static item =>
        item.Attributes.MaterialSource is ObjectMaterialSource.MaterialFromObject ? At(item.Attributes.MaterialIndex) : []);
    public static readonly RelationKind UsesLinetype = From<File3dmObject>(ModelComponentType.LinePattern, static item =>
        item.Attributes.LinetypeSource is ObjectLinetypeSource.LinetypeFromObject ? At(item.Attributes.LinetypeIndex) : []);
    public static readonly RelationKind UsesHatchPattern = From<File3dmObject>(ModelComponentType.HatchPattern, static item => item.Geometry is Hatch hatch ? At(hatch.PatternIndex) : []);
    public static readonly RelationKind UsesDimensionStyle = From<File3dmObject>(ModelComponentType.DimStyle, static item => item.Geometry is AnnotationBase annotation ? At(annotation.DimensionStyleId) : []);
    public static readonly RelationKind InGroup = From<File3dmObject>(ModelComponentType.Group, static item => Conversions.Rows(item.Attributes.GetGroupList()).Map(Left<int, Guid>));
    public static readonly RelationKind InstanceOf = From<File3dmObject>(ModelComponentType.InstanceDefinition, static item => item.Geometry is InstanceReferenceGeometry placed ? At(placed.ParentIdefId) : []);
    public static readonly RelationKind MemberOf = new(ModelComponentType.InstanceDefinition, typeof(InstanceDefinitionGeometry), static component =>
        component is InstanceDefinitionGeometry definition
            ? Conversions.Rows(definition.GetObjectIds()).Map(member => (member, Right<int, Guid>(definition.Id)))
            : []);
    public static readonly RelationKind ChildOf = From<Layer>(ModelComponentType.Layer, static layer => At(layer.ParentLayerId));
    public static readonly RelationKind LayerMaterial = From<Layer>(ModelComponentType.Material, static layer => At(layer.RenderMaterialIndex));
    public static readonly RelationKind LayerLinetype = From<Layer>(ModelComponentType.LinePattern, static layer => At(layer.LinetypeIndex));

    internal ModelComponentType Target { get; }
    internal Type Source { get; }
    internal Func<ModelComponent, Seq<(Guid Source, Either<int, Guid> Reference)>> Read { get; }

    // --- [REFERENCES]

    private static RelationKind From<T>(ModelComponentType target, Func<T, Seq<Either<int, Guid>>> references) where T : ModelComponent
        => new(target, typeof(T), component => component is T row ? references(row).Map(reference => (row.Id, reference)) : []);

    private static Seq<Either<int, Guid>> At(int index) => Conversions.Present(index).Map(Left<int, Guid>).ToSeq();

    private static Seq<Either<int, Guid>> At(Guid id) => Conversions.Present(id).Map(Right<int, Guid>).ToSeq();
}

public sealed record ComponentRelation(ComponentIdentity Source, ComponentIdentity Target, RelationKind Kind) : IEdge<ComponentIdentity>;

public sealed record DanglingLink(Guid Source, RelationKind Kind, Either<int, Guid> Reference);

public sealed record ArchiveGraph(ArrayBidirectionalGraph<ComponentIdentity, ComponentRelation> Components, Seq<DanglingLink> Dangling, HashMap<Guid, string> Sources) {
    public Seq<ComponentIdentity> Unreferenced
        => toHashSet(toSeq(RelationKind.Items).Map(static kind => kind.Target)) switch {
            var targets => toSeq(Components.Vertices).Filter(vertex => Components.IsInEdgesEmpty(vertex) && targets.Contains(vertex.Type)).Strict(),
        };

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
        => (toHashSet(before.Components.Vertices), toHashSet(after.Components.Vertices), toHashSet(before.Components.Edges), toHashSet(after.Components.Edges)) switch {
            var (was, now, wasLinked, nowLinked) => new(now.Except(was), was.Except(now), nowLinked.Except(wasLinked), wasLinked.Except(nowLinked)),
        };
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
               .Bind(static table => Conversions.Rows(table)).Strict())
           let vertices = rows.Filter(static component => !component.IsSystemComponent)
               .Map(static component => (Identity: new ComponentIdentity(component.Id, component.ComponentType), component.Index)).Strict()
           let byType = rows.ToLookup(static component => component.GetType())
           let byId = toHashMap(vertices.Map(static vertex => (vertex.Identity.Id, vertex.Identity)))
           let byIndex = toHashMap(vertices.Map(static vertex => ((vertex.Identity.Type, vertex.Index), vertex.Identity)))
           let resolved = (from kind in toSeq(RelationKind.Items)
                           from reference in toSeq(byType[kind.Source]).Bind(kind.Read)
                           let edge = from source in byId.Find(reference.Source)
                                      from target in reference.Reference.Match(Left: index => byIndex.Find((kind.Target, index)),
                                          Right: id => byId.Find(id).Filter(target => target.Type == kind.Target))
                                      select new ComponentRelation(source, target, kind)
                           select edge.ToEither(() => new DanglingLink(reference.Source, kind, reference.Reference))).PartitionSequence()
           let outEdges = resolved.Rights.ToLookup(static edge => edge.Source)
           select new ArchiveGraph(
               vertices.Map(static vertex => vertex.Identity).ToBidirectionalGraph(vertex => outEdges[vertex], allowParallelEdges: true).ToArrayBidirectionalGraph(),
               resolved.Lefts,
               toHashMap(byType[typeof(InstanceDefinitionGeometry)].OfType<InstanceDefinitionGeometry>()
                   .Where(static definition => definition.IsLinkedType).Select(static definition => (definition.Id, definition.SourceArchive))));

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
}
