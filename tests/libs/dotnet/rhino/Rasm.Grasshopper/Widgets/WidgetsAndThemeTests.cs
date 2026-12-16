using System.Runtime.Loader;
using Grasshopper2.Animation;
using Grasshopper2.Data;
using Grasshopper2.Data.Meta;
using Grasshopper2.Doc;
using Grasshopper2.Eto.Drawing;
using Grasshopper2.Parameters.Special;
using Grasshopper2.UI;
using Grasshopper2.UI.Skinning;
using Grasshopper2.Undo;
using GrasshopperIO.DataBase;
using Rasm.Grasshopper.Components;
using Rasm.Grasshopper.Data;
using Rasm.Grasshopper.Documents;
using Rasm.Grasshopper.Objects;
using Rasm.Grasshopper.Ports;
using Rasm.Grasshopper.Styling;
using Rasm.Grasshopper.Types;
using Rasm.Grasshopper.Widgets;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Widgets;
using Rasm.UI.Eto.Styling;
using Xunit;

namespace Rasm.Grasshopper.Tests.Widgets;

// --- [MODELS] --------------------------------------------------------------------------

internal sealed record WidgetState(double Value) : IDefined<TypeDefinition> {
    public static TypeDefinition Definition { get; } = new TypeDefinition<WidgetState>(new(0x5d0c8a4e, 0x3b71, 0x4f2a, 0x9e, 0x16, 0x7c, 0x4b, 0x2d, 0x8f, 0x1a, 0x63));
}

internal sealed record WidgetRead(WidgetState State);

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class WidgetProbe : IDefined<ObjectDefinition> {
    public static ObjectDefinition Definition { get; } = new ComponentDefinition(new(0xa3e7f2c9, 0x6d18, 0x4b05, 0x8f, 0x4e, 0x2c, 0x91, 0xd7, 0xb6, 0xe5, 0x08), static (WidgetRead read) => read.State.Value) {
        Ports = static ports => ports.With(
            static (WidgetRead read) => read.State,
            static port => port with { Placement = new Placement.Viewport(new ViewportWidget<WidgetState>(new WidgetDefinition<WidgetState>(static _ => Widget.Empty))) }),
    };
}

// --- [OPERATIONS] ----------------------------------------------------------------------

[Collection(typeof(Grasshopper2PlugIn))]
public sealed class WidgetsAndThemeTests {

    // --- [WIDGET_INPUTS]

    [Fact]
    public async Task WidgetReadsClampBothTwigAndItemToTheLastAvailableValue() {
        (bool hiddenBefore, bool shownAfter, Seq<double> values) = await RhinoHost.RunAsync((
            from document in use(static () => Document.NewInertDocument(), static held => IO.lift(held.Close))
            from component in DocumentEdit.Added(document, new ModularHost<WidgetProbe>())
            from link in IO.lift(() => toSeq(component.ModularInputs.OptionalParameters).Head.ToFin(Fault.Of(RhinoReason.Missing, nameof(WidgetState.Value))))
            let index = component.ModularInputs.IndexOf(link)
            let hidden = !component.ModularInputs.IsVisible(index)
            from toggled in DocumentEdit.Apply(document, new VerbNoun("Show", link.Nomen.Name), new DocumentEdit.Sides(component, new SideEdit.Show(link, Shown: true)))
            from fed in IO.lift(() => {
                component.Parameters.Input(0).PersistentDataWeak = Garden.TreeFromArrays<WidgetState>([[new(2), new(3), new(5)], [new(7), new(11), new(13)], [new(17), new(19), new(23)]]);
                link.PersistentDataWeak = Garden.TreeFromArrays<double>([[31, 37], [41]]);
            })
            from solved in Solutions.Solve(document, SolutionMode.Headless)
            select (hidden, component.ModularInputs.IsVisible(index),
                toSeq(Assert.IsType<Tree<double>>(component.Parameters.Output(0).State.Data.Tree().TryConvert<double>(CancellationToken.None), exactMatch: false).AllItems).Strict())).Bracket());
        Assert.True(hiddenBefore);
        Assert.True(shownAfter);
        Assert.Equal(Seq(31d, 37d, 37d, 41d, 41d, 41d, 41d, 41d, 41d), values);
    }

    [Fact]
    public Task WidgetEditsPreserveBranchPathsAndMetadataWhenExtendingTheTree()
        => RhinoHost.RunAsync(IO.lift(static () => {
            MetaField<string> label = new(MetaName.Create("Label"));
            MetaData meta = label.Write(new MetaData(), "beam").ThrowIfFail();
            Paths paths = Paths.Zero + 5;
            Tree<double> tree = WidgetLink<WidgetState, double>.Written(
                Garden.TreeFromArrays<double>(paths, [[3, 7]], [[meta, meta]]),
                HashMap((new WidgetAddress(0, 1), 11d), (new WidgetAddress(1, 0), 13d)));
            Assert.Equal(paths.First, tree.Paths.First);
            Assert.Equal(paths.First.Offset(1, 1), tree.Paths.Last);
            Assert.Equal([3d, 11d, 13d], tree.AllItems);
            Assert.Equal(Some("beam"), label.Read(tree.Twigs[0][1].Meta));
        }));

    // --- [SHARED_TYPES]

    [Fact]
    public async Task PoseRegistersFromASecondLoadContextAndAnArchiveWrittenByEitherReadsInBoth() {
        WidgetPose pose = new(toHashMap(Seq((new KnobAt(0, new WidgetAddress(1, 2), 3, 4), 0.5d))), "probe");
        (Fin<Type> own, Fin<Type> other, Option<WidgetPose> crossed) = await RhinoHost.RunAsync(IO.lift(() => {
            Type foreign = Assert.IsType<Type>(new AssemblyLoadContext(nameof(WidgetPose)).LoadFromAssemblyPath(typeof(WidgetPose).Assembly.Location).GetType(typeof(WidgetPose).FullName!), exactMatch: false);
            object moved = Assert.IsType<object>(Activator.CreateInstance(foreign, ((GrasshopperIO.IReader)GrasshopperIO.DataBase.Node.Create(nameof(WidgetPose), pose)).FindReader(nameof(WidgetPose))), exactMatch: false);
            return (PluginShell.Shared(typeof(WidgetPose)), PluginShell.Shared(foreign), WidgetPose.Held(Assert.IsType<IObjectState>(moved, exactMatch: false)));
        }).OnMainThread);
        Assert.Equal(typeof(WidgetPose), own.ThrowIfFail());
        Assert.NotEqual(typeof(WidgetPose), other.ThrowIfFail());
        Assert.Equal(Some(pose), crossed);
    }

    // --- [PREFERENCES]

    [Fact]
    public async Task DetachedObjectPreferenceStoresValuesAndLeavesOtherPreferenceKeysUnchanged() {
        (int fallback, int stored, string otherName) = await RhinoHost.RunAsync(
            from relay in IO.lift(static () => new Relay())
            let count = ObjectValue.Of(relay, "Count", 7, new Nomen("Count", "Test count"))
            let name = ObjectValue.Of(relay, "Name", "unset", new Nomen("Name", "Test name"))
            from prior in count.Read
            from named in name.Write("brace")
            from written in count.Write(29)
            from picked in ObjectValue.Of(relay, "Count", 11, new Nomen("Count", "Test count")).Read
            from other in name.Read
            select (prior, picked, other));
        Assert.Equal((7, 29, "brace"), (fallback, stored, otherName));
    }

    [Fact]
    public async Task AttachedPreferenceChangesUndoAndRedoWithTheOwningDocumentWithoutCreatingNoOpRecords() {
        Atom<Seq<int>> observed = Atom(Seq<int>());
        (int actual, int reverted, int restored, int count) = await RhinoHost.RunAsync(RhinoHost.Bound(
            from document in use(static () => Document.NewInertDocument(), static held => IO.lift(held.Close))
            from relay in DocumentEdit.Added(document, new Relay())
            let preference = ObjectValue.Of(relay, "Count", 7, new Nomen("Count", "Test count"))
            from subscribed in preference.Changed(value => IO.lift(() => observed.Swap(values => values.Add(value))).Map(static _ => unit))
            from written in preference.Write(29)
            from changed in preference.Read
            from noop in preference.Write(29)
            let history = document.Undo.CentralUndoSequence.Count()
            from reverse in IO.lift(document.Undo.Undo)
            from undone in preference.Read
            from forward in IO.lift(document.Undo.Redo)
            from redone in preference.Read
            select (changed, undone, redone, history)));
        Assert.Equal((29, 7, 29, 1), (actual, reverted, restored, count));
        Assert.Equal(Seq(29, 7, 29), observed.Value);
    }

    // --- [THEMES]

    [Fact]
    public async Task TintLeavesStatusIconsTentativeAndInheritedBindingsUntouched()
        => await RhinoHost.RunAsync(IO.lift(static () => {
            SkinRule tint = new SkinRule.Tinted(EtoAppearance.Tone(OpenColor.Create(OpenColor.Family.Gray, 6)), EtoAppearance.Tone(OpenColor.Create(OpenColor.Family.Blue, 6)));
            SkinDefinition baseline = SkinDefinition.Default;
            Seq<PropertyId> excluded = toSeq(SkinProperties.All).Filter(id =>
                SkinProperties.Family(id) is PropertyId.Messaging or PropertyId.Icons ||
                SkinProperties.Variant(id).HasFlag(PropertyId.Tentative) || baseline[id].IsInherited).Strict();
            Seq<PropertyId> eligible = toSeq(SkinProperties.All).Filter(id => !excluded.Exists(other => other == id) && baseline[id].Kind is PropertyType.Colour).Strict();
            Assert.NotEmpty(excluded);
            Assert.NotEmpty(eligible);
            Assert.All(excluded, id => Assert.True(tint.Bound(id, baseline).IsNone, SkinProperties.ToToken(id)));
            Assert.All(eligible, id => Assert.True(tint.Bound(id, baseline).IsSome, SkinProperties.ToToken(id)));
        }));
}
