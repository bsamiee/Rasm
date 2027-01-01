using System.Drawing;
#if WINDOWS
using System.Reflection;
#endif
using System.Runtime.InteropServices;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Events;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.FileIO;
using Rhino.Runtime;
using Xunit;
using Xunit.Sdk;

namespace Rasm.RhinoCommon.Host.Tests;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class HostTests(Fixtures fixtures) {
    [Fact]
    public async Task CancellingOneStartupWaitLeavesTheNextCallerWaitingForAnExplicitGrant() {
        Atom<int> revoked = Atom(0);
        RhinoStartup startup = new(() => ignore(revoked.Swap(static count => count + 1)));
        using CancellationTokenSource stop = CancellationTokenSource.CreateLinkedTokenSource(TestContext.Current.CancellationToken);
        Task<Unit> first = startup.LicensedAsync(stop.Token);
        Task<Unit> next = startup.LicensedAsync(TestContext.Current.CancellationToken);
        LicenseStateChangedEventArgs denied = new(callingRhinoCommonAllowed: false);
        LicenseStateChangedEventArgs granted = new(callingRhinoCommonAllowed: true);

        startup.LicenseChanged(sender: null, denied);
        startup.Initialized(canSave: true);
        await stop.CancelAsync();
        _ = await Assert.ThrowsAnyAsync<OperationCanceledException>(() => first.WaitAsync(TestContext.Current.CancellationToken));
        Assert.False(next.IsCompleted);
        Assert.False(startup.Ready);

        startup.LicenseChanged(sender: null, granted);
        _ = await next;
        Assert.True(startup.Ready);
        Assert.Equal(0, revoked.Value);
        startup.LicenseChanged(sender: null, denied);
        startup.LicenseChanged(sender: null, denied);
        Assert.Equal(1, revoked.Value);
        startup.LicenseChanged(sender: null, granted);
        startup.LicenseChanged(sender: null, denied);
        Assert.Equal(2, revoked.Value);
    }

    [Fact]
    public async Task AStartupFailureReachesWaitingAndLaterCallersWithItsOriginalCause() {
        RhinoStartup startup = new(static () => Assert.Fail("Licensing never succeeded."));
        CancellationToken token = TestContext.Current.CancellationToken;
        Task<Unit> waiting = startup.LicensedAsync(token);
        startup.LicenseChanged(sender: null, new LicenseStateChangedEventArgs(callingRhinoCommonAllowed: true));
        Assert.False(waiting.IsCompleted);

        COMException batch = Assert.IsType<COMException>(Marshal.GetExceptionForHR(unchecked((int)0x80004005), new IntPtr(-1)));
        Exception reported = startup.Ended(Error.New(batch)).RequireFailure().ToException();

        Assert.False(startup.Ready);
        Assert.Same(batch, OperatingSystem.IsWindows() ? Assert.IsType<InvalidOperationException>(reported).InnerException : reported);
        Assert.Same(reported, await Record.ExceptionAsync(() => waiting.WaitAsync(token)));
        Assert.Same(reported, await Record.ExceptionAsync(() => startup.LicensedAsync(token)));
    }

    [Fact]
    public async Task AFailedTestAttachesItsModelOnceAndReleasesItsDocument() {
        Fixture<RhinoDoc> fixture = await RhinoHost.Document.RunTestAsync();
        Point3d position = new(2d, 3d, 5d);
        try {
            (uint serial, Guid point) = await RhinoHost.RunAsync(IO.lift(() =>
                (fixture.Value.RuntimeSerialNumber, fixture.Value.Objects.AddPoint(position))).OnMainThread);

            await fixture.Settle(TestResult.Failed).RunAsync(CancellationToken.None);

            TestAttachment attachment = Assert.Single(TestContext.Current.Attachments?.Values ?? []);
            using File3dm model = Assert.IsType<File3dm>(File3dm.FromByteArray(attachment.AsByteArray().ByteArray));
            File3dmObject saved = Assert.Single(model.Objects, entry => entry.Attributes.ObjectId == point);
            Assert.Equal(position, Assert.IsType<Rhino.Geometry.Point>(saved.Geometry).Location);
            Assert.Null(await RhinoHost.RunAsync(IO.lift(() => RhinoDoc.FromRuntimeSerialNumber(serial)).OnMainThread));

            await fixture.Settle(TestResult.Failed).RunAsync(CancellationToken.None);
            Assert.Same(attachment, Assert.Single(TestContext.Current.Attachments?.Values ?? []));
        } finally {
            await fixture.Settle(TestResult.Passed).RunAsync(CancellationToken.None);
        }
    }

    [Fact]
    [Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
    public async Task FloatingViewsUseTheRequestedPixelExtentAndPreserveTheSession() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        Size size = new(480, 320);
        Size port = await RhinoHost.RunAsync((
            from session in IO.lift(static () => Session.Assembly.ToOption())
            from extent in RhinoProcess.Floating(doc, nameof(HostTests), DefinedViewportProjection.Top, size)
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
        await RhinoHost.RunOnMainThreadAsync(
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
            select unit);

        static IO<Unit> Close(RhinoDoc doc) => IO.lift(() => RhinoPlatform.Close(doc.RuntimeSerialNumber)).OnMainThread;
    }
}
