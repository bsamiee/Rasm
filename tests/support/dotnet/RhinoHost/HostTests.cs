using System.Drawing;
#if WINDOWS
using System.Reflection;
#endif
using System.Runtime.InteropServices;
using System.Runtime.Versioning;
using System.Text;
using Rasm.Storage.Files;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.Runtime;
using Xunit;

namespace Rasm.RhinoCommon.Host;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class HostTests(Fixtures fixtures) {
    [Fact]
    public void AReportedLicenseDenialKeepsStartupWaitingUntilPermissionArrives() {
        Atom<int> revocations = Atom(0);
        RhinoStartup startup = new(() => ignore(revocations.Swap(static count => count + 1)));
        LicenseStateChangedEventArgs denied = new(callingRhinoCommonAllowed: false);

        startup.LicenseChanged(sender: null, denied);
        startup.Initialized(canSave: true);
        Task<Unit> waiting = startup.LicensedAsync(CancellationToken.None);
        Assert.False(waiting.IsCompleted);

        startup.LicenseChanged(sender: null, new LicenseStateChangedEventArgs(callingRhinoCommonAllowed: true));
        Assert.True(waiting.IsCompletedSuccessfully);
        Assert.True(startup.Ready);

        Assert.Equal(0, revocations.Value);
        startup.LicenseChanged(sender: null, denied);
        startup.LicenseChanged(sender: null, denied);
        Assert.Equal(1, revocations.Value);
    }

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public void EndingAnUnlicensedHostCompletesItsStartupWait(bool faulted) {
        RhinoStartup startup = new(static () => { });
        startup.Initialized(canSave: false);
        Task<Unit> waiting = startup.LicensedAsync(CancellationToken.None);
        InvalidOperationException failure = new("Rhino could not initialize.");

        Assert.False(waiting.IsCompleted);
        _ = startup.Ended(faulted ? Error.New(failure) : unit);
        AggregateException? fault = waiting.Exception;
        Assert.NotNull(fault);
        InvalidOperationException reported = Assert.IsType<InvalidOperationException>(Assert.Single(fault.InnerExceptions));
        startup.LicenseChanged(sender: null, new LicenseStateChangedEventArgs(callingRhinoCommonAllowed: true));
        Assert.Equal(faulted, ReferenceEquals(failure, reported));
        Assert.Contains(faulted ? failure.Message : "before licensed operations", reported.Message, StringComparison.Ordinal);
        Assert.False(startup.Ready);
    }

    [Fact]
    public async Task AnIncompleteAlertIsReadOnceAfterItsUtf8RecordIsComplete() {
        string path = await fixtures.PathAsync("alerts.log");
        RhinoFaults faults = new(() => path);
        const string First = "Rhino refused an alert.";
        const string Continued = "Échec du rendu.";
        byte[] alerts = Encoding.UTF8.GetBytes($"{First}\n{Continued}\n");
        int split = alerts.AsSpan().IndexOf((byte)'\n') + 2;
        CancellationToken cancellation = TestContext.Current.CancellationToken;
        await File.WriteAllBytesAsync(path, alerts.AsMemory(0, split), cancellation);

        InvalidOperationException first = Assert.Throws<InvalidOperationException>(() => _ = faults.Check("before the rest was written"));
        Assert.Equal(First, Assert.Single(Assert.IsType<AggregateException>(first.InnerException).InnerExceptions).Message);
        Assert.True(faults.Pending);
        _ = faults.Check("while the next record is incomplete");

        await File.AppendAllBytesAsync(path, alerts.AsMemory(split), cancellation);

        InvalidOperationException second = Assert.Throws<InvalidOperationException>(() => _ = faults.Check("after the rest was written"));
        Assert.Equal(Continued, Assert.Single(Assert.IsType<AggregateException>(second.InnerException).InnerExceptions).Message);
        _ = faults.Check("after both records were drained");
        Assert.False(faults.Pending);
    }

    [Fact]
    public async Task ShutdownReportsCompleteAndInterruptedAlertsWithTheirPhase() {
        string path = await fixtures.PathAsync("alerts.log");
        RhinoFaults faults = new(() => path);
        await File.WriteAllTextAsync(path, "Rhino refused an alert.\nÉchec du rendu.", TestContext.Current.CancellationToken);
        InvalidOperationException reported = new("The render could not start.");
        faults.Reported("render", reported);

        Fin<Unit> stopped = IO.lift(() => faults.Check("during shutdown", final: true)).RunSafe();

        InvalidOperationException failure = Assert.Throws<InvalidOperationException>(() => _ = stopped.ThrowIfFail());
        Assert.Contains("during shutdown", failure.Message, StringComparison.Ordinal);
        Assert.Collection(Assert.IsType<AggregateException>(failure.InnerException).InnerExceptions,
            source => {
                Assert.Equal("render", source.Message);
                Assert.Same(reported, source.InnerException);
            },
            alert => Assert.Equal("Rhino refused an alert.", alert.Message),
            partial => Assert.Contains("Échec du rendu.", Assert.IsType<InvalidDataException>(partial).Message, StringComparison.Ordinal));
        Assert.False(faults.Pending);
    }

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

    [Fact]
    [Trait(nameof(UnsupportedOSPlatformAttribute), nameof(OSPlatform.Linux))]
    public async Task WritingACopyPreservesTheSourceAndItsNamedSelectionWhenReopened() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        FilePath path = FilePath.From(await fixtures.PathAsync("selection.3dm")).ThrowIfFail();
        Point3d position = new(2, 3, 5);
        const string Name = "Survey point";
        await RhinoHost.RunAsync((
            from other in IO.lift(() => doc.Objects.AddPoint(Point3d.Origin))
            from point in IO.lift(() => doc.Objects.AddPoint(position))
            from saved in Calls.Accepted(() => doc.NamedSelections.Save(Name, [point]))
            from original in IO.lift(() => {
                doc.Modified = true;
                return doc.Path;
            })
            from written in RhinoHost.Write(doc, path.To())
            from unchanged in IO.lift(() => Assert.Equal((original, true), (doc.Path, doc.Modified))).OnMainThread
            from restored in new DocumentSource.Read(path).Use(open => (
                from members in Scopes.Acquired(Calls.Many(() => open.NamedSelections.Objects(Name)))
                from selection in IO.lift(() => {
                    Assert.IsType<PointObject>(open.Objects.FindId(other));
                    Assert.Equal(point, Assert.Single(members).ObjectId);
                    Assert.Equal(position, Assert.IsType<PointObject>(open.Objects.FindId(point)).PointGeometry.Location);
                })
                select unit).Bracket().OnMainThread)
            select unit).OnMainThread);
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
            from point in Commits.Commit(other, nameof(position), IO.lift(() => other.Objects.AddPoint(position))).Map(static committed => committed.Value)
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

        static IO<Unit> Close(RhinoDoc doc) => IO.lift(() => RhinoPlatform.Close(doc.RuntimeSerialNumber, RhinoProcess.HostKind)).OnMainThread;
    }
}
