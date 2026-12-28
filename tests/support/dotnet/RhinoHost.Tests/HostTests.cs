using System.Drawing;
#if WINDOWS
using System.Reflection;
#endif
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;
using Xunit;

namespace Rasm.RhinoCommon.Host.Tests;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class HostTests(Fixtures fixtures) {
    [Fact]
    [Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
    public async Task FloatingViewsUseTheRequestedPixelExtentAndPreserveTheSession() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        Size size = new(480, 320);
        Size port = await RhinoHost.RunAsync((
            from session in IO.lift(static () => Session.Assembly.ToOption())
            from extent in RhinoHost.View(doc, nameof(HostTests), DefinedViewportProjection.Top, size)
                .Bind(static view => IO.lift(() => view.MainViewport.Size).OnMainThread).Bracket()
            from preserved in IO.lift(() => Assert.Equal(session, Session.Assembly.ToOption()))
            select extent).OnMainThread);
        Assert.Equal(size, port);
    }

    [Fact(Timeout = 30_000)]
    [Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
    public async Task AnObservedIdleEventKeepsItsTriggerAndSubscriptionOnTheirOwningScopes() {
        Atom<Option<bool>> detachedOnMainThread = Atom(Option<bool>.None);
        Atom<bool> triggerReleased = Atom(value: false);
        HostEvent<EventArgs> idle = HostEvent.Of<EventHandler, EventArgs>(
            static handler => {
                Assert.True(RhinoApp.IsOnMainThread);
                RhinoApp.Idle += handler;
            },
            handler => {
                RhinoApp.Idle -= handler;
                _ = detachedOnMainThread.Swap(_ => Some(RhinoApp.IsOnMainThread));
            },
            static deliver => (_, args) => deliver(args));
        HostEvent<EventArgs> deferred = idle with {
            Subscribe = deliver => idle.Subscribe(deliver) >> MainLoop.Turn,
        };
        IO<Unit> trigger = IO.lift(static () => Assert.True(RhinoApp.IsOnMainThread))
            >> Scopes.Released(triggerReleased.SwapIO(static _ => true).Map(unit));

        await RhinoHost.RunAsync(RhinoHost.Observed(deferred, trigger).Bind(_ => IO.lift(() => {
            Assert.Equal(Some(value: true), detachedOnMainThread.Value);
            Assert.False(triggerReleased.Value);
        }))).WaitAsync(TestContext.Current.CancellationToken);

        Assert.True(triggerReleased.Value);
    }

#if WINDOWS
    [Theory]
    [InlineData(true)]
    [InlineData(false)]
    public async Task AnInstalledPlugInResolvesTheClosestCompatibleAssembly(bool windowsHasRequestedIdentity) {
        DirectoryInfo root = await fixtures.TakeAsync(Fixtures.Folder);
        DirectoryInfo plugIn = root.CreateSubdirectory(Path.Combine("Plug-ins", nameof(HostTests)));
        string system = root.CreateSubdirectory("System").FullName;
        Assembly assembly = typeof(HostTests).Assembly;
        Version runtime = System.Environment.Version;
        Version os = System.Environment.OSVersion.Version;
        string framework = $"net{runtime.ToString(2)}";
        string portable = Place(framework, assembly.Location);
        string windows = Place($"{framework}-windows{os.ToString(2)}", windowsHasRequestedIdentity ? assembly.Location : typeof(Uri).Assembly.Location);
        _ = Place($"{framework}-android", assembly.Location);
        _ = Place($"{framework}-windows{new Version(os.Major + 1, 0).ToString(2)}", assembly.Location);
        _ = Place($"net{new Version(runtime.Major + 1, 0).ToString(2)}", assembly.Location);

        Assert.Equal(windowsHasRequestedIdentity ? windows : portable, RhinoPlatform.PlugInAssemblyPath(system)(assembly.GetName()));

        string Place(string framework, string source) {
            string path = Path.Join(plugIn.CreateSubdirectory(framework).FullName, Path.GetFileName(assembly.Location));
            File.Copy(source, path);
            return path;
        }
    }
#endif

    [Fact]
    [Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
    public async Task ClosingAViewedDocumentAgainPreservesTheOtherDirtyDocument() {
        IO<RhinoDoc> open = Scopes.Acquired(RhinoProcess.Opened(RhinoMode.Interface), Close);
        Point3d position = new(2, 3, 5);
        await RhinoHost.RunAsync((
            from original in open
            let serial = original.RuntimeSerialNumber
#if WINDOWS
            from initialClose in Close(original)
            from other in Scopes.Acquired(IO.lift(static () => Assert.Single(RhinoDoc.OpenDocuments())), Close)
#else
            from other in open
#endif
            let survivor = other.RuntimeSerialNumber
            from point in Commits.Commit(other, nameof(position), IO.lift(() => other.Objects.AddPoint(position)))
#if !WINDOWS
            from initialClose in Close(original)
#endif
            from closed in IO.lift(() => Assert.DoesNotContain(RhinoDoc.OpenDocuments(), doc => doc.RuntimeSerialNumber == serial))
            from repeated in Close(original)
            from preserved in IO.lift(() => {
                RhinoDoc remaining = Assert.Single(RhinoDoc.OpenDocuments(), doc => doc.RuntimeSerialNumber == survivor);
                Assert.False(remaining.IsClosing);
                Assert.True(remaining.Modified);
                Assert.Equal(position, Assert.IsType<PointObject>(remaining.Objects.FindId(point)).PointGeometry.Location);
            })
            select unit).Bracket().OnMainThread);

        static IO<Unit> Close(RhinoDoc doc) => IO.lift(() => RhinoPlatform.Close(doc.RuntimeSerialNumber)).OnMainThread;
    }
}
