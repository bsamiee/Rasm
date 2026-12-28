using System.Reflection;
using System.Runtime.InteropServices;
using System.Runtime.Versioning;
using Eto.Drawing;
using Grasshopper2.Components;
using Grasshopper2.Data;
using Grasshopper2.Doc;
using Grasshopper2.Framework;
using Grasshopper2.Parameters;
using Grasshopper2.Parameters.Special;
using Grasshopper2.UI.Canvas;
using Grasshopper2.Undo;
using Rasm.Grasshopper.Documents;
using Rasm.Grasshopper.Files;
using Rasm.Grasshopper.PlugIns;
using Rasm.Grasshopper.Solutions;
using Rasm.Grasshopper.Tests.Components;
using Rasm.Grasshopper.Tests.Components;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.Storage.Files;
using Xunit;

namespace Rasm.Grasshopper.Tests.Files;

// --- [TESTS] ---------------------------------------------------------------------------

[Collection(typeof(Grasshopper2PlugIn))]
public sealed class SourceTests(Fixtures fixtures) {

    // --- [STARTUP]

    [Fact]
    public Task StartupReportsUnloadedPluginsAndEveryManagedFailureWithItsCause()
        => RhinoHost.RunAsync(IO.lift(static environment => {
            const string FailedLocation = "Geometry.gh2";
            const string PendingLocation = "ModelChecks.gh2";
            ReflectionTypeLoadException dependency = new([null, null], [new FileNotFoundException("GeometryData.dll"), new MissingMethodException("ReadShape")]);
            FormatException declaration = new("Invalid section definition");
            Plugins plugins = Plugins.Empty.AddScopedLocation(FailedLocation).AddScopedLocation(PendingLocation)
                .AddFailedLocation(FailedLocation, new FailureInfo(FailedLocation, "Geometry could not load its types", FailureKind.VersioningMismatch, dependency));
            Seq<Fin<Type>> registrations = PluginShell.Registered([
                new Hosted.Data(typeof(PlaneSurface), IO.fail<(Type Host, Guid Id)>(Error.New(declaration))),
                new Hosted.Data(typeof(NurbsSurface), IO.fail<(Type Host, Guid Id)>(Error.New("The definition has no serialization identity"))),
            ]);
            Fin<Unit> startup = IO.lift(() => GrasshopperHost.Startup(unit, plugins, LoadState.Core, registrations)).RunSafe(environment);

            InvalidOperationException startupFailure = Assert.Throws<InvalidOperationException>(() => startup.ThrowIfFail());
            Assert.Same(startupFailure, startup.RequireFailure().ToException());
            Assert.Collection(Assert.IsType<AggregateException>(startupFailure.InnerException).InnerExceptions,
                failed => {
                    Assert.Equal($"({FailedLocation}, {nameof(FailureKind.VersioningMismatch)}) {RhinoReason.Failed.Message}", failed.Message);
                    Assert.Same(dependency, failed.InnerException?.InnerException);
                },
                static pending => Assert.Equal($"{PendingLocation} {RhinoReason.Unfinished.Message}", pending.Message),
                malformed => {
                    Assert.Equal($"{typeof(PlaneSurface)} {RhinoReason.Declined.Message}", malformed.Message);
                    Assert.Same(declaration, malformed.InnerException);
                },
                static unidentified => {
                    Assert.Equal($"{typeof(NurbsSurface)} {RhinoReason.Declined.Message}", unidentified.Message);
                    Assert.Equal("The definition has no serialization identity", unidentified.InnerException?.Message);
                });
            return unit;
        }).OnMainThread);

    [Fact]
    public Task AThrowingRegistrationKeepsEarlierRefusalsAndStillRegistersLaterMarkers()
        => RhinoHost.RunAsync(IO.lift(static () => {
            InvalidOperationException thrown = new("Host construction failed");
            Seq<Fin<Type>> rows = PluginShell.Registered([
                new Hosted.Data(typeof(PlaneSurface), IO.fail<(Type Host, Guid Id)>(Error.New("The definition has no serialization identity"))),
                new Hosted.Object(typeof(NurbsSurface), () => throw thrown),
                Hosting.Object<Subtraction>(),
            ]);
            Seq<Fault<RhinoReason>> refused = rows.Choose(static row => row.Match(
                Succ: static _ => Option<Fault<RhinoReason>>.None,
                Fail: static error => Some(Assert.IsType<Fault<RhinoReason>>(error))));

            Assert.Equal(Seq<object?>(typeof(PlaneSurface), typeof(NurbsSurface)), refused.Map(static fault => fault.Subject));
            Assert.All(refused, static fault => Assert.Equal(Some(RhinoReason.Declined), fault.Reason));
            Assert.Equal(Some<Exception>(thrown), refused[1].Inner.Map(static inner => inner.ToException()));
            Assert.Contains(Assert.IsType<Hosted.Object>(Hosting.Object<Subtraction>()).Host().Map(static made => made.Host), rows);
        }).OnMainThread);

    [Fact]
    public Task EveryMissingCoreRequirementFailsUnavailableBeforePackageRestoration()
        => RhinoHost.RunAsync(
            from ids in IO.lift(static () => (Solver: Guid.NewGuid(), Canvas: Guid.NewGuid()))
            let solver = new PluginRequirement(ids.Solver, nameof(PluginServer), new Version(1, 0), core: true, [Guid.NewGuid()])
            let canvas = new PluginRequirement(ids.Canvas, nameof(Document), new Version(2, 1), core: true, [Guid.NewGuid()])
            from failed in PluginRestore.Restore(new PluginRequirements([solver, canvas]), Installation.Fleeting).Try().Run().As()
            from observed in IO.lift(() => {
                Seq<Fault<RhinoReason>> damaged = Assert.IsType<ManyErrors>(failed.RequireFailure()).Errors.Map(static error => Assert.IsType<Fault<RhinoReason>>(error));
                Assert.All(damaged, static fault => Assert.Equal(Some(RhinoReason.Unavailable), fault.Reason));
                Assert.Equal(
                    Seq<object?>((ids.Solver, nameof(PluginServer), new Version(1, 0)), (ids.Canvas, nameof(Document), new Version(2, 1))),
                    damaged.Map(static fault => fault.Subject));
            })
            select unit);

    // --- [DOCUMENTS]

    [Fact]
    [Trait(nameof(UnsupportedOSPlatformAttribute), nameof(OSPlatform.Linux))]
    public async Task ACopyContainsTheUnsavedEditWithoutMovingTheOriginalOrClosingABorrowedDocument() {
        FilePath original = FilePath.From(await fixtures.PathAsync("balance.ghz")).ThrowIfFail();
        FilePath copy = FilePath.From(await fixtures.PathAsync("revision.ghz")).ThrowIfFail();
        double[] differences = await RhinoHost.RunAsync((
            from graph in Definition.With<Subtraction>(Garden.TreeFromList([11d]), Garden.TreeFromList([7d]))
            from saved in new GrasshopperTarget.File(original).Write(graph.Document, FileContents.Objects)
            from edited in DocumentEdit.Apply(graph.Document, ("Change", "Stock"),
                new DocumentEdit.Assign(graph.Component.Parameters.Input(0), Garden.TreeFromList([23d])))
            from copied in new GrasshopperTarget.Copy(copy).Write(graph.Document, FileContents.Objects)
            from borrowed in new GrasshopperSource.OnDisk(original).Open(new Opening { Blocking = [graph.Document] }).Bracket()
            from associated in IO.lift(() => {
                Assert.Same(graph.Document, borrowed);
                Assert.Equal(original.To(), borrowed.File.Path);
                Assert.NotEqual(DocumentState.Closed, borrowed.State);
            })
            from older in new GrasshopperSource.OnDisk(original).Open(new Opening())
            from newer in use(() => {
                DocumentIO reader = new(document: null, trackFiles: false, reportErrors: false, retainRoot: false, resolvePlugins: false);
                Assert.True(reader.Open(copy.To()));
                return reader.Document;
            }, static document => IO.lift(document.Close).OnMainThread)
            from first in DocumentSolutions.Solve(older, SolutionMode.Headless)
            from second in DocumentSolutions.Solve(newer, SolutionMode.Headless)
            let id = graph.Component.InstanceId
            select new[] {
                Assert.Single(Definition.Output<double>(Assert.IsType<Component>(older.Objects.FindComponent(id), exactMatch: false)).AllItems),
                Assert.Single(Definition.Output<double>(Assert.IsType<Component>(newer.Objects.FindComponent(id), exactMatch: false)).AllItems),
            }).Bracket());
        Assert.Equal([4d, 16d], differences);
    }

    [Theory]
    [InlineData(1, 17d, true)]
    [InlineData(2, 5d, false)]
    [Trait(nameof(UnsupportedOSPlatformAttribute), nameof(OSPlatform.Linux))]
    public async Task RecoveryPrefersTheOriginalOnlyAfterItsTimestampPassesTheOneSecondMargin(int advance, double expected, bool modified) {
        string original = await fixtures.PathAsync("original.ghz");
        string autosave = await fixtures.PathAsync("unsaved.ghz");
        (double value, bool changed, string path) = await RhinoHost.RunAsync((
            from graph in Definition.With<Subtraction>(Garden.TreeFromList([9d]), Garden.TreeFromList([4d]))
            from entry in IO.lift(() => {
                DocumentIO writer = new(graph.Document, trackFiles: false, reportErrors: false, retainRoot: false, resolvePlugins: false);
                Assert.True(writer.SaveCopy(original, FileContents.Objects));
                graph.Component.Parameters.Input(0).PersistentDataWeak = Garden.TreeFromList([21d]);
                Assert.True(writer.SaveCopy(autosave, FileContents.Objects));
                return new SessionEntry(original, wasModified: true, autosave, File.GetLastWriteTimeUtc(original).AddSeconds(-advance));
            }).OnMainThread
            from recovered in new GrasshopperSource.Recovered(entry).Open(new Opening())
            let state = recovered.Modified
            from report in DocumentSolutions.Solve(recovered, SolutionMode.Headless)
            select (Assert.Single(Definition.Output<double>(Assert.IsType<Component>(recovered.Objects.FindComponent(graph.Component.InstanceId), exactMatch: false)).AllItems),
                state, recovered.File.Path)).Bracket());
        Assert.Equal((expected, modified, original), (value, changed, path));
    }

    [Fact]
    public async Task AMissingFileReportsItsPathWithoutReplacingTheCurrentDocument() {
        FilePath path = FilePath.From(await fixtures.PathAsync("absent.ghz")).ThrowIfFail();
        await RhinoHost.RunAsync((
            from current in GrasshopperHost.Inert
            let bag = new DocumentBag(current)
            from failed in new GrasshopperSource.OnDisk(path).Open(new Opening { Bag = Some(bag) }).Try().Run().As()
            from observed in IO.lift(() => {
                Assert.Equal(path.To(), Expect.FailedReason(failed, RhinoReason.Missing).Subject);
                Assert.Same(current, bag.Current);
                Assert.Single(bag.All);
            })
            select unit).Bracket().OnMainThread);
    }

    [Theory]
    [InlineData(true)]
    [InlineData(false)]
    public Task ReturningAChildInvokesOnlyTheRequestedHandlerAndCannotPopItsParentFirst(bool accept)
        => RhinoHost.RunAsync((
            from parent in GrasshopperHost.Inert
            let bag = new DocumentBag(parent)
            from child in new GrasshopperSource.Empty().Open(new Opening { Bag = Some(bag), Parent = Some(parent) })
            from released in Scopes.Released(child.Close)
            let decisions = Atom(Seq<bool>())
            from handlers in IO.lift(() => {
                Assert.True(bag.RegisterAcceptHandler(child, _ => decisions.Swap(rows => rows.Add(true))));
                Assert.True(bag.RegisterRejectHandler(child, _ => decisions.Swap(rows => rows.Add(false))));
            })
            let target = accept ? (GrasshopperTarget)new GrasshopperTarget.Parent(bag) : new GrasshopperTarget.Discard(bag)
            from failed in target.Write(parent, FileContents.All).Try().Run().As()
            from untouched in IO.lift(() => {
                Assert.Equal(parent.Identity, Expect.FailedReason(failed, RhinoReason.Missing).Subject);
                Assert.Same(child, bag.Current);
                Assert.Empty(decisions.Value);
            })
            from returned in target.Write(child, FileContents.All)
            from observed in IO.lift(() => {
                Assert.Same(parent, bag.Current);
                Assert.Equal(accept, Assert.Single(decisions.Value));
            })
            select unit).Bracket().OnMainThread);

    [Fact]
    [Trait(nameof(UnsupportedOSPlatformAttribute), nameof(OSPlatform.Linux))]
    public Task MergingTheSameDefinitionTwiceKeepsBothCopiesWiredLocallyAndUndoRemovesOnlyTheSecond()
        => RhinoHost.RunAsync((
            from source in Definition.With<Subtraction>(Garden.TreeFromList([13d]), Garden.TreeFromList([2d]))
            let output = new Relay()
            from content in IO.lift(() => {
                Assert.True(source.Document.Objects.Add(output, new PointF(320, 0)));
                Assert.True(Connections.Connect(source.Component.Parameters.Output(0), output, ActionList.Empty));
                GrasshopperIO.DataBase.Node node = GrasshopperIO.DataBase.Node.Create(nameof(Document));
                source.Document.Store(node, FileContents.Objects);
                return GrasshopperIO.IO.WriteNodeToByteArray(node, pathHint: null);
            })
            from document in GrasshopperHost.Inert
            from first in use(() => new MemoryStream(content, writable: false))
            from second in use(() => new MemoryStream(content, writable: false))
            from left in DocumentEdit.Apply(document, ("Merge", "Left"),
                new DocumentEdit.Merge(new GrasshopperSource.Content(first), new PointF(-300, 20)))
            from right in DocumentEdit.Apply(document, ("Merge", "Right"),
                new DocumentEdit.Merge(new GrasshopperSource.Content(second), new PointF(300, 20)))
            from observed in IO.lift(() => {
                Assert.Equal(4, document.Objects.Count);
                Seq<WireEnds> wires = Seq(left, right).Map(copy => {
                    Component component = Assert.Single(copy.Placed.OfType<Component>());
                    Relay relay = Assert.Single(copy.Placed.OfType<Relay>());
                    IParameter port = component.Parameters.Output(0);
                    Assert.True(Definition.Wired(port, relay));
                    Assert.NotEqual(source.Component.InstanceId, component.InstanceId);
                    return new WireEnds(port.InstanceId, relay.InstanceId);
                }).Strict();
                document.Undo.Undo();
                Assert.Equal(left.Placed.Select(static item => item.InstanceId).Order(), document.Objects.Forwards.Select(static item => item.InstanceId).Order());
                Assert.Equal(wires[0], Assert.Single(document.Objects.AllWires));
                document.Undo.Redo();
                Assert.Equal(wires.Order(), document.Objects.AllWires.Order());
            })
            select unit).Bracket().OnMainThread);
}
