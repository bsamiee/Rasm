using System.ComponentModel;
using Rasm.Materials.Designs;

namespace Rasm.Materials.Forming;

// --- [TYPES] ---------------------------------------------------------------------------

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
