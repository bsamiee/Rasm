using BitFaster.Caching;
using BitFaster.Caching.Lru;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Editing;
using Rasm.Skia.Interfaces;
using Rasm.Skia.Layout;
using Rasm.Skia.Media;
using Rasm.Skia.Styling;
using SkiaSharp;
using SuperLinq;

namespace Rasm.Skia.Mounting;

internal sealed class LivePictures(LivePicturePolicy policy) {
    private readonly IScopedCache<(object Identity, SKSizeI Pixels), ImageSource> _cache =
        new ConcurrentLruBuilder<(object Identity, SKSizeI Pixels), ImageSource>()
            .WithCapacity(policy.CacheCapacity).AsScopedCache().WithAtomicGetOrAdd().Build();

    internal sealed record Well(ItemPicture.Live Picture, SKSizeI Pixels, SKRect Frame, SKRect Clip) {
        internal (object Identity, SKSizeI Pixels) Key => (Picture.Identity, Pixels);
        internal Option<((object Identity, SKSizeI Pixels) Key, Fin<Lifetime<ImageSource>> Result)> Shown { get; init; }
        internal bool Current => Shown.Exists(shown => shown.Key.Equals(Key));
    }

    internal sealed record State {
        internal HashMap<Seq<Key>, Well> Wells { get; init; }
        internal HashMap<(object Identity, SKSizeI Pixels), EnvIO> Jobs { get; init; }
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

    internal State Reconciled(State state, Mount mount, bool switched) {
        HashMap<Seq<Key>, Well> wells = toHashMap(mount.Laid.Pictured(policy).Map(at => {
            Well well = new(at.Picture, at.Size, at.Frame, at.Clip) {
                Shown = switched ? None : state.Wells.Find(at.Path).Bind(static prior => prior.Shown),
            };
            return (at.Path, well.Current || !_cache.ScopedTryGet(well.Key, out Lifetime<ImageSource>? lease)
                ? well : well with { Shown = Some((well.Key, Fin.Succ(lease))) });
        }));
        HashSet<(object Identity, SKSizeI Pixels)> wanted = toHashSet(wells.Values.ToSeq().Filter(static well => !well.Current).Map(static well => well.Key));
        return state with { Wells = wells, Jobs = state.Jobs.Filter((key, _) => wanted.Contains(key)) };
    }

    internal (State Next, Seq<IO<Unit>> Effects, bool Waits) Scheduled(State prior, State incoming, State next, Mount mount,
        bool dragging, bool sameDrag, Option<Key> field, Func<EnvIO> scope, Func<Well, EnvIO, IO<Unit>> start) {
        int starts = dragging && sameDrag ? next.Starts : 0;
        bool slow = dragging && sameDrag && next.Slow;
        int room = mount.Stage.Activity != Activity.Hidden && !mount.Laid.Panes.IsEmpty ? int.Max(0, policy.Concurrency - next.Jobs.Count) : 0;
        int budget = dragging ? int.Min(room, int.Max(0, policy.DragBudget - starts)) : room;
        Seq<Well> pending = room is 0 ? [] : Pending(next, mount, dragging, slow, field)
            .Take(budget == int.MaxValue ? budget : budget + 1).Strict();
        Seq<(Well Well, EnvIO Scope)> started = pending.Take(budget).Map(well => (well, scope())).Strict();
        Seq<Lifetime<ImageSource>> retired = toSeq((prior.Retiring + prior.Leases + incoming.Leases).Except(next.Leases)).Strict();
        HashSet<ImageSource> drawn = retired.IsEmpty ? [] : toHashSet(mount.Panes.Bind(static pane => pane.Painting.Roots)
            .Bind(static root => root.Preorder).Choose(static layout => layout.View.Case<View.Image>().Map(static image => image.Source)));
        (Seq<Lifetime<ImageSource>> retain, Seq<Lifetime<ImageSource>> release) = retired.Partition(lease => drawn.Contains(lease.Value));
        Seq<IO<Unit>> effects = toSeq(incoming.Jobs.AsIterable()).Filter(job => !next.Jobs.ContainsKey(job.Key)).Map(static job => IO.lift(job.Value.Source.Cancel))
            + release.Map(static lease => IO.lift(lease.Dispose))
            + started.Map(job => start(job.Well, job.Scope));
        return (next with {
            Jobs = next.Jobs.AddOrUpdateRange(started.Map(static job => (job.Well.Key, job.Scope))),
            Retiring = retain,
            Starts = starts + started.Count,
            Slow = slow,
            LastFrame = dragging ? next.LastFrame : None,
        }, effects, dragging && pending.Count > budget && policy.DragBudget > 0);
    }

    private Seq<Well> Pending(State state, Mount mount, bool dragging, bool slow, Option<Key> field) {
        HitMap map = mount.Laid.Map;
        float margin = mount.Theme.Points(policy.PrefetchMargin);
        Option<SKPoint> pointer = mount.Pointers.Pointer.Bind(at => Pointers.Staged(map, at.Pane, at.At));
        Option<Seq<Key>> capture = mount.Pointers.Capture.Map(static held => held.Owner);
        Option<Seq<Key>> segments = field.Map(static key => new Key.Path([key]).Segments);
        return toSeq(toSeq(state.Wells.AsIterable())
            .Filter(entry => !entry.Value.Current && !state.Jobs.ContainsKey(entry.Value.Key)
                && entry.Value.Frame.IntersectsWith(SKRect.Inflate(entry.Value.Clip, margin, margin)) && Allowed(entry.Key))
            .Select(entry => (Well: entry.Value, Rank: Rank(entry.Key, entry.Value),
                Distance: pointer.Map(at => SKPoint.Distance(at, new SKPoint(entry.Value.Frame.MidX, entry.Value.Frame.MidY))).IfNone(0f)))
            .OrderBy(static job => job.Rank).ThenBy(static job => job.Distance)
            .ThenBy(static job => job.Well.Frame.Top).ThenBy(static job => job.Well.Frame.Left)
            .Select(static job => job.Well).DistinctBy(static well => well.Key));

        bool Allowed(Seq<Key> path)
            => !dragging || !path.Inits.Rev().Choose(map.Node)
                .Filter(static node => node.View.Style.Role == Some(StyleRole.Field) || node.View.Spoken.Role == Some(AccessRole.Slider))
                .Exists(node => slow || capture.Exists(owner => owner.StartsWith(node.Path) || path.StartsWith(owner))
                    || segments.Exists(key => !key.IsEmpty && new Key.Path(path).Segments.Window(key.Count).Any(run => run.SequenceEqual(key))));

        int Rank(Seq<Key> path, Well well)
            => well.Frame.IntersectsWith(well.Clip) switch {
                false => 3,
                true when pointer.Exists(at => well.Frame.Contains(at) && well.Clip.Contains(at)) => 0,
                true when capture.Exists(owner => owner.Head == path.Head) => 1,
                true => 2,
            };
    }

    internal State Completed(State state, Well well, EnvIO scope, Fin<ImageSource> result, bool disposed)
        => state.Jobs.Find(well.Key).Filter(job => !disposed && ReferenceEquals(job, scope)).Match(
            Some: _ => {
                Fin<Lifetime<ImageSource>> shown = result.Bind(image => Published(well, image));
                return state with {
                    Jobs = state.Jobs.Remove(well.Key),
                    Wells = state.Wells.Map(current => current.Key.Equals(well.Key) ? current with { Shown = Some((well.Key, shown)) } : current),
                };
            },
            None: () => {
                result.Iter(static image => image.Dispose());
                return state;
            });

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

    internal void Close(State state) {
        toSeq(state.Jobs.Values).Iter(static scope => scope.Source.Cancel());
        (state.Retiring + state.Leases).Distinct().Iter(static lease => lease.Dispose());
        _cache.Clear();
    }
}
