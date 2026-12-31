using System.Collections.Concurrent;
using BitFaster.Caching;
using BitFaster.Caching.Lru;
using Rasm.Editing;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Controls.Images;
using Rasm.Skia.Input;
using Rasm.Skia.Layout;
using Rasm.Skia.Media;
using Rasm.Skia.Panels;
using Rasm.Skia.Rendering;
using Rasm.Skia.Styling;
using SkiaSharp;

namespace Rasm.Skia.Sessions;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed class LivePictures(LivePicturePolicy policy) {
    internal sealed record Job(long Token, (object Identity, SKSizeI Pixels) Key, EnvIO Scope);

    internal sealed record Well(ItemPicture.Live Picture, SKSizeI Pixels, SKRect Frame, SKRect Clip) {
        internal Option<((object Identity, SKSizeI Pixels) Key, Fin<Lifetime<ImageSource>> Result, bool Finished)> Shown { get; init; }

        internal (object Identity, SKSizeI Pixels) Key => (Picture.Identity, Pixels);
        internal bool Current => Shown.Exists(shown => shown.Finished && shown.Key.Equals(Key));
        internal bool Needed(float margin) => !Current && Frame.IntersectsWith(SKRect.Inflate(Clip, margin, margin));
    }

    internal sealed record State {
        internal HashMap<Seq<Key>, Well> Wells { get; init; }
        internal HashMap<(object Identity, SKSizeI Pixels), Job> Jobs { get; init; }
        internal Seq<Lifetime<ImageSource>> Retiring { get; init; }
        internal int Starts { get; init; }
        internal bool Slow { get; init; }
        internal Option<NodaTime.Duration> LastFrame { get; init; }

        internal HashMap<Seq<Key>, Fin<ImageSource>> Displayed => toHashMap(toSeq(Wells.AsIterable()).Choose(entry =>
            entry.Value.Shown.Map(shown => (entry.Key, shown.Result.Map(static lease => lease.Value)))));

        internal Seq<Lifetime<ImageSource>> Leases
            => toSeq(Wells.Values).Choose(static well => well.Shown.Bind(static shown => shown.Result.ToOption())).Distinct();

        internal State Presented(bool dragging, NodaTime.Duration at, NodaTime.Duration interval) => this with {
            Starts = 0,
            Slow = dragging && LastFrame.Exists(prior => at - prior > interval),
            LastFrame = dragging ? Some(at) : None,
        };
    }

    internal sealed record Plan(
        State Next,
        Seq<EnvIO> Cancelled,
        Seq<Lifetime<ImageSource>> Released,
        Seq<(Well Well, Job Job)> Started,
        bool Waits);

    private readonly IScopedCache<(object Identity, SKSizeI Pixels), ImageSource> _cache =
        new ConcurrentLruBuilder<(object Identity, SKSizeI Pixels), ImageSource>()
            .WithCapacity(policy.CacheCapacity).AsScopedCache().WithAtomicGetOrAdd().Build();

    private readonly ConcurrentDictionary<long, EnvIO> _unsettled = new();
    private long _nextToken;

    // --- [PLANNING]

    internal State Reconciled(State state, Mount mount, bool switched) {
        HashMap<Seq<Key>, Well> wells = toHashMap(mount.Laid.Pictured(policy).Map(at => {
            Well well = new(at.Picture, at.Size, at.Frame, at.Clip) {
                Shown = switched ? None : state.Wells.Find(at.Path).Bind(static prior => prior.Shown),
            };
            return (at.Path, well.Current || !_cache.ScopedTryGet(well.Key, out Lifetime<ImageSource>? lease)
                ? well : well with { Shown = Some((well.Key, Fin.Succ(lease), true)) });
        }));
        float margin = mount.Theme.Points(policy.PrefetchMargin);
        HashSet<(object Identity, SKSizeI Pixels)> wanted = mount.Stage.Phase == StagePhase.Hidden ? []
            : toHashSet(wells.Values.ToSeq().Filter(well => well.Needed(margin)).Map(static well => well.Key));
        return state with { Wells = wells, Jobs = state.Jobs.Filter((key, _) => wanted.Contains(key)) };
    }

    internal Plan Planned(State prior, State incoming, State next, Mount mount,
        bool dragging, bool sameDrag, Option<Key> field) {
        int starts = dragging && sameDrag ? next.Starts : 0;
        bool slow = dragging && sameDrag && next.Slow;
        int activeWorkers = int.Max(_unsettled.Count, next.Jobs.Count);
        int room = mount.Stage.Phase != StagePhase.Hidden && !mount.Laid.Panes.IsEmpty ? int.Max(0, policy.Concurrency - activeWorkers) : 0;
        int budget = dragging ? int.Min(room, int.Max(0, policy.DragBudget - starts)) : room;
        Seq<Well> pending = room is 0 ? [] : Pending(next, mount, dragging, slow, field)
            .Take(budget == int.MaxValue ? budget : budget + 1).Strict();
        Seq<(Well Well, Job Job)> started = pending.Take(budget)
            .Map(well => (well, new Job(Interlocked.Increment(ref _nextToken), well.Key, EnvIO.New(token: CancellationToken.None)))).Strict();
        Seq<Lifetime<ImageSource>> retired = toSeq((prior.Retiring + prior.Leases + incoming.Leases).Except(next.Leases)).Strict();
        HashSet<ImageSource> drawn = retired.IsEmpty ? [] : toHashSet(mount.Panes.Bind(static pane => pane.Painting.Roots)
            .Bind(static root => root.Preorder).Choose(static layout => layout.View.Case<View.Image>().Map(static image => image.Source)));
        (Seq<Lifetime<ImageSource>> retain, Seq<Lifetime<ImageSource>> release) = retired.Partition(lease => drawn.Contains(lease.Value));
        HashSet<long> keptTokens = toHashSet(next.Jobs.Values.ToSeq().Map(static job => job.Token));
        Seq<EnvIO> cancelled = toSeq((prior.Jobs.Values.ToSeq() + incoming.Jobs.Values.ToSeq())
            .Filter(job => !keptTokens.Contains(job.Token))
            .DistinctBy(static job => job.Token)
            .Select(static job => job.Scope)).Strict();
        return new Plan(
            next with {
                Jobs = next.Jobs.AddOrUpdateRange(started.Map(static job => (job.Well.Key, job.Job))),
                Retiring = retain,
                Starts = starts + started.Count,
                Slow = slow,
                LastFrame = dragging ? next.LastFrame : None,
            },
            cancelled,
            release,
            started,
            dragging && pending.Count > budget && policy.DragBudget > 0);
    }

    internal Seq<IO<Unit>> Enact(Plan plan, Func<Well, Job, IO<Unit>> start)
        => plan.Cancelled.Map(static scope => IO.lift(() => CancelSafe(scope)))
            + plan.Released.Map(static lease => IO.lift(lease.Dispose))
            + plan.Started.Map(entry => IO.lift(() => _unsettled[entry.Job.Token] = entry.Job.Scope).Bind(_ => start(entry.Well, entry.Job)));

    private Seq<Well> Pending(State state, Mount mount, bool dragging, bool slow, Option<Key> field) {
        HitMap map = mount.Laid.Map;
        float margin = mount.Theme.Points(policy.PrefetchMargin);
        Option<SKPoint> pointer = mount.Pointers.Pointer.Bind(at => Pointers.Staged(map, at.Pane, at.At));
        Option<Seq<Key>> capture = mount.Pointers.Capture.Map(static held => held.Owner);
        Option<Seq<Key>> segments = field.Map(static key => new Key.Path([key]).Segments);
        return toSeq(state.Wells.AsIterable()
            .Where(entry => entry.Value.Needed(margin) && !state.Jobs.ContainsKey(entry.Value.Key) && Allowed(entry.Key))
            .Select(entry => (Well: entry.Value, Rank: Rank(entry.Key, entry.Value),
                Distance: pointer.Map(at => SKPoint.Distance(at, new SKPoint(entry.Value.Frame.MidX, entry.Value.Frame.MidY))).IfNone(0f)))
            .OrderBy(static job => job.Rank).ThenBy(static job => job.Distance)
            .ThenBy(static job => job.Well.Frame.Top).ThenBy(static job => job.Well.Frame.Left)
            .Select(static job => job.Well).DistinctBy(static well => well.Key));

        bool Allowed(Seq<Key> path)
            => !dragging || !path.Inits.Rev().Choose(map.Node)
                .Filter(static node => node.View.Style.Role.Exists(static role => role.Is(StyleRole.Field)) || node.View.Accessibility.Role == Some(AccessibilityRole.Slider))
                .Exists(node => slow || capture.Exists(owner => owner.StartsWith(node.Path) || path.StartsWith(owner))
                    || segments.Exists(key => !key.IsEmpty && new Key.Path(path).Segments.AsSpan().IndexOf(key.AsSpan()) >= 0));

        int Rank(Seq<Key> path, Well well)
            => well.Frame.IntersectsWith(well.Clip) switch {
                false => 3,
                true when pointer.Exists(at => well.Frame.Contains(at) && well.Clip.Contains(at)) => 0,
                true when capture.Exists(owner => owner.Head == path.Head) => 1,
                true => 2,
            };
    }

    // --- [LIFECYCLE]

    internal void MarkSettled(long token) => _ = _unsettled.TryRemove(token, out _);

    internal State Received(State state, Well well, Job job, Fin<ImageSource> result, bool finished)
        => state.Jobs.Find(well.Key).Filter(active => active.Token == job.Token).Match(
            Some: _ => {
                Fin<Lifetime<ImageSource>> shown = result.Bind(image => finished ? Published(well, image) : Preview(image));
                return state with {
                    Jobs = finished ? state.Jobs.Remove(well.Key) : state.Jobs,
                    Wells = state.Wells.Map(current => current.Key.Equals(well.Key) ? current with { Shown = Some((well.Key, shown, finished)) } : current),
                };
            },
            None: () => {
                result.Iter(static image => image.Dispose());
                return state;
            });

    internal void Close(State state) {
        (state.Jobs.Values.ToSeq().Map(static job => job.Scope) + toSeq(_unsettled.Values))
            .Distinct()
            .Iter(static scope => ignore(CancelSafe(scope)));
        Disposables.DisposeAll((state.Retiring + state.Leases).Distinct().Map<Action>(static lease => lease.Dispose).Add(_cache.Clear));
    }

    private static Fin<Lifetime<ImageSource>> Preview(ImageSource image) {
        using Scoped<ImageSource> scope = new(image);
        return scope.CreateLifetime();
    }

    private Fin<Lifetime<ImageSource>> Published(Well well, ImageSource image) {
        Fin<Lifetime<ImageSource>> acquired = Try.lift(() => _cache.ScopedGetOrAdd(well.Key,
            static (_, source) => new Scoped<ImageSource>(source), image)).Run();
        return acquired is Fin<Lifetime<ImageSource>>.Succ { Value: var held } && ReferenceEquals(held.Value, image)
            ? acquired
            : Try.lift(Discarded).Run().Bind(_ => acquired);

        Unit Discarded() {
            try {
                image.Dispose();
                return unit;
            } catch {
                acquired.Iter(static lease => lease.Dispose());
                throw;
            }
        }
    }

    private static Unit CancelSafe(EnvIO scope) => Try.lift(() => { scope.Source.Cancel(); return unit; }).Run().IfFail(unit);
}
