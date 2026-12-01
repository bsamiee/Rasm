using System.Drawing;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.Runtime;
using Rhino.Runtime.InteropWrappers;
using Xunit;

namespace Rasm.Rhino.Tests;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class NativeMethodsTests {

    // --- [CALLS]

    private static Task<T> CallAsync<T>(Func<T> call) => RhinoHost.RunAsync(IO.lift(call).OnUiThread());

    private static unsafe RasmRhinoStatus Opened(ulong face, Guid product, out nint session) {
        RasmRhinoSession* opened = null;
        RasmRhinoStatus status = NativeMethods.rasm_rhino_open(face, product, &opened);
        session = (nint)opened;
        return status;
    }

    private static Task<T> WithSessionAsync<T>(Func<nint, T> body) => CallAsync(() => {
        RasmRhinoStatus status = Opened(NativeMethods.FaceDigest, Guid.NewGuid(), out nint session);
        try {
            return status is RasmRhinoStatus.Done ? body(session) : throw new InvalidOperationException($"{status} opening a session");
        } finally {
            Closed(session);
        }
    });

    private static unsafe void Closed(nint session) {
        if (session is not 0)
            NativeMethods.rasm_rhino_close((RasmRhinoSession*)session);
    }

    private static unsafe RasmRhinoHandle Added(nint session) {
        RasmRhinoCacheHandle cache = default;
        RasmRhinoStatus status = NativeMethods.rasm_rhino_display_cache_handle_add((RasmRhinoSession*)session, &cache);
        return status is RasmRhinoStatus.Done ? cache.handle : throw new InvalidOperationException($"{status} adding a cache handle");
    }

    private static unsafe RasmRhinoStatus Reset(nint session, RasmRhinoHandle handle) => NativeMethods.rasm_rhino_display_cache_handle_reset((RasmRhinoSession*)session, new() { handle = handle });

    private static unsafe RasmRhinoStatus Removed(nint session, RasmRhinoHandle handle) => NativeMethods.rasm_rhino_display_cache_handle_remove((RasmRhinoSession*)session, new() { handle = handle });

    private static unsafe (RasmRhinoStatus Status, Guid Layer) DimensionLayer(uint document) {
        Guid layer = Guid.Empty;
        RasmRhinoStatus status = NativeMethods.rasm_rhino_document_dimension_layer_read(document, &layer);
        return (status, layer);
    }

    private static unsafe RasmRhinoStatus SetDimensionLayer(uint document, Guid? layer) {
        Guid id = layer.GetValueOrDefault();
        return NativeMethods.rasm_rhino_document_dimension_layer_set(document, layer.HasValue ? &id : null);
    }

    private static unsafe (RasmRhinoStatus Status, Guid Material) DisplayMaterial(uint document, Guid id, Guid viewport) {
        using SimpleArrayGuid viewports = new();
        using SimpleArrayGuid materials = new();
        RasmRhinoStatus status = NativeMethods.rasm_rhino_document_display_materials_read(
            new() { document = document, id = id }, (void*)viewports.NonConstPointer(), (void*)materials.NonConstPointer());
        return (status, viewports.ToArray().Zip(materials.ToArray()).FirstOrDefault(row => row.First == viewport).Second);
    }

    private static RasmRhinoStatus RemoveDisplayMaterial(uint document, Guid id, Guid viewport) => NativeMethods.rasm_rhino_document_display_material_remove(new() { document = document, id = id }, viewport);

    private static unsafe (RasmRhinoStatus Status, GeometryBase? Made) Adopted(Func<nint, RasmRhinoStatus> make) {
        void* made = null;
        RasmRhinoStatus status = make((nint)(&made));
        return (status, made is null ? null : Interop.CreateFromNativePointer((nint)made));
    }

    // --- [STATUS]

    public static TheoryData<uint, RhinoReason> Refusals => new() {
        { 1, RhinoReason.Declined },
        { 2, RhinoReason.Missing },
        { 3, RhinoReason.Invalid },
        { 4, RhinoReason.Outside },
        { 5, RhinoReason.Mismatched },
        { 6, RhinoReason.Unsupported },
    };

    [Theory]
    [MemberData(nameof(Refusals))]
    public void RefusingStatusBecomesTheReasonOfTheSameNameWithItsSubject(uint status, RhinoReason reason) =>
        Assert.Equal((reason, (object?)"subject"), ((RasmRhinoStatus)status).ToFin("subject", "value").Match(
            Succ: static _ => throw new InvalidOperationException("a refusing status gave a value"),
            Fail: static error => Assert.IsType<Fault<RhinoReason>>(error) switch { var fault => (fault.Reason, fault.Subject) }));

    [Fact]
    public void DoneStatusGivesItsValue() => Assert.Equal(Some("value"), RasmRhinoStatus.Done.ToFin("subject", "value").ToOption());

    // --- [SESSIONS]

    [Fact]
    public async Task OpenOverTheBoundFaceAnswersDoneWithASessionAndCloseReleasesIt() {
        (RasmRhinoStatus status, bool open) = await CallAsync(static () => {
            RasmRhinoStatus status = Opened(NativeMethods.FaceDigest, Guid.NewGuid(), out nint session);
            Closed(session);
            return (status, session is not 0);
        });
        Assert.Equal((RasmRhinoStatus.Done, true), (status, open));
    }

    [Theory]
    [InlineData(NativeMethods.FaceDigest ^ 1UL)]
    [InlineData(0UL)]
    public async Task OpenOverAnotherFaceAnswersUnsupportedAndNoSession(ulong face) {
        (RasmRhinoStatus status, bool open) = await CallAsync(() => (Opened(face, Guid.NewGuid(), out nint session), session != 0));
        Assert.Equal((RasmRhinoStatus.Unsupported, false), (status, open));
    }

    [Fact]
    public async Task OpenWithoutAProductAnswersInvalidAndNoSession() {
        (RasmRhinoStatus status, bool open) = await CallAsync(static () => (Opened(NativeMethods.FaceDigest, Guid.Empty, out nint session), session != 0));
        Assert.Equal((RasmRhinoStatus.Invalid, false), (status, open));
    }

    [Fact]
    public async Task SessionsOfOneProductOpenOneAfterAnother() {
        Guid product = Guid.NewGuid();
        (RasmRhinoStatus First, RasmRhinoStatus Second) statuses = await CallAsync(() => {
            RasmRhinoStatus first = Opened(NativeMethods.FaceDigest, product, out nint opened);
            Closed(opened);
            RasmRhinoStatus second = Opened(NativeMethods.FaceDigest, product, out nint reopened);
            Closed(reopened);
            return (first, second);
        });
        Assert.Equal((RasmRhinoStatus.Done, RasmRhinoStatus.Done), statuses);
    }

    // --- [HANDLES]

    [Fact]
    public async Task AddedHandleResolvesUntilItIsRemovedAndAnswersMissingAfterwards() {
        (uint generation, RasmRhinoStatus reset, RasmRhinoStatus removed, RasmRhinoStatus staleReset, RasmRhinoStatus staleRemoved) = await WithSessionAsync(static session => {
            RasmRhinoHandle handle = Added(session);
            return (handle.generation, Reset(session, handle), Removed(session, handle), Reset(session, handle), Removed(session, handle));
        });
        Assert.True(generation >= 1, $"generation {generation}");
        Assert.Equal((RasmRhinoStatus.Done, RasmRhinoStatus.Done), (reset, removed));
        Assert.Equal((RasmRhinoStatus.Missing, RasmRhinoStatus.Missing), (staleReset, staleRemoved));
    }

    [Fact]
    public async Task SlotReusedAfterARemovalTakesANewGenerationAndTheRemovedHandleStaysMissing() {
        ((uint Index, uint Generation) first, (uint Index, uint Generation) second, RasmRhinoStatus removed, RasmRhinoStatus stale, RasmRhinoStatus live) = await WithSessionAsync(static session => {
            RasmRhinoHandle first = Added(session);
            RasmRhinoStatus removed = Removed(session, first);
            RasmRhinoHandle second = Added(session);
            return ((first.index, first.generation), (second.index, second.generation), removed, Reset(session, first), Reset(session, second));
        });
        Assert.Equal(first.Index, second.Index);
        Assert.True(second.Generation > first.Generation, $"generation {first.Generation} then {second.Generation}");
        Assert.Equal((RasmRhinoStatus.Done, RasmRhinoStatus.Missing, RasmRhinoStatus.Done), (removed, stale, live));
    }

    [Theory]
    [InlineData(1u, 0u)]
    [InlineData(1u, 7u)]
    [InlineData(4096u, 1u)]
    public async Task HandlesNoAddIssuedAnswerMissing(uint offset, uint generation) {
        (RasmRhinoStatus reset, RasmRhinoStatus removed) = await WithSessionAsync(session => {
            RasmRhinoHandle added = Added(session);
            RasmRhinoHandle forged = new() { index = added.index + (offset - 1), generation = generation == 0 ? 0u : added.generation + generation };
            return (Reset(session, forged), Removed(session, forged));
        });
        Assert.Equal((RasmRhinoStatus.Missing, RasmRhinoStatus.Missing), (reset, removed));
    }

    [Fact]
    public async Task HandlesOfOneSessionMissInAnotherThatHoldsNone() {
        Guid product = Guid.NewGuid();
        RasmRhinoStatus status = await WithSessionAsync(own => {
            RasmRhinoHandle handle = Added(own);
            RasmRhinoStatus opened = Opened(NativeMethods.FaceDigest, product, out nint foreign);
            RasmRhinoStatus read = opened is RasmRhinoStatus.Done ? Reset(foreign, handle) : opened;
            Closed(foreign);
            return read;
        });
        Assert.Equal(RasmRhinoStatus.Missing, status);
    }

    // --- [DOCUMENTS]

    [Fact]
    public async Task DocumentZeroAnswersMissingToEveryDocumentEntry() {
        Guid viewport = Guid.NewGuid();
        (RasmRhinoStatus read, RasmRhinoStatus set, RasmRhinoStatus clear, RasmRhinoStatus material, RasmRhinoStatus remove) = await CallAsync(() => (
            DimensionLayer(0).Status, SetDimensionLayer(0, Guid.NewGuid()), SetDimensionLayer(0, layer: null),
            DisplayMaterial(0, Guid.NewGuid(), viewport).Status, RemoveDisplayMaterial(0, Guid.NewGuid(), viewport)));
        Assert.Equal(
            (RasmRhinoStatus.Missing, RasmRhinoStatus.Missing, RasmRhinoStatus.Missing, RasmRhinoStatus.Missing, RasmRhinoStatus.Missing),
            (read, set, clear, material, remove));
    }

    [Fact]
    public async Task DimensionLayerReadsTheLayerItWasSetToAndAnswersDeclinedUntilAndAfterClearing() {
        ((RasmRhinoStatus Status, Guid Layer) fresh, RasmRhinoStatus set, (RasmRhinoStatus Status, Guid Layer) read, Guid id, RasmRhinoStatus cleared, (RasmRhinoStatus Status, Guid Layer) after) = await RhinoHost.RunAsync(
            RhinoHost.Headless(static doc => IO.lift(() => {
                Guid id = doc.Layers[doc.Layers.Add("Dimensions", Color.Black)].Id;
                (RasmRhinoStatus Status, Guid Layer) fresh = DimensionLayer(doc.RuntimeSerialNumber);
                RasmRhinoStatus set = SetDimensionLayer(doc.RuntimeSerialNumber, id);
                (RasmRhinoStatus Status, Guid Layer) read = DimensionLayer(doc.RuntimeSerialNumber);
                RasmRhinoStatus cleared = SetDimensionLayer(doc.RuntimeSerialNumber, layer: null);
                return (fresh, set, read, id, cleared, DimensionLayer(doc.RuntimeSerialNumber));
            })));
        Assert.Equal(RasmRhinoStatus.Declined, fresh.Status);
        Assert.Equal((RasmRhinoStatus.Done, RasmRhinoStatus.Done, id), (set, read.Status, read.Layer));
        Assert.Equal((RasmRhinoStatus.Done, RasmRhinoStatus.Declined), (cleared, after.Status));
    }

    [Fact]
    public async Task DimensionLayerRefusesAnUnknownOrDeletedLayerAsMissingAndKeepsTheSetting() {
        (RasmRhinoStatus unknown, RasmRhinoStatus deleted, (RasmRhinoStatus Status, Guid Layer) kept, Guid first) = await RhinoHost.RunAsync(
            RhinoHost.Headless(static doc => IO.lift(() => {
                Guid first = doc.Layers[doc.Layers.Add("Dimensions", Color.Black)].Id;
                Guid second = doc.Layers[doc.Layers.Add("Removed", Color.Black)].Id;
                _ = SetDimensionLayer(doc.RuntimeSerialNumber, first);
                _ = doc.Layers.Delete(second, quiet: true);
                return (SetDimensionLayer(doc.RuntimeSerialNumber, Guid.NewGuid()), SetDimensionLayer(doc.RuntimeSerialNumber, second), DimensionLayer(doc.RuntimeSerialNumber), first);
            })));
        Assert.Equal((RasmRhinoStatus.Missing, RasmRhinoStatus.Missing), (unknown, deleted));
        Assert.Equal((RasmRhinoStatus.Done, first), kept);
    }

    [Fact]
    public async Task DisplayMaterialOfAnObjectFollowsItsDisplayModeOverrideAndRemovalClearsIt() {
        Guid viewport = Guid.NewGuid();
        ((RasmRhinoStatus, Guid) before, (RasmRhinoStatus, Guid) read, RasmRhinoStatus removed, (RasmRhinoStatus, Guid) after, bool overridden) = await RhinoHost.RunAsync(
            RhinoHost.Headless(doc => IO.lift(() => {
                ObjectAttributes attributes = new();
                Guid id = doc.Objects.AddPoint(Point3d.Origin, attributes);
                (RasmRhinoStatus Status, Guid Material) before = DisplayMaterial(doc.RuntimeSerialNumber, id, viewport);
                _ = attributes.SetDisplayModeOverride(DisplayModeDescription.GetDisplayMode(DisplayModeDescription.WireframeId), viewport);
                _ = doc.Objects.ModifyAttributes(id, attributes, quiet: true);
                (RasmRhinoStatus Status, Guid Material) read = DisplayMaterial(doc.RuntimeSerialNumber, id, viewport);
                RasmRhinoStatus removed = RemoveDisplayMaterial(doc.RuntimeSerialNumber, id, viewport);
                (RasmRhinoStatus Status, Guid Material) after = DisplayMaterial(doc.RuntimeSerialNumber, id, viewport);
                return (before, read, removed, after, doc.Objects.FindId(id).Attributes.HasDisplayModeOverride(viewport));
            })));
        Assert.Equal(((RasmRhinoStatus.Done, Guid.Empty), (RasmRhinoStatus.Done, DisplayModeDescription.WireframeId), RasmRhinoStatus.Done), (before, read, removed));
        Assert.Equal(((RasmRhinoStatus.Done, Guid.Empty), false), (after, overridden));
    }

    [Fact]
    public async Task DisplayMaterialRemovalOfAnObjectWithoutOneChangesNothing() {
        Guid viewport = Guid.NewGuid();
        (RasmRhinoStatus removed, (RasmRhinoStatus, Guid) hidden, bool hides) = await RhinoHost.RunAsync(
            RhinoHost.Headless(doc => IO.lift(() => {
                ObjectAttributes attributes = new();
                _ = attributes.AddHideInDetailOverride(viewport);
                Guid id = doc.Objects.AddPoint(Point3d.Origin, attributes);
                (RasmRhinoStatus, Guid) hidden = DisplayMaterial(doc.RuntimeSerialNumber, id, viewport);
                RasmRhinoStatus removed = RemoveDisplayMaterial(doc.RuntimeSerialNumber, id, viewport);
                return (removed, hidden, doc.Objects.FindId(id).Attributes.HasHideInDetailOverrideSet(viewport));
            })));
        Assert.Equal(((RasmRhinoStatus.Done, Guid.Empty), RasmRhinoStatus.Done, true), (hidden, removed, hides));
    }

    [Fact]
    public async Task ObjectNamedByAnUnknownIdAnswersMissing() {
        (RasmRhinoStatus read, RasmRhinoStatus removed) = await RhinoHost.RunAsync(
            RhinoHost.Headless(static doc => IO.lift(() => {
                _ = doc.Objects.AddPoint(Point3d.Origin);
                return (DisplayMaterial(doc.RuntimeSerialNumber, Guid.NewGuid(), Guid.NewGuid()).Status, RemoveDisplayMaterial(doc.RuntimeSerialNumber, Guid.NewGuid(), Guid.NewGuid()));
            })));
        Assert.Equal((RasmRhinoStatus.Missing, RasmRhinoStatus.Missing), (read, removed));
    }

    // --- [RENDERING]

    [Theory]
    [InlineData("00000000-0000-0000-0000-000000000000")]
    [InlineData("8f1c2a5e-7a70-4c3c-9b5f-0d1e2a3b4c5d")]
    public async Task RenderSessionNotRunningAnswersMissing(string session) {
        RasmRhinoStatus status = await CallAsync(() => RenderSessionDocument(new Guid(session)));
        Assert.Equal(RasmRhinoStatus.Missing, status);
    }

    private static unsafe RasmRhinoStatus RenderSessionDocument(Guid session) {
        uint document = 0;
        return NativeMethods.rasm_rhino_render_session_document_read(session, &document);
    }

    // --- [MODELING]

    private static readonly RasmRhinoRadiusSplineData[] Entries = [new() { t = 0, distance = 1.5 }, new() { t = 0.5, distance = 2.5 }, new() { t = 2, distance = 1.75 }];

    private static unsafe (RasmRhinoStatus Status, GeometryBase? Made) Spline(RasmRhinoRadiusSplineData[] entries, bool counted, RasmRhinoCurveForm form) =>
        Adopted(spline => {
            fixed (RasmRhinoRadiusSplineData* held = entries)
                return NativeMethods.rasm_rhino_modeling_radius_spline_make(new Interval(0, 2), held, counted ? (nuint)entries.Length : 3, form, (void**)spline);
        });

    [Fact]
    public async Task RadiusSplineOfIncreasingParametersIsAValidNurbsCurveOverItsDomain() {
        (RasmRhinoStatus status, bool valid, Interval domain) = await CallAsync(static () => {
            (RasmRhinoStatus status, GeometryBase? made) = Spline(Entries, counted: true, RasmRhinoCurveForm.Open);
            return (status, made?.IsValid is true, made is NurbsCurve curve ? curve.Domain : Interval.Unset);
        });
        Assert.Equal((RasmRhinoStatus.Done, true, new Interval(0, 2)), (status, valid, domain));
    }

    [Theory]
    [InlineData(new[] { 0.0, 0.5, 2.0 }, new[] { double.NaN, 2.0, 1.0 }, 0u)]
    [InlineData(new[] { 0.0, 0.0, 2.0 }, new[] { 1.5, 2.5, 1.75 }, 0u)]
    [InlineData(new[] { 0.0, 2.0, 1.0 }, new[] { 1.5, 2.5, 1.75 }, 0u)]
    [InlineData(new[] { 0.0, 0.5, 2.0 }, new[] { 1.5, 2.5, 1.75 }, 9u)]
    public async Task RadiusSplineRefusesDataOutsideItsContractAsInvalid(double[] parameters, double[] distances, uint form) {
        RasmRhinoStatus status = await CallAsync(() => Spline([.. parameters.Zip(distances, static (t, distance) => new RasmRhinoRadiusSplineData { t = t, distance = distance })], counted: true, (RasmRhinoCurveForm)form).Status);
        Assert.Equal(RasmRhinoStatus.Invalid, status);
    }

    [Fact]
    public async Task RadiusSplineOfNoEntryAnswersOutside() {
        RasmRhinoStatus status = await CallAsync(static () => Spline([], counted: true, RasmRhinoCurveForm.Open).Status);
        Assert.Equal(RasmRhinoStatus.Outside, status);
    }

    [Fact]
    public async Task RadiusSplineRefusesANullArrayWithACountAsInvalid() {
        RasmRhinoStatus status = await CallAsync(static () => Spline([], counted: false, RasmRhinoCurveForm.Open).Status);
        Assert.Equal(RasmRhinoStatus.Invalid, status);
    }

    private static unsafe (RasmRhinoStatus Status, GeometryBase? Made) Straightened(GeometryBase source, double tolerance) =>
        Adopted(straightened => NativeMethods.rasm_rhino_modeling_surface_straighten((void*)Interop.NativeGeometryConstPointer(source), tolerance, (void**)straightened));

    private static RasmRhinoStatus StraightenedPlane(double tolerance) {
        using PlaneSurface surface = new(Plane.WorldXY, new Interval(0, 4), new Interval(0, 3));
        return Straightened(surface, tolerance).Status;
    }

    [Theory]
    [InlineData(0.0)]
    [InlineData(-0.5)]
    public async Task SurfaceStraightenAnswersOutsideForAToleranceThatIsNotPositive(double tolerance) {
        RasmRhinoStatus status = await CallAsync(() => StraightenedPlane(tolerance));
        Assert.Equal(RasmRhinoStatus.Outside, status);
    }

    [Theory]
    [InlineData(double.NaN)]
    [InlineData(double.PositiveInfinity)]
    public async Task SurfaceStraightenAnswersInvalidForAToleranceThatIsNotFinite(double tolerance) {
        RasmRhinoStatus status = await CallAsync(() => StraightenedPlane(tolerance));
        Assert.Equal(RasmRhinoStatus.Invalid, status);
    }

    [Fact]
    public async Task SurfaceStraightenOfAPlaneSurfaceIsAValidSurfaceOverTheSameDomains() {
        (RasmRhinoStatus status, bool valid, Interval u, Interval v) = await CallAsync(static () => {
            using PlaneSurface surface = new(Plane.WorldXY, new Interval(0, 4), new Interval(0, 3));
            (RasmRhinoStatus status, GeometryBase? made) = Straightened(surface, tolerance: 0.001);
            using Surface? straightened = made as Surface;
            return (status, straightened?.IsValid is true, straightened?.Domain(0) ?? Interval.Unset, straightened?.Domain(1) ?? Interval.Unset);
        });
        Assert.Equal((RasmRhinoStatus.Done, true, new Interval(0, 4), new Interval(0, 3)), (status, valid, u, v));
    }

    [Fact]
    public async Task SurfaceStraightenRefusesGeometryThatIsNoSurfaceAsMismatched() {
        RasmRhinoStatus status = await CallAsync(static () => {
            using LineCurve line = new(Point3d.Origin, new Point3d(1, 0, 0));
            return Straightened(line, tolerance: 0.001).Status;
        });
        Assert.Equal(RasmRhinoStatus.Mismatched, status);
    }
}
