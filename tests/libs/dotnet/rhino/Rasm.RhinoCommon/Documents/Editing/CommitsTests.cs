using LanguageExt.ClassInstances;
using Rasm.RhinoCommon.Documents.Attachments;
using Rasm.RhinoCommon.Documents.Blocks;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Documents.Tables;
using Rhino;
using Rhino.DocObjects;
using Xunit;

namespace Rasm.RhinoCommon.Tests.Documents.Editing;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class CommitsTests {
    private sealed record ModelState(
        Seq<Guid> Objects, Point3d Place, int Layer, string? Stroke, Seq<string> Layers, string? Height, bool Shallow, string Block, Point3d Member, Guid Known) {
        internal static ModelState Of(RhinoDoc doc, Guid point, Guid definition) {
            PointObject mark = Assert.IsType<PointObject>(doc.Objects.FindId(point));
            InstanceDefinition block = Assert.IsType<InstanceDefinition>(doc.InstanceDefinitions.FindId(definition));
            RhinoObject member = Assert.Single(block.GetObjects());
            return new(
                toSeq(doc.Objects.GetObjectList(new ObjectEnumeratorSettings())).Map(static held => held.Id).Strict(),
                mark.PointGeometry.Location, mark.Attributes.LayerIndex, mark.Attributes.GetUserString("Stroke"),
                toSeq(doc.Layers.Where(static layer => !layer.IsDeleted).Select(static layer => layer.FullPath)).Strict(),
                doc.Strings.GetValue("Height"), string.IsNullOrEmpty(doc.Strings.GetValue("Depth")),
                block.Name, Assert.IsType<Point>(member.Geometry).Location, PlacedRecord.Names(block).ThrowIfFail()[member.Id]);
        }
    }

    [Fact]
    public async Task AJoinedCommitLeavesTheCallersRecordOpenAndAllThreeWritesUndoTogether() {
        (uint begun, Recording inner, uint open, string name, int placed, int left) = await RhinoHost.RunAsync(RhinoHost.Headless(static doc =>
            from begun in IO.lift(() => doc.BeginUndoRecord("Outer"))
            from first in IO.lift(() => doc.Objects.AddPoint(Point3d.Origin))
            from middle in Commits.Record(doc, "Inner", IO.lift(() => doc.Objects.AddPoint(new Point3d(1, 0, 0))))
            let open = doc.CurrentUndoRecordSerialNumber
            from last in IO.lift(() => doc.Objects.AddPoint(new Point3d(2, 0, 0)))
            from ended in Calls.Accepted(() => doc.EndUndoRecord(begun))
            let name = Assert.Single(doc.GetUndoRecords()).Description
            let placed = doc.Objects.ObjectCount(new ObjectEnumeratorSettings())
            from undone in Calls.Accepted(doc.Undo)
            select (begun, middle.Recording, open, name, placed, doc.Objects.ObjectCount(new ObjectEnumeratorSettings()))));

        Assert.IsType<Recording.Joined>(inner);
        Assert.Equal((begun, "Outer", 3, 0), (open, name, placed, left));
    }

    [Fact]
    public async Task ACallbackFromAClosedRecordStillRollsBackItsOwnUnrecordedEdit() {
        Error refusal = Error.New(nameof(ACallbackFromAClosedRecordStillRollsBackItsOwnUnrecordedEdit));
        (Fin<Unit> result, int left) = await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
            from prior in Commits.Write(doc, IO.lift(static () => Assert.IsType<ExecutionContext>(ExecutionContext.Capture())))
            from disabled in IO.lift(() => { doc.UndoRecordingEnabled = false; })
            from result in IO.liftAsync(() => {
                Task<Fin<Unit>>? pending = null;
                ExecutionContext.Run(prior, _ => pending = RhinoHost.RunSafeAsync(Commits.Write(doc,
                    IO.lift(() => Assert.NotEqual(Guid.Empty, doc.Objects.AddPoint(Point3d.Origin))) >> IO.fail<Unit>(refusal))), state: null);
                Assert.NotNull(pending);
                return pending;
            })
            select (result, doc.Objects.ObjectCount(new ObjectEnumeratorSettings()))));

        Assert.Same(refusal, result.RequireFailure());
        Assert.Equal(0, left);
    }

    [Fact]
    public async Task ACompensatingWriteDoesNotPreventUndoOfTheRestOfTheRecord() {
        (Fin<Unit> result, int left) = await RhinoHost.RunAsync(RhinoHost.Headless(static doc =>
            from result in Commits.Write(doc,
                from first in IO.lift(() => doc.Objects.AddPoint(Point3d.Origin))
                from second in EditTransaction.Run(edit => edit.Apply(IO.lift(() => doc.Objects.AddPoint(new Point3d(2, 3, 5))),
                    added => Commits.Write(doc, Calls.Accepted(() => doc.Objects.Delete(added, quiet: true)))))
                from refused in IO.fail<Unit>(Errors.Closed)
                select refused).Try().Run().As()
            select (result, doc.Objects.ObjectCount(new ObjectEnumeratorSettings()))));

        Assert.Equal(Errors.Closed, result.RequireFailure());
        Assert.Equal(0, left);
    }

    [Fact]
    public async Task ARefusedJoinedEditTakesBackEveryKindOfWriteAndKeepsTheCallersEarlierOne() {
        Error refusal = Error.New(nameof(ARefusedJoinedEditTakesBackEveryKindOfWriteAndKeepsTheCallersEarlierOne));
        using Point original = new(new Point3d(2, 3, 5));
        using Point replacement = new(new Point3d(7, 11, 13));
        (uint record, uint current, Fin<Unit> result, ModelState before, ModelState after) = await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
            from noted in IO.lift(() => doc.Strings.SetString("Height", "2"))
            from block in Definitions.Add(doc, new DefinitionMetadata("Anchor"), Point3d.Origin, [new GeometryPair(original, None)])
            from record in IO.lift(() => doc.BeginUndoRecord("Survey"))
            from kept in IO.lift(() => doc.Objects.AddPoint(new Point3d(2, 3, 5)))
            from before in IO.lift(() => ModelState.Of(doc, kept, block))
            from attempt in Commits.Commit(doc, "Finish",
                from finish in Layers.Table.Put(doc, "Finish", [])
                from mark in IO.lift(() => doc.Objects.AddPoint(Point3d.Origin))
                from styled in ObjectEdits.Attributes(doc, new ObjectTarget.Ids([kept]), _ => [Step.Of<ObjectAttributes>(attributes => {
                    attributes.LayerIndex = finish.Index;
                    return attributes.SetUserString("Stroke", "Bold");
                })])
                from moved in ObjectEdits.Edit<Point>(doc, new ObjectTarget.Ids([kept]), static _ => [Step.Transformed<Point>(Transform.Translation(7, 0, 0))])
                from written in UserText.Write(doc, toHashMap<EqStringOrdinalIgnoreCase, string, Option<string>>(Seq(("Height", Some("7")), ("Depth", Some("3")))))
                from reshaped in Definitions.ModifyGeometry(doc, block, [new GeometryPair(replacement, None)])
                from renamed in Definitions.ModifyMetadata(doc, block, new DefinitionMetadata("Bolt"))
                from refused in IO.fail<Unit>(refusal)
                select refused, new Redraw.Silent()).Try().Run().As()
            let current = doc.CurrentUndoRecordSerialNumber
            from after in IO.lift(() => ModelState.Of(doc, kept, block))
            from ended in Calls.Accepted(() => doc.EndUndoRecord(record))
            select (record, current, attempt, before, after)));

        Assert.Same(refusal, result.RequireFailure());
        Assert.Equal(record, current);
        Assert.Equal(before, after);
    }

    [Theory]
    [InlineData(ObjectType.InstanceReference)]
    [InlineData(ObjectType.ClipPlane)]
    [InlineData(ObjectType.Light)]
    public async Task ARefusedMoveOfALockedObjectSwapsItBackAndNeverTakesItOutOfTheDocument(ObjectType kind) {
        Error refusal = Error.New(nameof(ARefusedMoveOfALockedObjectSwapsItBackAndNeverTakesItOutOfTheDocument));
        Atom<int> returned = Atom(0);
        (Fin<Unit> result, Point3d moved, Point3d place, bool locked) = await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
            from id in IO.lift(() => Standing(doc))
            from held in Calls.Accepted(() => doc.Objects.Lock(id, ignoreLayerMode: true))
            from watched in DocumentEvents.ObjectUndeleted.In(doc).Subscribe(_ => returned.Swap(static count => count + 1))
            let reached = Atom(Point3d.Unset)
            from outcome in Commits.Commit(doc, "Survey", Commits.Commit(doc, "Refused",
                from shifted in ObjectEdits.Transform(doc, new ObjectTarget.Ids([id]), Transform.Translation(3, 5, 0), modes: ObjectModes.Ignored)
                from noted in IO.lift(() => reached.Swap(_ => Place(doc, id)))
                from refused in IO.fail<Unit>(refusal)
                select refused).Try().Run().As())
            select (outcome, reached.Value, Place(doc, id), doc.Objects.FindId(id) is { IsLocked: true })));

        Assert.Same(refusal, result.RequireFailure());
        Assert.Equal((new Point3d(4, 7, 3), new Point3d(1, 2, 3), true, 0), (moved, place, locked, returned.Value));

        Guid Standing(RhinoDoc doc) {
            using Point mark = new(Point3d.Origin);
            using Light lamp = new() { LightStyle = LightStyle.WorldPoint, Location = new Point3d(1, 2, 3) };
            return kind switch {
                ObjectType.InstanceReference => doc.Objects.AddInstanceObject(doc.InstanceDefinitions.Add("Pane", "", Point3d.Origin, [mark]), Transform.Translation(1, 2, 3)),
                ObjectType.ClipPlane => doc.Objects.AddClippingPlane(new Plane(new Point3d(1, 2, 3), Vector3d.ZAxis), 1, 1, Guid.NewGuid()),
                _ => doc.Lights[doc.Lights.Add(lamp)].Id,
            };
        }

        static Point3d Place(RhinoDoc doc, Guid id)
            => doc.Objects.FindId(id)?.Geometry switch {
                InstanceReferenceGeometry { Xform: var xform } => xform * Point3d.Origin,
                ClippingPlaneSurface { Plane.Origin: var origin } => origin,
                Light { Location: var location } => location,
                _ => Point3d.Unset,
            };
    }

    [Fact]
    public async Task ACommitSaysWhetherItLeftARecordOfItsOwn() {
        (uint serial, Recording[] recordings, int placed) = await RhinoHost.RunAsync(RhinoHost.Headless(static doc => {
            IO<Guid> datum = IO.lift(() => doc.Objects.AddPoint(Point3d.Origin));
            return from own in Commits.Record(doc, "Place datum", datum, new Redraw.Silent())
                   from empty in Commits.Record(doc, "Nothing", unitIO, new Redraw.Silent())
                   from disabled in IO.lift(() => { doc.UndoRecordingEnabled = false; })
                   from unrecorded in Commits.Record(doc, "Unseen", datum, new Redraw.Silent())
                   select (Assert.Single(doc.GetUndoRecords()).SerialNumber, new[] { own.Recording, empty.Recording, unrecorded.Recording },
                       doc.Objects.ObjectCount(new ObjectEnumeratorSettings()));
        }));

        Assert.Equal([new Recording.Own(serial), new Recording.Empty(), new Recording.Unrecorded()], recordings);
        Assert.Equal(2, placed);
    }

    [Fact]
    public async Task WhatFollowsAnEditJoinsTheUndoStepItWasMadeIn() {
        (int records, int placed, int left) = await RhinoHost.RunAsync(RhinoHost.Headless(static doc =>
            (from followed in Commits.Follow(doc, "Mark", DocumentEvents.ObjectAdded.In(doc), _ => IO.lift(() => doc.Objects.AddPoint(Point3d.Origin)).Map(unit))
             from begun in IO.lift(() => doc.BeginUndoRecord("Place"))
             from line in IO.lift(() => doc.Objects.AddLine(new Line(Point3d.Origin, new Point3d(1, 0, 0))))
             from ended in Calls.Accepted(() => doc.EndUndoRecord(begun))
             let records = doc.GetUndoRecords().Length
             let placed = doc.Objects.ObjectCount(new ObjectEnumeratorSettings())
             from undone in Calls.Accepted(doc.Undo)
             select (records, placed, doc.Objects.ObjectCount(new ObjectEnumeratorSettings()))).Bracket()));

        Assert.Equal((1, 2, 0), (records, placed, left));
    }

    [Fact]
    public Task CancellationRollsBackTheOwnedUndoRecord()
        => RhinoHost.RunAsync(RhinoHost.Headless(static doc =>
            (from source in use(static environment => CancellationTokenSource.CreateLinkedTokenSource(environment.Token))
             from scope in use(() => EnvIO.New(token: source.Token))
             from failure in IO.liftAsync(() => Session.StartAsync(Commits.Record(doc, "Canceled",
                 Layers.Table.Put(doc, "A", []) >> RhinoHost.CancelBeforeResume(source),
                 new Redraw.Silent()).Scoped(Some(scope))))
             from checkedState in IO.lift(() => {
                 Assert.True(failure.RequireFailure().Single<Error>().Is(Errors.Cancelled));
                 Assert.Null(doc.Layers.FindName("A"));
                 Assert.Equal(0u, doc.CurrentUndoRecordSerialNumber);
                 Assert.Empty(doc.GetUndoRecords());
                 Assert.Empty(doc.GetRedoRecords());
             })
             select unit).Bracket()));

    [Theory]
    [InlineData(true)]
    [InlineData(false)]
    public async Task AFailedDrawRestoresTheCallersRedrawPolicy(bool enabled) {
        Error refusal = Error.New("No contour");
        (Fin<Unit> result, bool after) = await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
            from setup in IO.lift(() => doc.Views.EnableRedraw(enabled, redrawDocument: false, redrawLayers: false))
            from result in Commits.Drawn(doc, new Redraw.Suppressed(Deferred: false, RepaintLayers: false),
                IO.lift(() => Assert.False(doc.Views.RedrawEnabled)) >> IO.fail<Unit>(refusal)).Try().Run().As()
            select (result, doc.Views.RedrawEnabled)));

        Assert.Same(refusal, result.RequireFailure());
        Assert.Equal(enabled, after);
    }
}
