using System.ComponentModel;
using System.Drawing;
using System.Numerics.Tensors;
using CommunityToolkit.HighPerformance;
using Rasm.Materials.Designs;
using Rasm.Materials.Maps;

namespace Rasm.Materials.Forming;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("Least differences that count as visible. Each one left out is the usual one, which a person just sees")]
public sealed record VisibleStep {
    [Description("Distance in Oklab, of the body or of any layer by its share")]
    public Option<double> Color { get; init; }

    [Description("Change of a perceptual roughness or of its direction")]
    public Option<double> Gloss { get; init; }

    [Description("Turn of the outermost surface")]
    public Option<UnitsNet.Angle> Slope { get; init; }

    [Description("Change of the share that matter covers, or of a layer's depth as a share of it")]
    public Option<double> Coverage { get; init; }

    internal material_threshold Parameters(double times) => new() {
        color = (float)Color.IfNone(0d),
        gloss = (float)Gloss.IfNone(0d),
        slope = (float)Slope.Map(static angle => double.Tan(angle.Radians)).IfNone(0d),
        share = (float)Coverage.IfNone(0d),
        gain = (float)times,
    };
}

[Description("Where a surface changes. The texture has one lane of half floats, the size of the change in steps a person just sees, so 1 and above is visible")]
public sealed record MaterialInfluence(SurfaceTexture Steps, MapPlacement Placement,
    [property: Description("Greatest change, in the same steps")] double Greatest,
    [property: Description("Share of the surface that changes visibly")] double Share,
    [property: Description("Texels that hold every visible change. None where nothing changes, as with the grain of a sand whose share is 0")] Option<Rectangle> Bounds) : IDisposable {
    private const double Part = 1d / 20d;

    public bool IsEmpty => Bounds.IsNone;

    public void Dispose() => Steps.Dispose();

    [Description("The steps row by row from the top, for a picture laid over the surface")]
    public ReadOnlyMemory2D<float> Values() {
        Span2D<Half> steps = Steps.Texels<Half>();
        float[] values = GC.AllocateUninitializedArray<float>(steps.Width * steps.Height);
        for (int row = 0; row < steps.Height; row++)
            TensorPrimitives.ConvertToSingle(steps.GetRowSpan(row), values.AsSpan(row * steps.Width, steps.Width));
        return new(values, steps.Height, steps.Width);
    }

    internal Option<MaterialInfluence> Retain() => Steps.Retain().Map(steps => this with { Steps = steps });

    // --- [FINDING]

    [Description("Where another design changes the surface a raster forms. The raster stays as it is. Times multiplies each change, for a control that was moved by a part of its range")]
    public static IO<MaterialInfluence> Between(MaterialRaster raster, MaterialDesign other, VisibleStep? least = null, double times = 1d)
        => raster.Compared(other, (least ?? new()).Parameters(times)).Map(held => new MaterialInfluence(held.Steps, raster.Placement,
            held.Found.greatest, held.Found.covered > 0u ? (double)held.Found.marked / held.Found.covered : 0d,
            held.Found.marked > 0u ? Some(Rectangle.FromLTRB((int)held.Found.low.x, (int)held.Found.low.y, (int)held.Found.high.x, (int)held.Found.high.y)) : None));

    [Description("Where a control acts, found by moving it a part of its usual range. The place is that of the control, as wall.kiln.heat")]
    public static IO<MaterialInfluence> Of(MaterialRaster raster, string place, VisibleStep? least = null, double part = Part)
        => IO.lift(() => raster.Design.Moved(place, part)).Bind(moved => Between(raster, moved.Design, least, moved.Times));
}

[Description("""
    Says where controls act while a pointer moves over them. It waits until the pointer rests, the newest control wins, and each answer is kept until the design changes.
    A raster of its own, about 512 texels wide, answers soon and leaves the one on screen free
    """)]
public sealed class InfluenceProbe(MaterialRaster raster, VisibleStep? least = null) : IDisposable {
    private static readonly NodaTime.Duration s_rest = NodaTime.Duration.FromMilliseconds(200);

    private readonly Ref<HashMap<string, MaterialInfluence>> _kept = Ref(HashMap<string, MaterialInfluence>());
    private CancellationTokenSource _visit = new();

    [Description("None where another control was asked for before this one was answered. An answer that is kept comes at once. The caller disposes it")]
    public IO<Option<MaterialInfluence>> Rest(MaterialDesign design, string place, NodaTime.Duration? after = null)
        => from caller in IO.env
           from visit in IO.lift(Begun)
           from answer in IO.liftVAsync(async () => {
               using CancellationTokenSource either = CancellationTokenSource.CreateLinkedTokenSource(caller.Token, visit);
               using EnvIO scope = EnvIO.New(token: either.Token, syncContext: caller.SyncContext);
               return Some(await Found(design, place, after ?? s_rest).RunAsync(scope).ConfigureAwait(false));
           }).Catch(_ => visit.IsCancellationRequested && !caller.Token.IsCancellationRequested, static _ => IO.pure(Option<MaterialInfluence>.None))
           select answer;

    [Description("Ends the running search, as when the pointer leaves the controls")]
    public void Leave() => ignore(Begun());

    public void Dispose() {
        _visit.Cancel();
        _visit.Dispose();
        _ = Emptied();
    }

    private CancellationToken Begun() {
        CancellationTokenSource next = new();
        CancellationToken token = next.Token;
        Interlocked.Exchange(ref _visit, next).Cancel();
        return token;
    }

    private Unit Emptied()
        => atomic(() => (Held: _kept.Value, Next: _kept.Swap(static _ => HashMap<string, MaterialInfluence>())).Held)
            .Values.Iter(static influence => influence.Dispose());

    private IO<MaterialInfluence> Found(MaterialDesign design, string place, NodaTime.Duration after)
        => IO.lift(() => raster.Design == design ? atomic(() => _kept.Value.Find(place)).Bind(static held => held.Retain()) : None).Bind(kept => kept.Match(
            Some: IO.pure,
            None: () => from rested in IO.yieldFor(after.ToTimeSpan())
                        from edited in raster.Design == design ? unitIO : raster.Edit(design).Bind(_ => IO.lift(Emptied))
                        from influence in Searched(place)
                        select influence));

    private IO<MaterialInfluence> Searched(string place)
        => (from influence in use(MaterialInfluence.Of(raster, place, least))
            from kept in IO.lift(() => influence.Retain().Iter(held =>
                ignore(atomic(() => (Prior: _kept.Value.Find(place), Next: _kept.Swap(rows => rows.AddOrUpdate(place, held))).Prior).Iter(static prior => prior.Dispose()))))
            select influence).BracketFail();
}
