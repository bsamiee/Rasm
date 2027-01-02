using QuikGraph;
using Rasm.RhinoCommon.Documents.Blocks;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Files;
using Rasm.Traversals;
using Rhino;
using Rhino.DocObjects;
using Rhino.Render;

namespace Rasm.RhinoCommon.Documents.Tables;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record UnusedRows {
    private sealed record RowTable(ModelComponentType Type, Func<RhinoDoc, Seq<(ModelComponent Row, bool Stays)>> Live, Func<RhinoDoc, Guid, IO<Unit>> Remove) {
        public static RowTable Of<T>(Table<T> table) where T : ModelComponent, new()
            => new(ComponentRef.Kind<T>(), doc => table.Live(doc).Map(row => ((ModelComponent)row, row.IsReference || table.Stays(doc, row))),
                (doc, id) => table.Find(doc, id).Bind(row => table.Removed(doc, row, Prune.Delete)).Map(static _ => unit));
    }

    private static readonly ComponentIdentity s_document = new(Guid.Empty, ModelComponentType.Unset);

    private static readonly Seq<RowTable> s_tables = [
        new RowTable(ModelComponentType.InstanceDefinition,
            static doc => Conversions.Rows(doc.InstanceDefinitions.GetList(ignoreDeleted: true)).Map(static row => ((ModelComponent)row, row.IsReference)),
            static (doc, id) => Definitions.Local(doc, id).Bind(row => Definitions.Removed(doc, row.Index, Prune.Delete)).Bracket()),
        RowTable.Of(Layers.Table),
        new RowTable(ModelComponentType.Group,
            static doc => Conversions.Rows(doc.Groups).Filter(static row => !row.IsDeleted).Map(static row => ((ModelComponent)row, row.IsReference)),
            static (doc, id) => Groups.Remove(doc, id).Map(static _ => unit)),
        new RowTable(ModelComponentType.Material,
            static doc => Conversions.Rows(doc.Materials).Filter(static row => !row.IsDeleted).Map(row => ((ModelComponent)row,
                row.IsReference || row.IsDefaultMaterial || row.Index == doc.Materials.CurrentMaterialIndex || row.UseCount > 0)),
            static (doc, id) => new ComponentRef<Material>(id).Find(doc).Bind(row => EditTransaction.Recorded(
                Scopes.Acquired(IO.lift(() => new Material(row))), Calls.Accepted(() => doc.Materials.Delete(row)),
                (copy, _) => Calls.Accepted(() => doc.Materials.Add(copy) >= 0)))),
        RowTable.Of(DimensionStyles.Table),
        RowTable.Of(SectionStyles.Table),
        RowTable.Of(HatchPatterns.Table),
        RowTable.Of(Linetypes.Table),
        .. OperatingSystem.IsLinux() ? Seq<RowTable>() : [RowTable.Of(PageViewGroups.Table)],
    ];

    public ArrayBidirectionalGraph<ComponentIdentity, ComponentRelation> Relations { get; }
    public Seq<(ComponentIdentity Identity, string Name)> Rows { get; }

    private UnusedRows(
        IBidirectionalGraph<ComponentIdentity, ComponentRelation> relations, Seq<(ComponentIdentity Identity, string Name)> rows,
        Func<ComponentIdentity, bool> kept, CancellationToken cancellationToken) {
        HashSet<ComponentIdentity> used = relations.Components(cancellationToken).All.Fold(HashSet<ComponentIdentity>(), (held, component) =>
            component.Exists(row => kept(row) || relations.InEdges(row).Any(edge => held.Contains(edge.Source))) ? held.AddRange(component) : held);
        Rows = rows.Filter(row => !used.Contains(row.Identity)).Strict();
        Relations = Rows.Map(static row => row.Identity)
            .ToBidirectionalGraph(row => relations.OutEdges(row).Where(edge => !used.Contains(edge.Target)), allowParallelEdges: true).ToArrayBidirectionalGraph();
    }

    public HashMap<ModelComponentType, int> Counts => LanguageExt.HashMap.createRange(Rows.CountBy(static row => row.Identity.Type));

    public UnusedRows Keeping(Func<ComponentIdentity, bool> kept, CancellationToken cancellationToken = default) => new(Relations, Rows, kept, cancellationToken);

    public static IO<UnusedRows> Read(RhinoDoc doc)
        => IO.lift(environment => {
            Seq<(ModelComponent Row, bool Stays)> held = s_tables.Bind(table => table.Live(doc)).Strict();
            Seq<ModelComponent> live = held.Map(static row => row.Row).Strict();
            Seq<(ComponentIdentity Identity, string Name)> rows = live.Map(static row => (ComponentIdentity.Of(row), row is Layer layer ? layer.FullPath : row.Name)).Strict();
            FrozenSet<ComponentIdentity> identities = rows.Map(static row => row.Identity).ToFrozenSet();
            FrozenDictionary<(ModelComponentType Type, int Index), ComponentIdentity> indexed = live.ToFrozenDictionary(static row => (row.ComponentType, row.Index), ComponentIdentity.Of);
            ILookup<ComponentIdentity, ComponentRelation> relations = Uses(doc, live)
                .Choose(use => use.Link.Reference.Match(
                        Left: index => indexed.TryGetValue((use.Link.Kind.Target, index), out ComponentIdentity? found) ? Some(found) : None,
                        Right: id => Some(new ComponentIdentity(id, use.Link.Kind.Target)).Filter(identities.Contains))
                    .Map(target => new ComponentRelation(use.User, target, use.Link.Kind)))
                .ToLookup(static relation => relation.Source);
            FrozenSet<ComponentIdentity> kept = held.Filter(static row => row.Stays).Map(static row => ComponentIdentity.Of(row.Row))
                .Concat(relations[s_document].Select(static relation => relation.Target)).ToFrozenSet();
            return new UnusedRows(rows.Map(static row => row.Identity).ToBidirectionalGraph(row => relations[row], allowParallelEdges: true), rows, kept.Contains, environment.Token);
        }).OnMainThread;

    public IO<Seq<ComponentIdentity>> Purge(RhinoDoc doc)
        => (from current in Read(doc)
            from token in IO.token
            let gone = current.Keeping(row => !Relations.ContainsVertex(row), token)
            from removed in unless(gone.Rows.IsEmpty, Commits.Write(doc, gone.Relations.Components(token).All
                .Bind(static component => toSeq(component.OrderBy(static row => row.Type is not ModelComponentType.DimStyle)))
                .IterM(row => s_tables.First(table => table.Type == row.Type).Remove(doc, row.Id)))).As()
            select gone.Rows.Map(static row => row.Identity).Strict()).OnMainThread;

    internal static Func<ModelComponent, bool> Used(RhinoDoc doc, ModelComponentType type) {
        Lazy<FrozenSet<Either<int, Guid>>> links = new(() => Uses(doc, s_tables.Bind(table => table.Live(doc)).Map(static row => row.Row).Strict())
            .Filter(use => use.Link.Kind.Target == type && use.Link.Kind != RelationKind.ChildOf).Map(static use => use.Link.Reference).ToFrozenSet());
        return row => links.Value.Contains(row.Index) || links.Value.Contains(row.Id);
    }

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
                + objects.Filter(static drawn => !drawn.IsDeleted && !drawn.IsInstanceDefinitionGeometry).Bind(drawn => Drawn(s_document, drawn, Style)))
            .Distinct().Map(static link => (User: s_document, Link: link)).Strict()
            + rows.Bind(row => {
                ComponentIdentity user = ComponentIdentity.Of(row);
                return (row switch {
                    InstanceDefinition definition => Conversions.Rows(definition.GetObjects()).Bind(member => Drawn(user, member, Style)).Distinct(),
                    Layer layer => ArchiveGraph.Relations(user, layer, Style) + Indexed(user, RelationKind.LayerSection, layer.SectionStyleIndex),
                    _ => ArchiveGraph.Relations(user, row, Style),
                }).Map(link => (User: user, Link: link)).Strict();
            }).Strict();

        DimensionStyle? Style(Guid id) => doc.DimStyles.Find(id, ignoreDeleted: false);
    }

    private static Seq<DanglingLink> Drawn(ComponentIdentity user, RhinoObject drawn, Func<Guid, DimensionStyle?> styles) {
        ObjectAttributes attributes = drawn.Attributes;
        return ArchiveGraph.Relations(user, drawn, styles)
            + Indexed(user, RelationKind.UsesLinetype, drawn.IsInstanceDefinitionGeometry || attributes.LinetypeSource is ObjectLinetypeSource.LinetypeFromObject ? attributes.LinetypeIndex : -1)
            + Conversions.Rows(drawn.SubobjectMaterialComponents)
                .Bind(face => Indexed(user, RelationKind.UsesMaterial, drawn.GetMaterial(face, Utilities.DefaultRenderPlugInId).Index));
    }

    private static Seq<DanglingLink> Indexed(ComponentIdentity user, RelationKind kind, int index)
        => Conversions.Present(index).Map(held => new DanglingLink(user.Id, kind, held)).ToSeq();
}
