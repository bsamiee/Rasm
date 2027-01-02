using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Events;
using Rasm.RhinoCommon.PlugIns.Commands;
using Rhino;
using Rhino.Commands;
using Rhino.DocObjects;
using Rhino.Input;
using Rhino.Input.Custom;
using Xunit;

namespace Rasm.RhinoCommon.Tests.PlugIns.Commands;

// --- [TESTS] ---------------------------------------------------------------------------

[Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
public sealed class CommandTests(Fixtures fixtures) {
    private static IO<Atom<Seq<T>>> Recorded<T>(HostEvent<T> source)
        => from rows in atomIO(Seq<T>())
           from attached in source.Subscribe(row => rows.Swap(prior => prior.Add(row)))
           select rows;

    [Fact(Timeout = 30_000)]
    public async Task ScriptedPicksReachOnlyTheirDocumentInOrderAfterRhinoReleasesTheGetters() {
        Point3d[] path = [new(2, 3, 5), new(-7, 11, 13), new(17, 19, -23)];
        Macro draw = new(nameof(Polyline), [.. path.Select(static point => MacroStep.Of(point)), MacroStep.Enter]) { Scripted = true };
        HostEvent<GetCompletedEventArgs> getters = HostEvent.Of<GetCompletedEventArgs>(
            static h => CommandLineEvents.GetCompleted += h, static h => CommandLineEvents.GetCompleted -= h);

        (uint serial, Guid command, Seq<CommandObservation> rows) = await RhinoHost.InDocumentAsync(fixtures, doc => RhinoHost.Headless(second =>
            from id in IO.lift(() => Command.LookupCommandId(draw.Command, searchForEnglishName: true))
            let number = doc.RuntimeSerialNumber
            from observed in Recorded(RhinoCommands.Observed.In(doc))
            from elsewhere in Recorded(RhinoCommands.Observed.In(second))
            from native in Recorded(getters.Choose(args => Some((Event: (args.EventSequence, args.ScriptSerialNumber, args.CommandNestingDepth, args.CommandEnglishName),
                Inline: observed.Value.Exists(row => row.EventSequence == args.EventSequence)))))
            from completed in RhinoHost.Observed(RhinoCommands.Ended.In(doc).Choose(args => Conversions.Present(args.CommandId == id, args.CommandResult)), draw.Run(doc))
            from drained in MainLoop.Turn
            from recorded in IO.lift(() => {
                Assert.Equal(Result.Success, completed);
                Assert.Empty(elsewhere.Value);
                Assert.All(native.Value, static row => Assert.False(row.Inline));
                Assert.Equal(native.Value.Map(static row => row.Event), observed.Value.Filter(static row => row.Value is CompletedGet)
                    .Map(static row => (row.EventSequence, row.ScriptSerialNumber, row.CommandNestingDepth, row.CommandEnglishName)));
            })
            select (number, id, observed.Value)), RhinoProcess.Bound()).WaitAsync(TestContext.Current.CancellationToken);

        Assert.NotEqual(Guid.Empty, command);
        Assert.All(rows, row => Assert.Equal(serial, row.DocumentSerialNumber));
        long[] order = [.. rows.Map(static row => row.EventSequence)];
        Assert.Equal(order.Distinct().Order(), order);
        CommandObservation resolved = Assert.Single(rows, row => row.Value is CommandNameResolvedEventArgs name && name.ResolvedCommandId == command);
        Assert.NotEqual(0u, resolved.ScriptSerialNumber);
        Assert.True(resolved.Value is CommandNameResolvedEventArgs word && word.Prefixes.HasFlag(CommandLinePrefixes.English | CommandLinePrefixes.Script));
        Assert.Equal(Seq(CommandLineScriptState.Queued, CommandLineScriptState.Completed),
            rows.Choose(row => row.ScriptSerialNumber == resolved.ScriptSerialNumber && row.Value is CommandLineScriptStateChangedEventArgs script
                ? Some(script.State) : None));
        Assert.Contains(rows, row => row.CommandId == command && row.ScriptSerialNumber == resolved.ScriptSerialNumber &&
            row.Value is GetPromptedEventArgs { GetterKind: GetterKind.GetPoint, AcceptsPoint: true, ScriptInputAvailable: true });
        Seq<CommandObservation> answers = rows.Filter(static row => row.Value is CompletedGet);
        Assert.All(answers, row => Assert.Equal((command, resolved.ScriptSerialNumber), (row.CommandId, row.ScriptSerialNumber)));
        Assert.Equal(path, rows.Choose(static row => row.Value is CommandLineTokenProcessedEventArgs { Disposition: CommandLineTokenDisposition.Point } token
            ? Some(token.Point) : None));
        Assert.Equal(path, answers.Choose(static row => row.Value is CompletedGet { Result: GetResult.Point, GetterKind: GetterKind.GetPoint, Answer: Point3d point }
            ? Some(point) : None));
    }

    [Fact]
    public async Task APreselectionIsRecordedWithoutAPromptAndSurvivesTheObjectsDeletion() {
        (Guid identity, Seq<CommandObservation> observed) = await RhinoHost.InDocumentAsync(fixtures, static doc =>
            from id in Commits.Write(doc, IO.lift(() => doc.Objects.AddPoint(new Point3d(2, 3, 5))))
            from watching in Recorded(RhinoCommands.Observed.In(doc))
            from picked in RhinoCommands.RunProxyCommand(doc, IO.lift(() => {
                Assert.True(doc.Objects.Select(id));
                using GetObject getter = new() { GeometryFilter = ObjectType.Point };
                getter.EnablePostSelect(false);
                Assert.Equal(GetResult.Object, getter.GetMultiple(1, 1));
                Assert.True(getter.ObjectsWerePreselected);
            }))
            from deleted in Commits.Write(doc, Calls.Accepted(() => doc.Objects.Delete(id, quiet: true)))
            from drained in MainLoop.Turn
            select (id, watching.Value), RhinoProcess.Bound());

        Assert.DoesNotContain(observed, static row => row.Value is GetPromptedEventArgs);
        CommandObservation selection = Assert.Single(observed, static row => row.Value is CompletedGet);
        Assert.True(selection.Value is CompletedGet {
            GetterKind: GetterKind.GetObject, Result: GetResult.Object, CommandResult: Result.Success,
            MinimumObjectCount: 1, MaximumObjectCount: 1, ObjectsWerePreselected: true, Answer: Seq<PickCapture> picks,
        } && picks is [{ ObjectId: var selected }] && selected == identity, selection.ToString());
    }

    [Theory(Timeout = 30_000)]
    [InlineData(false)]
    [InlineData(true)]
    public async Task AChainedMacroCompletesAfterItsLastScriptedCommandEditsTheDocument(bool markEnd) {
        Point3d start = new(3, 5, 7);
        Point3d end = new(-11, 13, 17);
        Option<Point3d> last = Conversions.Present(markEnd, end);
        Macro line = new(nameof(Line), [start, end]) {
            Entry = MacroEntry.Input, Scripted = true,
            Then = last.Map(static point => new Macro(nameof(Point), [point]) { Entry = MacroEntry.Input, Scripted = true }),
        };
        Macro chain = new(nameof(Point), [start]) { Scripted = true, Then = Some(line) };
        static Option<(Guid, uint, RunMode, Option<Result>)> Entry(CommandEvent args, Option<Result> result)
            => Some((args.CommandId, args.DocumentRuntimeSerialNumber, args.RunMode, result));

        await RhinoHost.InDocumentAsync(fixtures, doc =>
            from pointId in IO.lift(() => Command.LookupCommandId(chain.Command, searchForEnglishName: true))
            from lineId in IO.lift(() => Command.LookupCommandId(line.Command, searchForEnglishName: true))
            let serial = doc.RuntimeSerialNumber
            from events in Recorded(RhinoCommands.Began.In(doc).Choose(static args => Entry(args, None))
                + RhinoCommands.Ended.In(doc).Choose(static args => Entry(args, Some(args.CommandResult))))
            from drawn in chain.Completed(doc)
            let delivered = events.Value
            from geometry in IO.lift(() => {
                Assert.Equal<Point3d>((Seq(start) + last.ToSeq()).Order(), doc.Objects.GetObjectList(ObjectType.Point).OfType<PointObject>()
                    .Select(static point => point.PointGeometry.Location).Order());
                Curve curve = Assert.Single(doc.Objects.GetObjectList(ObjectType.Curve).OfType<CurveObject>()).CurveGeometry;
                Assert.Equal((start, end), (curve.PointAtStart, curve.PointAtEnd));
                Assert.NotEqual(Guid.Empty, pointId);
                Assert.NotEqual(Guid.Empty, lineId);
                Seq<Guid> commands = Seq(pointId, lineId) + last.Map(_ => pointId).ToSeq();
                Assert.Equal(commands.Bind(id => Seq((id, serial, RunMode.Scripted, Option<Result>.None), (id, serial, RunMode.Scripted, Some(Result.Success)))), delivered);
            }).OnMainThread
            select unit, RhinoProcess.Bound()).WaitAsync(TestContext.Current.CancellationToken);
    }

    [Fact(Timeout = 30_000)]
    public async Task ACompletedPointDoesNotHideAnUnknownWordLeftInTheScript() {
        Macro draw = new(nameof(Point), [Point3d.Origin, MacroStep.Word(nameof(ACompletedPointDoesNotHideAnUnknownWordLeftInTheScript))]) { Scripted = true };
        Fin<Unit> result = await RhinoHost.InDocumentAsync(fixtures, doc =>
            from attempted in draw.Completed(doc).Try().Run().As()
            from placed in IO.lift(() => Assert.Single(doc.Objects.GetObjectList(ObjectType.Point))).OnMainThread
            select attempted, RhinoProcess.Bound()).WaitAsync(TestContext.Current.CancellationToken);

        Expect.FailedReason(result, RhinoReason.Unknown);
    }

    [Fact(Timeout = 30_000)]
    public async Task ABlockedCallerLeavesNoQueuedScriptForTheNextTurn() {
        Macro point = new(nameof(Point), [new Point3d(2, 3, 5)]) { Entry = MacroEntry.Input, Scripted = true };
        await RhinoHost.InDocumentAsync(fixtures, doc =>
            from scripts in Recorded(CommandObservation.Dispatch.Choose(row => Conversions.Present(
                row.DocumentSerialNumber == doc.RuntimeSerialNumber && row.Value is CommandLineScriptStateChangedEventArgs { State: CommandLineScriptState.Queued }, row)))
            from refused in IO.lift(() => Expect.FailedReason(Session.Run(point.Completed(doc)), RhinoReason.Unavailable))
            from resumed in MainLoop.Turn
            from untouched in IO.lift(() => Assert.Empty(scripts.Value))
            from drawn in point.Completed(doc)
            from completed in IO.lift(() => {
                Assert.Single(scripts.Value);
                Assert.Single(doc.Objects.GetObjectList(ObjectType.Point));
            }).OnMainThread
            select unit, RhinoProcess.Bound()).WaitAsync(TestContext.Current.CancellationToken);
    }

    [Fact(Timeout = 30_000)]
    public async Task ACallbackFromAFinishedCommandWaitsForTheCurrentCommandWhileItsOwnNestedCallsRun() {
        CancellationToken cancellation = TestContext.Current.CancellationToken;
        ExecutionContext prior = await RhinoHost.RunAsync(Session.SerializedCommand(IO.lift(static () => Assert.IsType<ExecutionContext>(ExecutionContext.Capture()))));
        Task<Unit>? pending = null;
        await RhinoHost.RunAsync(Session.SerializedCommand(Session.SerializedCommand(IO.lift(() => {
            ExecutionContext.Run(prior, _ => pending = Session.SerializedCommand(unitIO).RunAsync(cancellation).AsTask(), state: null);
            Assert.False(pending?.IsCompleted);
        })))).WaitAsync(cancellation);
        Assert.NotNull(pending);
        await pending;
    }

    [Fact]
    public async Task ANestedProxyFinishesInTheSameCommandAndPropagatesItsFailureToTheCaller() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        Error declined = Fault.Of(RhinoReason.Declined, doc.RuntimeSerialNumber);
        Point3d marker = new(3d, 4d, 5d);
        IO<Unit> nested = IO.lift(Command.GetCommandStack).Bind(stack => RhinoCommands.RunProxyCommand(doc, IO.lift(() => {
            Assert.NotEmpty(stack);
            Assert.Equal(stack, Command.GetCommandStack());
            Assert.NotEqual(Guid.Empty, doc.Objects.AddPoint(marker));
        }) >> IO.fail<Unit>(declined)));

        Assert.Equal(declined, await RhinoHost.Native(RhinoCommands.RunProxyCommand(doc, nested)).RequireFailureAsync());
        Assert.False(await RhinoHost.RunAsync(IO.lift(Command.InCommand).OnMainThread));
        Assert.Single(await RhinoHost.RunAsync(IO.lift(() => doc.Objects.GetObjectList(ObjectType.Point).OfType<PointObject>()
            .Where(point => point.PointGeometry.Location == marker).ToArray()).OnMainThread));
    }
}
