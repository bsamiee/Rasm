using Grasshopper2.Data;
using Grasshopper2.Doc;
using Grasshopper2.Framework;
using Library;
using Rhino.Geometry;
using Rhino.PlugIns;
using Xunit;

namespace Tests;

// --- [FIXTURES] ------------------------------------------------------------------------

public sealed class Grasshopper2Session : IAsyncLifetime {
    public async ValueTask InitializeAsync() {
        Assert.True(await RhinoTestHost.OnMainThread(static () => PlugIn.LoadPlugIn(PlugIn.IdFromName(nameof(Grasshopper2)))));
        Assert.Equal(0, (await RhinoTestHost.OnMainThread(static () => PluginServer.LoadAllScopedPlugins())).failed);
    }

    public ValueTask DisposeAsync() => ValueTask.CompletedTask;
}

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class SlabVolumeComponentTests : IClassFixture<Grasshopper2Session> {
    private static async Task<(SolutionPhase Phase, string[] Errors, double[] Volumes)> Solve(Curve outline, double height) {
        using CancellationTokenSource limit = CancellationTokenSource.CreateLinkedTokenSource(TestContext.Current.CancellationToken);
        limit.CancelAfter(TimeSpan.FromMinutes(1));
        Document document = await RhinoTestHost.OnMainThread(Document.NewInertDocument);
        try {
            SlabVolumeComponent component = new();
            Solution solution = await await RhinoTestHost.OnMainThread(() => {
                document.Objects.Add(component);
                component.Parameters.Input(0).PersistentDataWeak = Garden.TreeFromList([outline]);
                component.Parameters.Input(1).PersistentDataWeak = Garden.TreeFromList([height]);
                return document.Solution.Start(limit, SolutionMode.Headless);
            });
            return (
                solution.Phase,
                [.. component.State.Data.Messages.Errors.Select(static error => error.Text)],
                [.. component.Parameters.Output(0).State.Data.Tree().NonNullItems.Cast<double>()]);
        } finally {
            await RhinoTestHost.OnMainThread(document.Close);
        }
    }

    [Fact]
    public async Task VolumeOutputMatchesExtrusion() {
        using NurbsCurve outline = new Rectangle3d(Plane.WorldXY, 4, 2).ToNurbsCurve();
        var (phase, errors, volumes) = await Solve(outline, 0.5);
        Assert.Equal(SolutionPhase.Completed, phase);
        Assert.Empty(errors);
        Assert.Equal(4.0, Assert.Single(volumes), 1e-6);
    }

    [Fact]
    public async Task OpenOutlineRaisesErrorAndNoVolume() {
        using LineCurve outline = new(Point3d.Origin, new Point3d(1, 0, 0));
        var (phase, errors, volumes) = await Solve(outline, 0.5);
        Assert.Equal(SolutionPhase.Completed, phase);
        Assert.Equal("No slab", Assert.Single(errors));
        Assert.Empty(volumes);
    }
}
