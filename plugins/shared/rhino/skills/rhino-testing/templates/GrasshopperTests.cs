using Grasshopper2.Components;
using Grasshopper2.Data;
using Grasshopper2.Doc;
using Grasshopper2.Framework;
using Grasshopper2.Types.Assistant;
using Grasshopper2.UI;
using GrasshopperIO;
using Microsoft.VisualStudio.Threading;
using Rhino;
using Rhino.Geometry;
using Rhino.PlugIns;
using Xunit;

namespace Tests;

// --- [COMPONENTS] ----------------------------------------------------------------------

[IoId("6fbf2eed-7b65-44ee-a251-46abb826f9fe")]
internal sealed class PrismVolume : Component {
    internal PrismVolume() : base(new Nomen("Prism Volume", "Volume swept normal to a planar profile.")) { }

    public PrismVolume(IReader reader) : base(reader) { }

    protected override void AddInputs(InputAdder inputs) {
        _ = inputs.AddCurve("Profile", "P", "Closed planar curve");
        _ = inputs.AddNumber("Height", "H", "Signed distance along the profile normal");
    }

    protected override void AddOutputs(OutputAdder outputs) => _ = outputs.AddNumber("Volume", "V", "Enclosed volume");

    protected override void Process(IDataAccess access) {
        if (!access.GetCurve(0, out ICurve profile) || !access.GetItem(1, out double height))
            return;

        Curve? curve = profile.ToRhinoCurve();
        using Curve? converted = ReferenceEquals(curve, profile.Curve) ? null : curve;
        using AreaMassProperties? area = curve is { IsClosed: true } ? AreaMassProperties.Compute(curve) : null;
        if (area is null)
            access.AddError("Invalid profile", "Supply a closed planar curve with a measurable area.");
        else
            access.SetItem(0, area.Area * double.Abs(height));
    }
}

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class PrismVolumeTests {
    private static readonly AsyncLazyInitializer s_plugins = new(static () => RhinoTestHost.OnMainThreadAsync(static () => {
        Assert.True(PlugIn.LoadPlugIn(Grasshopper2.Folders.GrasshopperPluginId));
        Assert.Equal(0, PluginServer.LoadAllScopedPlugins().failed);
    }));

    private static async Task<(string[] Errors, double[] Volumes)> SolveAsync(Curve outline, double height) {
        await s_plugins.InitializeAsync(CancellationToken.None).ConfigureAwait(false);
        using CancellationTokenSource limit = CancellationTokenSource.CreateLinkedTokenSource(TestContext.Current.CancellationToken);
        limit.CancelAfter(TimeSpan.FromMinutes(1));
        Document document = await RhinoTestHost.OnMainThreadAsync(Document.NewInertDocument).ConfigureAwait(false);
        try {
            (PrismVolume component, Task<Solution> pending) = await RhinoTestHost.OnMainThreadAsync(() => {
                PrismVolume prism = new();
                Assert.True(document.Objects.Add(prism));
                prism.Parameters.Input(0).PersistentDataWeak = Garden.TreeFromList<object>([outline]);
                prism.Parameters.Input(1).PersistentDataWeak = Garden.TreeFromList([height]);
                return (prism, document.Solution.Start(limit, SolutionMode.Headless));
            }).ConfigureAwait(false);
            Solution solution = await pending.ConfigureAwait(false);
            Assert.Equal(SolutionPhase.Completed, solution.Phase);
            return await RhinoTestHost.OnMainThreadAsync(() => (
                component.State.Data.Messages.Errors.Select(static error => error.Text).ToArray(),
                component.Parameters.Output(0).State.Data.Tree().NonNullItems.Cast<double>().ToArray())).ConfigureAwait(false);
        } finally {
            await RhinoTestHost.OnMainThreadAsync(document.Close).ConfigureAwait(false);
        }
    }

    [Theory]
    [InlineData(0.5)]
    [InlineData(-0.5)]
    public async Task VolumeOutputMatchesExtrusion(double height) {
        using NurbsCurve outline = new Rectangle3d(Plane.WorldXY, 4, 2).ToNurbsCurve();
        using Extrusion? extrusion = Extrusion.Create(outline, height, cap: true);
        Assert.NotNull(extrusion);
        using Brep? prism = extrusion.ToBrep(splitKinkyFaces: true);
        Assert.NotNull(prism);
        (string[] errors, double[] volumes) = await SolveAsync(outline, height);
        Assert.Empty(errors);
        Assert.Equal(prism.GetVolume(), Assert.Single(volumes), RhinoMath.SqrtEpsilon);
    }

    [Fact]
    public async Task OpenOutlineRaisesErrorAndNoVolume() {
        using LineCurve outline = new(Point3d.Origin, new Point3d(1, 0, 0));
        (string[] errors, double[] volumes) = await SolveAsync(outline, 0.5);
        Assert.Equal("Invalid profile", Assert.Single(errors));
        Assert.Empty(volumes);
    }
}
