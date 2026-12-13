using Grasshopper2.Components;
using Grasshopper2.Data;
using Grasshopper2.Data.Meta;
using Rasm.Grasshopper.Data;
using Grasshopper2.Doc;
using Grasshopper2.Parameters.Standard;
using Grasshopper2.Parameters;
using Rasm.Grasshopper.Widgets;
using Rasm.RhinoCommon;
using Rasm.Grasshopper.Components;
using Rasm.RhinoCommon.Widgets;
using Grasshopper2.Eto.Drawing;
using Grasshopper2.Parameters.Special;
using Grasshopper2.UI;
using Grasshopper2.UI.Skinning;
using Rasm.Grasshopper.Doc;
using Xunit;

namespace Rasm.Grasshopper.Tests.Widgets;

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class WidgetProbe : Component<WidgetProbe>, IComponentDefinition<WidgetProbe> {

    public WidgetProbe() { }

    public WidgetProbe(GrasshopperIO.IReader reader) : base(reader) { }

    public static Nomen DeclaredNomen => new("Widget Probe", "Reads a widget value at output coverage", "Tests", "Widgets");

    public static Func<IDataAccess, Fin<Unit>> Define(Ports<WidgetProbe> ports) {
        Func<IDataAccess, Fin<double>> input = ports.Item(new NumberParameter("Input", "I", "Coverage", Access.Item));
        WidgetInput<double> values = ports.WidgetInput(new NumberParameter("Values", "V", "Widget tree", Access.Tree), static (double state) => state, static (_, value) => value);
        Func<IDataAccess, double, Fin<double>> widget = ports.Widget(static _ => Widget.Empty, static _ => WidgetPresence.Shown, values);
        Func<IDataAccess, double, Unit> output = ports.Output(new NumberParameter("Read", "R", "Read widget value", Access.Item));
        return access =>
            from fallback in input(access)
            from value in widget(access, fallback)
            select output(access, value);
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

[Collection(typeof(Grasshopper2PlugIn))]
public sealed class WidgetsAndThemeTests {

    // --- [WIDGET_INPUTS]

    [Fact]
    public async Task WidgetReadsClampBothTwigAndItemToTheLastAvailableValue() {
        Seq<double> values = await RhinoHost.RunAsync((
            from document in use(static () => Document.NewInertDocument(), static held => IO.lift(held.Close))
            from component in DocumentEdits.Add(document, new WidgetProbe())
            from fed in IO.lift(() => {
                component.Parameters.Input(0).PersistentDataWeak = Garden.TreeFromArrays<double>([[2, 3, 5], [7, 11, 13], [17, 19, 23]]);
                component.Parameters.Input(1).PersistentDataWeak = Garden.TreeFromArrays<double>([[31, 37], [41]]);
            })
            from solved in Solutions.Run(document, SolutionMode.Headless)
            select toSeq(component.Parameters.Output(0).State.Data.Tree().TryConvert<double>(CancellationToken.None).AllItems).Strict()).Bracket());
        Assert.Equal(Seq(31d, 37d, 37d, 41d, 41d, 41d, 41d, 41d, 41d), values);
    }

    [Fact]
    public Task WidgetEditsPreserveBranchPathsAndMetadataWhenExtendingTheTree()
        => RhinoHost.RunAsync(IO.lift(static () => {
            MetaName label = MetaName.Create("Label");
            MetaData meta = label.Write(new MetaData(), "beam").ThrowIfFail();
            Paths paths = Paths.Zero + 5;
            NumberParameter parameter = new("Values", "V", "Widget tree", Access.Tree) {
                PersistentData = Garden.TreeFromArrays<double>(paths, [[3, 7]], [[meta, meta]]),
            };
            WidgetInput<double> input = WidgetInput<double>.Of(parameter, static value => value, static (_, value) => value);
            input.Write(HashMap((new WidgetAddress(0, 1), 11d), (new WidgetAddress(1, 0), 13d)));
            Tree<double> tree = parameter.PersistentData;
            Assert.Equal(paths.First, tree.Paths.First);
            Assert.Equal(paths.First.Offset(1, 1), tree.Paths.Last);
            Assert.Equal([3d, 11d, 13d], tree.AllItems);
            Assert.Equal(Some("beam"), label.Read<string>(tree.Twigs[0][1].Meta));
        }));

    // --- [PREFERENCES]

    [Fact]
    public async Task DetachedObjectPreferenceStoresValuesAndLeavesOtherPreferenceKeysUnchanged() {
        (int fallback, int stored, string otherName) = await RhinoHost.RunAsync(
            from relay in IO.lift(static () => new Relay())
            let count = GrasshopperPreferences.Object(relay, "Count", 7, new Nomen("Count", "Test count"))
            let name = GrasshopperPreferences.Object(relay, "Name", "unset", new Nomen("Name", "Test name"))
            from prior in count.Read
            from named in name.Write("brace")
            from written in count.Write(29)
            from picked in GrasshopperPreferences.Object(relay, "Count", 11, new Nomen("Count", "Test count")).Read
            from other in name.Read
            select (prior, picked, other));
        Assert.Equal((7, 29, "brace"), (fallback, stored, otherName));
    }

    [Fact]
    public async Task AttachedPreferenceChangesUndoAndRedoWithTheOwningDocumentWithoutCreatingNoOpRecords() {
        Atom<Seq<int>> observed = Atom(Seq<int>());
        (int actual, int reverted, int restored, int count) = await RhinoHost.RunAsync((
            from document in use(static () => Document.NewInertDocument(), static held => IO.lift(held.Close))
            from relay in DocumentEdits.Add(document, new Relay())
            let preference = GrasshopperPreferences.Object(relay, "Count", 7, new Nomen("Count", "Test count"))
            from subscribed in preference.Changed(value => IO.lift(() => observed.Swap(values => values.Add(value))).Map(unit))
            from written in preference.Write(29)
            from changed in preference.Read
            from noop in preference.Write(29)
            let history = document.Undo.CentralUndoSequence.Count()
            from reverse in IO.lift(document.Undo.Undo)
            from undone in preference.Read
            from forward in IO.lift(document.Undo.Redo)
            from redone in preference.Read
            select (changed, undone, redone, history)).Bracket().OnUiThread());
        Assert.Equal((29, 7, 29, 1), (actual, reverted, restored, count));
        Assert.Equal(Seq(29, 7, 29), observed.Value);
    }

    // --- [THEMES]

    [Fact]
    public async Task TintLeavesStatusIconsTentativeAndInheritedBindingsUntouched()
        => await RhinoHost.RunAsync(IO.lift(static () => {
            Func<PropertyId, Option<Binding>> tint = GrasshopperTheme.Tinted(OpenColor.Family.Gray, OpenColor.Family.Blue);
            SkinDefinition baseline = SkinDefinition.Default;
            Seq<PropertyId> excluded = toSeq(SkinProperties.All).Filter(id =>
                SkinProperties.Family(id) is PropertyId.Messaging or PropertyId.Icons ||
                SkinProperties.Variant(id).HasFlag(PropertyId.Tentative) || baseline[id].IsInherited).Strict();
            Seq<PropertyId> eligible = toSeq(SkinProperties.All).Filter(id => !excluded.Exists(other => other == id) && baseline[id].Kind is PropertyType.Colour).Strict();
            Assert.NotEmpty(excluded);
            Assert.NotEmpty(eligible);
            Assert.All(excluded, id => Assert.True(tint(id).IsNone, SkinProperties.ToToken(id)));
            Assert.All(eligible, id => Assert.True(tint(id).IsSome, SkinProperties.ToToken(id)));
        }));
}
