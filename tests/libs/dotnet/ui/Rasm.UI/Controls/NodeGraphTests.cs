using System.Globalization;
using System.Numerics;
using Rasm.UI.Controls;
using Rasm.UI.Editing;
using Rasm.UI.Editing.Properties;
using Rasm.UI.Editing.Quantities;
using Rasm.UI.Media;
using Rasm.UI.Parts;
using Rasm.UI.Plotting;
using Rasm.UI.Styling;
using Rasm.UI.Tests.Styling;
using Rasm.UI.Typography;
using Xunit;

namespace Rasm.UI.Tests.Controls;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class NodeGraphTests {

    // --- [FIXTURES]

    private static Seq<View> Flattened(View root, Context context)
        => root.Cons((root switch {
            View.Flex flex => flex.Views,
            View.Grid grid => grid.Rows.Flatten(),
            View.List list => list.Keys.Map(list.Element),
            View.Scroll scroll => [scroll.Content],
            View.Layers layers => layers.Views,
            View.Fitted fitted => fitted.First.Cons(fitted.Others),
            View.Overflowing overflowing => overflowing.Views,
            View.Opening opening => [opening.Owner],
            View.Plotted plotted => plotted.Views.Map(static pinned => pinned.View),
            View.Component component => [component.Drawn(context)],
            View.Mark or View.Text or View.Glyph or View.Image or View.Native => [],
        }).Bind(child => Flattened(child, context)));

    private static Func<T, IO<Unit>> Observe<T>(Atom<Seq<T>> events) where T : notnull => value => events.SwapIO(prior => prior.Add(value)).Map(static _ => unit);

    private static T Latest<T>(Atom<Seq<Edit<T>>> events, T initial) where T : notnull => events.Value.Rev().Choose(static edit => edit.Value).Head.IfNone(initial);

    // --- [LAYOUT_AND_WIRING]

    [Fact]
    public void NodeGraphSugiyamaLayoutIsDeterministicAndPortWiringRespectsAcceptsAndMany() {
        using Shaping shaping = new();
        Context context = new(ThemeTests.Solved(ThemeTests.Appearance(shaping)), Phase.Of([]), Tier.Panel, new QuantityFormat(CultureInfo.InvariantCulture), 400f);
        Key n1 = new Key.Named("n1");
        Key n2 = new Key.Named("n2");
        Key n3 = new Key.Named("n3");
        Key outPort = new Key.Named("out");
        Key inSingle = new Key.Named("in-single");
        Key inMany = new Key.Named("in-many");
        Key inOther = new Key.Named("in-other");

        Seq<Wire> wires = [new(new Socket(n1, outPort), new Socket(n2, inSingle))];
        Atom<Seq<Edit<Seq<Wire>>>> rewired = Atom(Seq<Edit<Seq<Wire>>>());
        PlotPlane.Cartesian plane = new(new Axis.Linear(new AxisRange(0f, 400f)), new Axis.Linear(new AxisRange(0f, 300f)));
        Seq<GraphNode> nodes = [
            new(n1, n1.Identifier) { Outputs = [new Port(outPort, new DataSeries(0))] },
            new(n2, n2.Identifier) { Inputs = [new Port(inSingle, new DataSeries(0)), new Port(inMany, new DataSeries(0)) { Many = true }, new Port(inOther, new DataSeries(1))] },
            new(n3, n3.Identifier) { Outputs = [new Port(outPort, new DataSeries(0))] },
        ];
        NodeGraph Make(Seq<Wire> current)
            => new(nodes, new Vector2(80f, 24f), new Part.Navigate(new Bound<PlotPlane>(new Key.Named("view"), "View", Some<PlotPlane>(plane), static _ => unitIO))) {
                Wires = new Bound<Seq<Wire>>(new Key.Named("wires"), "Wires", Some(current), Observe(rewired)) { Settable = true },
            };

        Assert.Equal(Make(wires).Layered, Make(wires).Layered);

        Seq<Drop> drops = Flattened(Make(wires).Drawn(context), context).Choose(static view => view.Behavior.Drop);
        Transfer fromN3 = new Transfer.Keys([Seq(n3, outPort)]);
        Seq<IO<Unit>> accepted = drops.Choose(drop => drop.Accepted(fromN3, None, Placement.Inside).ToOption());
        Assert.True(accepted.Count >= 2);
        accepted.Head.IfSome(static effect => effect.Run());
        Wire wired = Assert.Single(Latest(rewired, []));
        Assert.Equal(new Wire(new Socket(n3, outPort), new Socket(n2, inSingle)), wired);
    }
}
