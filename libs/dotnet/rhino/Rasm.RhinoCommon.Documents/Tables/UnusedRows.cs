using QuikGraph;
using Rasm.RhinoCommon.Documents.Blocks;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Files;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.Traversals;
using Rhino;
using Rhino.DocObjects;

namespace Rasm.RhinoCommon.Documents.Tables;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record UnusedRows {
    private sealed record RowTable(ModelComponentType Type, Func<RhinoDoc, Seq<ModelComponent>> Live, Func<RhinoDoc, Guid, IO<Unit>> Remove) {
        public static RowTable Of<T>(ModelComponentType type, Table<T> table) where T : ModelComponent
            => new(type, doc => table.Live(doc).Map<ModelComponent>(static row => row),
                (doc, id) => table.Find(doc, id).Bind(row => table.Removed(doc, row, Prune.Delete)).Map(static _ => unit));
    }

    private static readonly ComponentIdentity s_document = new(Guid.Empty, ModelComponentType.Unset);

    private static readonly Seq<RowTable> s_tables = [
        new RowTable(ModelComponentType.InstanceDefinition,
            static doc => Conversions.Rows(doc.InstanceDefinitions.GetList(ignoreDeleted: true)).Map<ModelComponent>(static row => row),
            static (doc, id) => Definitions.Local(doc, id).Bind(row => Definitions.Removed(doc, row.Index, Prune.Delete)).Bracket()),
        RowTable.Of(ModelComponentType.Layer, Layers.Table),
        new RowTable(ModelComponentType.Group,
            static doc => Conversions.Rows(doc.Groups).Filter(static row => !row.IsDeleted).Map<ModelComponent>(static row => row),
            static (doc, id) => Groups.Remove(doc, id).Map(static _ => unit)),
        RowTable.Of(ModelComponentType.DimStyle, DimensionStyles.Table),
        RowTable.Of(ModelComponentType.SectionStyle, SectionStyles.Table),
        RowTable.Of(ModelComponentType.HatchPattern, HatchPatterns.Table),
        RowTable.Of(ModelComponentType.LinePattern, Linetypes.Table),
        .. OperatingSystem.IsLinux() ? Seq<RowTable>() : [RowTable.Of(ModelComponentType.PageViewGroup, PageViewGroups.Table)],
    ];

    public ArrayBidirectionalGraph<ComponentIdentity, ComponentRelation> Relations { get; }

    public Seq<(ComponentIdentity Identity, string Name)> Rows { get; }

    public HashMap<ModelComponentType, int> Counts => LanguageExt.HashMap.createRange(Rows.CountBy(static row => row.Identity.Type));

    private UnusedRows(
        IBidirectionalGraph<ComponentIdentity, ComponentRelation> relations, Seq<(ComponentIdentity Identity, string Name)> rows, Func<ComponentIdentity, bool> kept) {
        HashSet<ComponentIdentity> used = relations.Components.All.Fold(HashSet<ComponentIdentity>(), (held, component) =>
            component.Exists(row => kept(row) || relations.InEdges(row).Any(edge => held.Contains(edge.Source))) ? held.AddRange(component) : held);
        Rows = rows.Filter(row => !used.Contains(row.Identity)).Strict();
        Relations = Rows.Map(static row => row.Identity)
            .ToBidirectionalGraph(row => relations.OutEdges(row).Where(edge => !used.Contains(edge.Target)), allowParallelEdges: true).ToArrayBidirectionalGraph();
    }

    public UnusedRows Keeping(Func<ComponentIdentity, bool> kept) => new(Relations, Rows, kept);

    // --- [READS]

    public static IO<UnusedRows> Read(RhinoDoc doc)
        => IO.lift(() => {
            Seq<ModelComponent> live = Live(doc);
            Seq<(ComponentIdentity Identity, string Name)> rows = live.Map(static row => (ComponentIdentity.Of(row), row is Layer layer ? layer.FullPath : row.Name)).Strict();
            FrozenSet<ComponentIdentity> identities = rows.Map(static row => row.Identity).ToFrozenSet();
            FrozenDictionary<(ModelComponentType Type, int Index), ComponentIdentity> indexed = live.ToFrozenDictionary(static row => (row.ComponentType, row.Index), ComponentIdentity.Of);
            ILookup<ComponentIdentity, ComponentRelation> relations = Uses(doc, live)
                .Choose(use => use.Link.Reference.Match(
                        Left: index => indexed.TryGetValue((use.Link.Kind.Target, index), out ComponentIdentity? found) ? Some(found) : None,
                        Right: id => Some(new ComponentIdentity(id, use.Link.Kind.Target)).Filter(identities.Contains))
                    .Map(target => new ComponentRelation(use.User, target, use.Link.Kind)))
                .ToLookup(static relation => relation.Source);
            FrozenSet<ComponentIdentity> held = live.Filter(row => row.IsReference || row switch {
                Layer layer => layer.Index == doc.Layers.CurrentLayerIndex,
                Linetype linetype => linetype.Index == doc.Linetypes.CurrentLinetypeIndex,
                HatchPattern pattern => pattern.Index == doc.HatchPatterns.CurrentHatchPatternIndex || HatchPatterns.BuiltIn(pattern),
                DimensionStyle style => style.Index == doc.DimStyles.CurrentIndex,
                PageViewGroup pages => pages.MemberCount is not 0,
                _ => false,
            }).Map(ComponentIdentity.Of).Concat(relations[s_document].Select(static relation => relation.Target)).ToFrozenSet();
            return new UnusedRows(rows.Map(static row => row.Identity).ToBidirectionalGraph(row => relations[row], allowParallelEdges: true), rows, held.Contains);
        }).OnMainThread;

    internal static HashSet<int> Used(RhinoDoc doc, ModelComponentType type)
        => toHashSet(Uses(doc, Live(doc)).Filter(use => use.Link.Kind.Target == type)
            .Choose(static use => use.Link.Reference.Match(Left: static index => Some(index), Right: static _ => Option<int>.None)));

    private static Seq<ModelComponent> Live(RhinoDoc doc) => s_tables.Bind(table => table.Live(doc)).Strict();

    private static Seq<(ComponentIdentity User, DanglingLink Link)> Uses(RhinoDoc doc, Seq<ModelComponent> rows) {
        Seq<RhinoObject> objects = Conversions.Rows(doc.Objects.GetObjectList(new ObjectEnumeratorSettings {
            NormalObjects = true,
            LockedObjects = true,
            HiddenObjects = true,
            IdefObjects = true,
            DeletedObjects = true,
            ReferenceObjects = true,
            IncludeLights = true,
            IncludeMarkups = true,
        }));
        Seq<int> retained = objects.Choose(static drawn => {
            using SectionStyle? section = drawn.Attributes.GetCustomSectionStyle();
            return Optional(section).Map(static style => style.HatchIndex);
        }) + Conversions.Rows(doc.SectionStyles).Filter(static style => style.IsDeleted).Map(static style => style.HatchIndex);
        return (retained.Bind(static index => Indexed(s_document, RelationKind.SectionHatch, index))
                + objects.Filter(static drawn => !drawn.IsDeleted && !drawn.IsInstanceDefinitionGeometry).Bind(static drawn => Drawn(s_document, drawn)))
            .Distinct().Map(static link => (User: s_document, Link: link)).Strict()
            + rows.Bind(static row => {
                ComponentIdentity user = ComponentIdentity.Of(row);
                return (row switch {
                    InstanceDefinition definition => Conversions.Rows(definition.GetObjects()).Bind(member => Drawn(user, member)).Distinct(),
                    Layer layer => ArchiveGraph.Relations(user, layer) + Indexed(user, RelationKind.LayerSection, layer.SectionStyleIndex),
                    _ => ArchiveGraph.Relations(user, row),
                }).Map(link => (User: user, Link: link)).Strict();
            }).Strict();
    }

    private static Seq<DanglingLink> Drawn(ComponentIdentity user, RhinoObject drawn) {
        ObjectAttributes attributes = drawn.Attributes;
        using DimensionStyle? overriding = drawn.Geometry is AnnotationBase { HasPropertyOverrides: true } annotation ? annotation.DimensionStyle : null;
        return ArchiveGraph.Relations(user, drawn)
            + Indexed(user, RelationKind.UsesLinetype, drawn.IsInstanceDefinitionGeometry || attributes.LinetypeSource is ObjectLinetypeSource.LinetypeFromObject ? attributes.LinetypeIndex : -1)
            + Optional(overriding).ToSeq().Bind(RelationKind.Arrows).Map(arrow => new DanglingLink(user.Id, arrow.Kind, arrow.Target)).Strict();
    }

    private static Seq<DanglingLink> Indexed(ComponentIdentity user, RelationKind kind, int index)
        => Conversions.Present(index).Map(held => new DanglingLink(user.Id, kind, held)).ToSeq();

    // --- [REMOVAL]

    public IO<Seq<ComponentIdentity>> Purge(RhinoDoc doc)
        => (from current in Read(doc)
            let gone = current.Keeping(row => !Relations.ContainsVertex(row))
            from removed in unless(gone.Rows.IsEmpty, Commits.Write(doc, gone.Relations.Components.All
                .Bind(static component => toSeq(component.OrderBy(static row => row.Type is not ModelComponentType.DimStyle)))
                .IterM(row => s_tables.First(table => table.Type == row.Type).Remove(doc, row.Id)))).As()
            select gone.Rows.Map(static row => row.Identity).Strict()).OnMainThread;
}
