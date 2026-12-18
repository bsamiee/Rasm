using System.Drawing;
using Rasm.Data.Files;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.Runtime;
using Xunit;

namespace Rasm.RhinoCommon.Host;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class HostTests(Fixtures fixtures) {
    [Fact]
    public async Task AReportedLicenseDenialTakesPrecedenceOverTheStartupSnapshot() {
        int revocations = 0;
        RhinoStartup startup = new(() => { revocations++; });

        startup.LicenseChanged(null, new LicenseStateChangedEventArgs(false));
        startup.Initialized(canSave: true);
        Assert.False(startup.Ready);
        startup.LicenseChanged(null, new LicenseStateChangedEventArgs(true));
        Assert.True(startup.Ready);
        await startup.LicensedAsync(TestContext.Current.CancellationToken);

        startup.Initialized(canSave: false);
        startup.LicenseChanged(null, new LicenseStateChangedEventArgs(false));
        startup.LicenseChanged(null, new LicenseStateChangedEventArgs(false));
        Assert.Equal(1, revocations);
    }

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public async Task EndingAnUnlicensedHostCompletesItsStartupWait(bool faulted) {
        RhinoStartup startup = new(static () => { });
        startup.Initialized(canSave: false);
        Task<Unit> waiting = startup.LicensedAsync(CancellationToken.None);
        InvalidOperationException failure = new("Rhino could not initialize.");

        _ = startup.Ended(faulted ? Fin.Fail<Unit>(Error.New(failure)) : unit);
        Assert.True(waiting.IsCompleted);
        startup.LicenseChanged(null, new LicenseStateChangedEventArgs(true));

        InvalidOperationException reported = await Assert.ThrowsAsync<InvalidOperationException>(() => waiting);
        if (faulted)
            Assert.Same(failure, reported);
        else
            Assert.Contains("before licensed operations", reported.Message, StringComparison.Ordinal);
        Assert.False(startup.Ready);
    }

    [Fact]
    public async Task AnIncompleteAlertIsReadOnceAfterItsUtf8RecordIsComplete() {
        string path = await fixtures.PathAsync("alerts.log");
        RhinoFaults faults = new(() => path);
        byte[] alert = "Rhino refused an alert.\nÉchec du rendu.\n"u8.ToArray();
        int split = Array.IndexOf(alert, (byte)0xC3) + 1;
        await File.WriteAllBytesAsync(path, alert.AsMemory(0, split), TestContext.Current.CancellationToken);

        InvalidOperationException first = Assert.Throws<InvalidOperationException>(() => _ = faults.Check("before the rest was written"));
        Assert.Equal("Rhino refused an alert.", Assert.Single(Assert.IsType<AggregateException>(first.InnerException).InnerExceptions).Message);
        Assert.True(faults.Pending);
        _ = faults.Check("while the next record is incomplete");

        await using (FileStream append = new(path, FileMode.Append, FileAccess.Write, FileShare.Read))
            await append.WriteAsync(alert.AsMemory(split), TestContext.Current.CancellationToken);

        InvalidOperationException second = Assert.Throws<InvalidOperationException>(() => _ = faults.Check("after the rest was written"));
        Assert.Equal("Échec du rendu.", Assert.Single(Assert.IsType<AggregateException>(second.InnerException).InnerExceptions).Message);
        Assert.False(faults.Pending);
    }

    [Fact]
    public async Task ShutdownReportsCompleteAndInterruptedAlertsWithTheirPhase() {
        string path = await fixtures.PathAsync("alerts.log");
        RhinoFaults faults = new(() => path);
        await File.WriteAllTextAsync(path, "Rhino refused an alert.\nÉchec du rendu.", TestContext.Current.CancellationToken);
        faults.Reported("render", new ArgumentException("The render could not start."));

        Fin<Unit> stopped = IO.lift(() => faults.Check("during shutdown", final: true)).RunSafe();

        InvalidOperationException failure = Assert.Throws<InvalidOperationException>(() => _ = stopped.ThrowIfFail());
        Assert.Contains("during shutdown", failure.Message, StringComparison.Ordinal);
        Assert.Collection(Assert.IsType<AggregateException>(failure.InnerException).InnerExceptions,
            source => Assert.Equal("The render could not start.", Assert.IsType<ArgumentException>(source.InnerException).Message),
            alert => Assert.Equal("Rhino refused an alert.", alert.Message),
            partial => Assert.Contains("Échec du rendu.", Assert.IsType<InvalidDataException>(partial).Message, StringComparison.Ordinal));
        Assert.False(faults.Pending);
    }

    [Fact]
    [Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
    public async Task FloatingViewsUseTheRequestedPixelExtentWithoutAnExistingSession() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        Size size = new(480, 320);
        Size port = await RhinoHost.RunAsync(RhinoHost.View(doc, nameof(HostTests), DefinedViewportProjection.Top, size)
            .Map(static view => view.MainViewport.Size).OnMainThread);
        Assert.Equal(size, port);
    }

    [Fact]
    public async Task ASelectionWrittenByTheCommandsPlugInRetainsItsMembersWhenReopened() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        string path = await fixtures.PathAsync("selection.3dm");
        const string Name = "Origin";
        await RhinoHost.RunAsync((
            from point in IO.lift(() => doc.Objects.AddPoint(Point3d.Origin))
            from saved in Calls.Accepted(() => doc.NamedSelections.Save(Name, [point]))
            from original in IO.lift(() => (doc.Path, doc.Modified))
            from written in RhinoHost.Write(doc, path)
            from unchanged in IO.lift(() => Assert.Equal(original, (doc.Path, doc.Modified)))
            from file in IO.lift(FilePath.From(path))
            from restored in new DocumentSource.Read(file).Use(open => IO.lift(() => {
                using ObjRef member = Assert.Single(open.NamedSelections.Objects(Name));
                Assert.Equal(point, member.ObjectId);
            }).OnMainThread)
            select unit).OnMainThread);
    }

    [Fact(Timeout = 30_000)]
    [Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
    public async Task AnObservedIdleEventKeepsItsTriggerAndSubscriptionOnTheirOwningScopes() {
        bool detachedOnMainThread = false;
        bool triggerReleased = false;
        TaskCompletionSource<Unit> installed = new(TaskCreationOptions.RunContinuationsAsynchronously);
        HostEvent<EventArgs> idle = HostEvent.Of<EventHandler, EventArgs>(
            static handler => RhinoApp.Idle += handler,
            handler => {
                RhinoApp.Idle -= handler;
                detachedOnMainThread = RhinoApp.IsOnMainThread;
            },
            static deliver => (_, args) => deliver(args));
        HostEvent<EventArgs> deferred = idle with {
            Subscribe = deliver => idle.Subscribe(deliver)
                >> MainLoop.Post(IO.lift(() => installed.SetResult(unit)))
                >> IO.liftAsync(environment => installed.Task.WaitAsync(environment.Token)),
        };
        IO<Unit> trigger = IO.lift(static () => Assert.True(RhinoApp.IsOnMainThread))
            >> Scopes.Released(() => triggerReleased = true);

        await RhinoHost.RunAsync(RhinoHost.Observed(deferred, trigger).Map(_ => Assert.False(triggerReleased)));

        Assert.True(detachedOnMainThread);
        Assert.True(triggerReleased);
    }

#if WINDOWS
    [Fact]
    [Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
    public async Task ClosingTheSameViewedDocumentAgainPreservesItsReplacement() {
        await RhinoHost.RunAsync(IO.lift(static () => {
            RhinoDoc document = Assert.IsType<RhinoDoc>(RhinoPlatform.Untitled());
            uint serial = document.RuntimeSerialNumber;
            RhinoPlatform.Close(document, RhinoProcess.HostKind);
            RhinoDoc replacement = Assert.Single(RhinoDoc.OpenDocuments());
            Assert.NotEqual(serial, replacement.RuntimeSerialNumber);

            Guid point = replacement.Objects.AddPoint(new Point3d(2, 3, 5));
            Assert.NotEqual(Guid.Empty, point);
            replacement.Modified = false;
            try {
                RhinoPlatform.Close(document, RhinoProcess.HostKind);
                RhinoDoc remaining = Assert.Single(RhinoDoc.OpenDocuments());
                Assert.Equal(replacement.RuntimeSerialNumber, remaining.RuntimeSerialNumber);
                Assert.IsType<PointObject>(remaining.Objects.FindId(point));
            } finally {
                RhinoPlatform.Close(replacement, RhinoProcess.HostKind);
            }
        }).OnMainThread);
    }
#else
    [Fact]
    [Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
    public async Task ClosingOneViewedDocumentAgainPreservesAnotherOpenDocument() {
        IO<RhinoDoc> open = Scopes.Acquired(RhinoProcess.Opened(RhinoMode.Interface), static doc => RhinoProcess.Closed(doc).OnMainThread);
        await RhinoHost.RunAsync((
            from first in open
            from second in open
            from checkedClose in IO.lift(() => {
                uint firstSerial = first.RuntimeSerialNumber;
                Assert.NotEqual(firstSerial, second.RuntimeSerialNumber);
                Guid point = second.Objects.AddPoint(new Point3d(2, 3, 5));
                Assert.NotEqual(Guid.Empty, point);
                second.Modified = true;

                RhinoPlatform.Close(first, RhinoProcess.HostKind);
                RhinoPlatform.Close(first, RhinoProcess.HostKind);

                Assert.DoesNotContain(RhinoDoc.OpenDocuments(), doc => doc.RuntimeSerialNumber == firstSerial);
                Assert.IsType<PointObject>(second.Objects.FindId(point));
                Assert.True(second.Modified);
            })
            select unit).Bracket().OnMainThread);
    }
#endif
}
