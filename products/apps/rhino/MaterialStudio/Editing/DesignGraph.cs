using System.Numerics;
using MaterialStudio.Surfaces;
using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Properties;
using Rasm.Imaging.Patterns;
using Rasm.Materials;
using Rasm.Materials.Designs;
using Rasm.RhinoCommon;
using Rasm.RhinoCommon.Materials;
using Rasm.RhinoCommon.PlugIns.Input;
using Rasm.RhinoCommon.Render.Materials;
using Rasm.Skia;
using Rasm.Skia.Controls.Forms;
using Rasm.Skia.Figures;
using Rasm.Skia.Interactions;
using Rasm.Skia.Layout;
using Rasm.Skia.NodeGraphs;
using Rasm.Skia.Styling;
using SkiaSharp;

namespace MaterialStudio.Editing;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record GraphView {
    public Selection Chosen { get; init; } = Selection.Unselected;
    public HashSet<Key> Collapsed { get; init; }
    public Option<PlotPlane> Seen { get; init; }
    public Option<MaterialDesign> Taken { get; init; }

    internal GraphView Rested => new() { Taken = Taken };
}

// --- [COMPOSITION] ---------------------------------------------------------------------

internal static class DesignGraph {
    private const float Height = 360f;

    private static readonly Key s_surface = new Key.Named("Surface");
    private static readonly Key s_field = new Key.Named("Field");
    private static readonly Key s_made = new Key.Named("Made");
    private static readonly Key s_on = new Key.Named("on");
    private static readonly GraphLayout s_layout = new() { Cell = new Vector2(200f, 22f), LayerGap = 56f };

    private static readonly Func<MaterialDesign, Graph> s_read = memo<MaterialDesign, Graph>(static design => {
        Seq<MaterialLink> links = design.Links;
        ILookup<string, MaterialInput> taken = links.ToLookup(static link => link.To, static link => link.Input, StringComparer.Ordinal);
        Seq<MaterialStep> stages = toSeq(design.Steps.DistinctBy(static step => step.Place, StringComparer.Ordinal)).Strict();
        Graph graph = new(
            (stages.Map(step => Node(step, s_surface)) + toSeq(design.Fields.DistinctBy(static step => step.Place, StringComparer.Ordinal)).Map(step => Node(step, s_field))).Strict(),
            toSeq(links.Map(static link => new Wire(new(new Key.Named(link.From), s_made), new(new Key.Named(link.To), new Key.Named(link.Input.Path))) {
                Label = link.Lane.Filter(static lane => lane is not (FieldLane.X or FieldLane.Each)).Map(static lane => lane.ToString()),
            }).DistinctBy(static wire => wire.Identity)).Strict()) {
            Frames = toSeq(stages.Choose(static step => step.Chain.Map(chain => (Chain: chain, Key: (Key)new Key.Named(step.Key)))).GroupBy(static held => held.Chain, static held => held.Key, StringComparer.Ordinal))
                .Map(static chain => new NodeFrame(new Key.Named(chain.Key).Under(s_made), chain.Key, toSeq(chain).Strict())).Strict(),
        };
        return graph with { Schema = new GraphSchema { Acyclic = graph.IsAcyclic } };

        GraphNode Node(MaterialStep step, Key made) => new(new Key.Named(step.Key), step.Title) {
            Inputs = toSeq(taken[step.Key].DistinctBy(static input => input.Path, StringComparer.Ordinal)).Map(Ported).Strict(), Outputs = [new Port(s_made, made) { Name = step.Kind }],
        };
    });

    internal static Group<StudioState> Rows { get; } = new() {
        Content = static (snapshot, words) => (from state in snapshot.Targets.Head
                                               from finish in state.Finish
                                               let graph = s_read(finish.Design)
                                               let chosen = toHashSet(state.Bench.Graph.Chosen.Ordered.Map(key => graph.FindWire(key).Map(static wire => wire.To.Node).IfNone(key)).Filter(key => graph.FindNode(key).IsSome))
                                               let rows = MaterialEditor.Of(MaterialGrouping.Stage, state.Measured.Measures).Under(StudioState.Designed).Content(snapshot, words)
                                               select chosen.IsEmpty || words.Value.Exists(static text => text.Length > 0) ? rows
                                                   : rows.Bind(static row => row.Preorder()).Filter(row => row is Group<StudioState> && row.Key.Exists(chosen.Contains))).IfNone([]),
    };

    private static IO<Unit> Picked(StudioState state, FaceHit hit)
        => (from material in new ReachedSurface(hit.Piece, [hit.Face]).Material(state.Document)
            from finish in IO.lift(() => MaterialFinish.Of(material).Bind(found => found.ToFin(Fault.Of(RhinoReason.Missing, nameof(MaterialFinish))))).OnMainThread
            from laid in TexturePlacement.Of(hit.Piece, finish.MappingChannel)
            from mapping in IO.lift(laid.ToFin(Fault.Of(RhinoReason.Missing, finish.MappingChannel)))
            from inversePlacement in IO.lift(() => hit.Piece.Placement.TryGetInverse(out Transform inverse) ? Fin.Succ(inverse) : Fault.Of(RhinoReason.Invalid, hit.Piece.Placement))
            from found in mapping.Evaluate([(inversePlacement * hit.At, hit.Piece.Placement.Transpose() * hit.Frame.ZAxis)]).OnMainThread
            from at in IO.lift(() => finish.Projected(finish.Formed).Local(state.Document) * found[0].Texture).OnMainThread
            let width = (float)finish.Formed.Meters
            let point = new Vector3((float)at.X, (float)(1d - at.Y), 0f) * width
            from design in DesignMaterial.Resolve(finish.Design, Some(state.Document))
            from library in MaterialLibrary.For(design)
            from program in use(library.Compile(design)).OffMainThread
            from sample in program.Sample(MaterialProperty.Stage, new[] { point }, finish.Formed / finish.Texels).OffMainThread
            from stage in IO.lift(design.Steps.At((int)sample[0].X - 1).ToFin(Fault.Of(RhinoReason.Missing, nameof(MaterialStep))))
            from opened in StudioState.Picked(state.Document, material).OnMainThread
            from chosen in state.Bring(bench => bench with { Graph = bench.Graph with { Chosen = new Selection.Many([new Key.Named(stage.Key)]) } })
            select chosen).Bracket();

    internal static Seq<Command<StudioState>> Actions { get; } = [
        Row.Run<StudioState>("Pick a Stage", static state => Placement.Asked(state, "Pick a surface to open the stage visible there",
            static hit => SurfaceTarget.Accepts(hit.Object), hit => Picked(state, hit))) with {
            Help = "Click a joint to edit the pointing, or click a brick to see the stage that shows on its face.",
        },
        Row.Change<StudioState>("Take Along", static state => state.Finish.ToFin(Fault.Of(RhinoReason.Missing, nameof(MaterialDesign))).Bind(finish => finish.Design.Lifted(Nodes(state))).Map(part => state.With(bench => bench with { Graph = bench.Graph with { Taken = Some(part) } }))) with {
            Shown = static state => !Nodes(state).IsEmpty,
            Help = "Hold the chosen stages and fields, to lay them on another material.",
        },
        Row.Change<StudioState>("Lay Here", static state => state.Bench.Graph.Taken.ToFin(Fault.Of(RhinoReason.Missing, nameof(MaterialDesign)))
            .Bind(part => StudioState.Designed.Changed(state, design => Laid(design, part, state.Bench.Graph.Chosen.Lead)))) with {
            Shown = static state => state.Bench.Graph.Taken.IsSome,
            Help = "Lay what you took along on the chosen stage, or on top of all.",
        },
    ];

    // --- [READING]

    private static readonly Func<(MaterialDesign Design, string Step), Seq<Port>> s_inputs
        = memo<(MaterialDesign Design, string Step), Seq<Port>>(static asked => asked.Design.Inputs(asked.Step).Map(Ported).Strict());

    private static readonly Func<MaterialListing, HashMap<Key, ListedMaterial>> s_listed = memo<MaterialListing, HashMap<Key, ListedMaterial>>(static listing =>
        toHashMap((listing.Materials + listing.Fields).Map(static material => ((Key)Kind(material), material))));

    private static readonly Func<MaterialDesign, Seq<GraphNode>> s_offered = memo<MaterialDesign, Seq<GraphNode>>(static design =>
        design.Library.Map(static library => library.Listing.Materials + library.Listing.Fields).IfFail([]).Map(material => {
            bool stage = material.Role != Some(MaterialRole.Field);
            return new GraphNode(new Key.Named(design.Unused(material.Title)), material.Title) {
                Kind = Kind(material), Inputs = stage ? [new Port(s_on, s_surface) { Required = true }] : [], Outputs = [new Port(s_made, stage ? s_surface : s_field)],
            };
        }).Strict());

    private static StateScope<StudioState, Graph> Scoped { get; } = new(static state => state.Finish.Map(finish => s_read(finish.Design) with { Collapsed = state.Bench.Graph.Collapsed })) {
        Write = Some<Func<StudioState, Graph, Fin<StudioState>>>(static (state, graph) => StudioState.Designed.Changed(state, design => graph.Since(s_read(design)) switch {
            ([], [], [], []) => design,
            var (added, removed, _, _) => added.Traverse(node => Listed(design, node).ToFin(Fault.Of(GraphReason.Missing, node.Title))
                    .Bind(material => design.Library.Bind(library => material.Open(library))).Map(part => (Name: Named(node.Key), Part: part))).As()
                .Bind(parts => design.Linked(graph.Wires.Map(static wire => (From: Named(wire.From.Node), To: Named(wire.To.Node), Input: Named(wire.To.Port))).Strict(), parts, removed.Map(static node => Named(node.Key)).Strict())),
        }).Map(next => next.With(bench => bench with { Graph = bench.Graph with { Collapsed = graph.Collapsed } }))),
    };

    private static Port Ported(MaterialInput input) => new(new Key.Named(input.Path), input.IsSurface ? s_surface : s_field) {
        Name = input.Title,
        Section = string.Join(", ", input.Section.Tail) is { Length: > 0 } section ? Some(section) : None,
        Help = input.Help,
        Required = input.IsSurface && input.Section.IsEmpty,
    };

    private static string Named(Key key) => key is Key.Named { Name: var name } ? name : key.Identifier;

    private static Key.Named Kind(ListedMaterial material) => new Key.Named(material.Name);

    private static Option<ListedMaterial> Listed(MaterialDesign design, GraphNode node)
        => node.Kind.Bind(kind => design.Library.ToOption().Bind(library => s_listed(library.Listing).Find(kind)));

    // --- [BRANCHES]

    private static Seq<string> Nodes(StudioState state)
        => state.Finish.ToSeq().Bind(finish => state.Bench.Graph.Chosen.Ordered.Filter(key => s_read(finish.Design).FindNode(key).IsSome).Map(Named)).Strict();

    private static Fin<MaterialDesign> Laid(MaterialDesign design, MaterialDesign part, Option<Key> at) {
        Graph graph = s_read(design);
        return design.With(part, at.Bind(key => graph.FindWire(key).Filter(static wire => wire.To.Port == s_on)
            || graph.ConnectedTo(key).Find(wire => wire.From.Node == key && wire.To.Port == s_on)).Map(static wire => Named(wire.To.Node)));
    }

    private static IO<DataTransfer> Written(MaterialDesign design, Seq<Key> keys)
        => from part in IO.lift(design.Lifted(keys.Map(Named).Strict()))
           from filed in new MaterialFinish(part).Filed
           from whole in IO.lift(MaterialDesign.Of(MaterialEdit.Lay(filed.Design)))
           select (DataTransfer)whole.To();

    // --- [DRAWING]

    internal static View Drawn(Form<StudioState> form)
        => new View.Flex(PhysicalAxis.Vertical, [
            .. (from state in form.State.Targets.Head from finish in state.Finish select Graphed(form.State, finish.Design)).ToSeq(),
            new View.Scroll(PhysicalAxis.Vertical, form).Grown(),
        ]) { Gap = Gap.Group }.Grown();

    private static Property<StudioState, T> Held<T>(string name, Func<GraphView, Option<T>> read, Func<GraphView, T, GraphView> write) where T : notnull
        => new(new Key.Named(name).Under(new Key.Named(nameof(GraphView))), name, state => read(state.Bench.Graph)) {
            Write = Some<Func<StudioState, T, Fin<StudioState>>>((state, value) => state.With(bench => bench with { Graph = write(bench.Graph, value) })),
        };

    private static View.Adaptive Graphed(Snapshot<StudioState> snapshot, MaterialDesign design)
        => new View.Adaptive(context => {
            PlotPlane whole = PlotPlane.Cartesian.FromBounds(new SKRect(0f, 0f, float.Max(context.Width, 1f), Height), PhysicalAxis.Vertical).ThrowIfFail();
            Bound<PlotPlane> seen = Held<PlotPlane>(nameof(GraphView.Seen), view => view.Seen.Bind(plane => Fitted(plane, whole)), static (view, plane) => view with { Seen = plane }).In(snapshot);
            return new NodeGraph(Scoped.In(snapshot), new Interaction.Navigate(seen with { Default = whole }) { Natural = Vector2.One }) {
                Layout = s_layout,
                Chosen = Held<Selection>(nameof(GraphView.Chosen), static view => view.Chosen, static (view, chosen) => view with { Chosen = chosen }).In(snapshot),
                Inputs = node => s_inputs((design, Named(node.Key))),
                Offered = _ => s_offered(design),
                Face = node => Listed(design, node).Map(static material => new Item<GraphNode>(material.Title) {
                    Section = material.Kind || material.Family, Note = material.Source, Terms = material.Terms,
                }).IfNone(() => new Item<GraphNode>(node.Title)),
                Copied = Some<Func<Seq<Key>, IO<DataTransfer>>>(keys => Written(design, keys)),
                Pasted = Some<Func<DataTransfer, Option<Key>, Fin<IO<Unit>>>>((transfer, at) => transfer switch {
                    string text => design.Library.Bind(library => library.Design(text)).Map(part => StudioState.Designed.In(snapshot).Edited(
                        new Property<MaterialDesign, Unit>(new Key.Named(nameof(NodeGraph.Pasted)), "Lay copied stages", static _ => None), new Edit<MaterialDesign>(EditPhase.Commit, held => Laid(held, part, at)))),
                    _ => Fault.Of(SkiaReason.Unfit, transfer),
                }),
                Arranges = false,
                Marquee = Marquee.Box,
                Minimap = context.Width > 2f * s_layout.Cell.X,
            };
        }) { Height = new Sizing.Fixed(new StyleLength(Height)), Width = Sizing.Fill, StaysWhileHeld = true };

    private static Option<PlotPlane> Fitted(PlotPlane seen, PlotPlane whole)
        => from up in seen.Dimension(PhysicalAxis.Vertical)
           from across in whole.Dimension(PhysicalAxis.Horizontal)
           let scale = float.Abs(up.Domain.Span) / Height
           let extent = new Vector2(float.Abs(across.Domain.Span), Height) * scale
           from plane in whole.WithBounds(SKRect.Create(seen.Center - extent / 2f, new SKSize(extent)))
           select plane;
}
