using System.ComponentModel;
using System.Numerics;
using Rasm.Editing;
using Rasm.Editing.Values;
using Rasm.Skia.Figures;
using Rasm.Skia.Layout;
using Rasm.Skia.Rendering;
using Rasm.Skia.Sessions;
using Rasm.Skia.Styling;
using SkiaSharp;

namespace Rasm.Skia.Motion;

// --- [TYPES] ---------------------------------------------------------------------------

internal readonly record struct Tween(SKRect Frame, Fraction Alpha) : IInterpolated<Tween> {
    [Description("Points two frames differ by from rounding alone, far down a long list")]
    internal const float Rounding = 1f / 16f;

    internal Tween(SKRect frame) : this(frame, Fraction.MaxValue) { }

    internal static Tween Of(LayoutNode layout) => new(layout.Frame, layout.View.Style.Opacity);

    private Vector4 Edges => new(Frame.Left, Frame.Top, Frame.Right, Frame.Bottom);

    internal bool Alike(Tween other) => Alpha == other.Alpha && Vector4.LessThanAll(Vector4.Abs(Edges - other.Edges), new Vector4(Rounding));

    public Option<Tween> Toward(Tween to, float progress) {
        SKRect held = Frame;
        Vector4 between = Vector4.Lerp(Edges, to.Edges, progress);
        return Alpha.Toward(to.Alpha, progress)
            .Map(alpha => new Tween(held == to.Frame ? held : new SKRect(between.X, between.Y, between.Z, between.W), alpha));
    }

    public float Distance(Tween to) => float.Hypot(Vector4.Distance(Edges, to.Edges), Alpha.Distance(to.Alpha));

    internal SKRect Bounds() => Frame is { Width: >= 0f, Height: >= 0f } ? Frame
        : SKRect.Create(Frame.Location, new SKSize(float.Max(0f, Frame.Width), float.Max(0f, Frame.Height)));
}

internal readonly record struct TransformValue(Vector2 Scale, float Shear, float Angle, Vector2 Translation, Vector2 Perspective) : IInterpolated<TransformValue> {
    private const float SingularFloor = 1e-6f;

    internal static Option<TransformValue> From(SKMatrix raw)
        => Some(raw).Filter(Usable).Map(static held => held.Normalized).Filter(Usable).Map(static held => {
            Vector2 across = new(held.ScaleX, held.SkewY);
            Vector2 down = new(held.SkewX, held.ScaleY);
            float length = (held.ScaleX < held.ScaleY && across.X * down.Y < across.Y * down.X ? -1f : 1f) * float.Hypot(across.X, across.Y);
            Vector2 axis = length is 0f ? Vector2.UnitX : across / length;
            return new TransformValue(new Vector2(length, Vector2.Dot(down, new Vector2(-axis.Y, axis.X))), Vector2.Dot(down, axis),
                float.Atan2(axis.Y, axis.X), new Vector2(held.TransX, held.TransY), new Vector2(held.Persp0, held.Persp1));
        });

    internal SKMatrix SKMatrix {
        get {
            (float sin, float cos) = float.SinCos(Angle);
            return new(Scale.X * cos, Shear * cos - Scale.Y * sin, Translation.X,
                Scale.X * sin, Shear * sin + Scale.Y * cos, Translation.Y, Perspective.X, Perspective.Y, 1f);
        }
    }

    private int Facing {
        get {
            Matrix4x4 matrix = (SKMatrix44)SKMatrix;
            return float.Sign(matrix.GetDeterminant());
        }
    }

    private float Turn(TransformValue to) => float.Ieee754Remainder(to.Angle - Angle, float.Tau);

    public Option<TransformValue> Toward(TransformValue to, float progress)
        => !float.IsFinite(progress) || ((Perspective != Vector2.Zero || to.Perspective != Vector2.Zero) && Facing != to.Facing) ? None
            : Some(new TransformValue(Vector2.Lerp(Scale, to.Scale, progress), float.Lerp(Shear, to.Shear, progress), Angle + Turn(to) * progress,
                Vector2.Lerp(Translation, to.Translation, progress), Vector2.Lerp(Perspective, to.Perspective, progress))).Filter(static next => Usable(next.SKMatrix));

    public float Distance(TransformValue to)
        => float.Hypot(new Vector4(to.Scale - Scale, to.Shear - Shear, Turn(to)).Length(),
            float.Hypot(Vector2.Distance(Translation, to.Translation), Vector2.Distance(Perspective, to.Perspective)));

    private static bool Usable(SKMatrix matrix)
        => float.Abs(matrix.Persp2) > SingularFloor && float.IsFinite(matrix.Persp2)
            && float.IsFinite(matrix.ScaleX) && float.IsFinite(matrix.SkewX) && float.IsFinite(matrix.TransX)
            && float.IsFinite(matrix.SkewY) && float.IsFinite(matrix.ScaleY) && float.IsFinite(matrix.TransY)
            && float.IsFinite(matrix.Persp0) && float.IsFinite(matrix.Persp1) && matrix.IsInvertible;
}

internal abstract class AnimatedProperty {
    internal static AnimatedProperty<Tween> Frame { get; } = new(static layout => Tween.Of(layout), static (shown, tween) => (tween.Bounds(),
        shown.View.Style.Opacity == tween.Alpha ? shown.View : shown.View with { Style = shown.View.Style with { Opacity = tween.Alpha } }));
    internal static AnimatedProperty<TransformValue> Transform { get; } = new(
        static layout => TransformValue.From(layout.View.Style.Transform.IfNone(SKMatrix.Identity)),
        static (shown, value) => (shown.Frame, shown.View with { Style = shown.View.Style with { Transform = value.SKMatrix } }));
    internal static AnimatedProperty<PlotPlane> Plane { get; } = new(static layout => layout.View.Case<View.Plotted>().Map(static plot => plot.Plane),
        static (shown, plane) => (shown.Frame, shown.View is View.Plotted plot ? plot with { Plane = plane } : shown.View));
    internal static AnimatedProperty<Figure> Figure { get; } = new(static layout => layout.View.Traced,
        static (shown, figure) => (shown.Frame, shown.View is View.Mark mark ? mark with { Figure = figure } : shown.View));
    internal static Seq<AnimatedProperty> Stated { get; } = [Transform, Plane, Figure];
    private static readonly Seq<AnimatedProperty> s_all = [Frame, .. Stated];

    internal static (SKRect Frame, View View) Shown(LayoutNode layout, Func<AnimatedProperty, Option<Transition>> running, NodaTime.Duration now)
        => s_all.Choose(running).Fold((layout.Frame, layout.View), (shown, transition) => transition.Shown(shown, now));

    internal abstract Option<Transition> Started(Option<Transition> running, LayoutNode was, LayoutNode layout, NodaTime.Duration now);
}

internal sealed class AnimatedProperty<T>(Func<LayoutNode, Option<T>> read, Func<(SKRect Frame, View View), T, (SKRect Frame, View View)> write) : AnimatedProperty
    where T : IInterpolated<T> {
    internal Option<T> Read(LayoutNode layout) => read(layout);

    internal (SKRect Frame, View View) Written((SKRect Frame, View View) shown, T value) => write(shown, value);

    internal override Option<Transition> Started(Option<Transition> running, LayoutNode was, LayoutNode layout, NodaTime.Duration now)
        => from to in read(layout)
           from before in read(was)
           where layout.Style.Motion == MotionLevel.Full && (running.IsSome || !ReferenceEquals(was, layout))
           let curve = layout.Style.Transition.IfNone(() => Tweens.Timed(layout).Move)
           let value = running.Bind(static held => held is Transition<T> open ? Some(open.Value) : None).Map(open => open.Retargeted(to, now, curve))
               .IfNone(() => new Animation<T>(before, to, now, curve))
           where curve.Animates && !value.From.Equals(value.To) && Seq(0f, 0.5f, 1f).ForAll(at => value.From.Toward(value.To, at).IsSome)
           select (Transition)new Transition<T>(this, value);
}

internal abstract record Transition {
    internal abstract bool Settled(NodaTime.Duration now);

    internal abstract bool Reaches(LayoutNode layout);

    internal abstract (SKRect Frame, View View) Shown((SKRect Frame, View View) shown, NodaTime.Duration now);
}

internal sealed record Transition<T>(AnimatedProperty<T> Property, Animation<T> Value) : Transition where T : IInterpolated<T> {
    internal override bool Settled(NodaTime.Duration now) => Value.Settled(now);

    internal override bool Reaches(LayoutNode layout) => Property.Read(layout) == Some(Value.To);

    internal override (SKRect Frame, View View) Shown((SKRect Frame, View View) shown, NodaTime.Duration now) => Property.Written(shown, Value.At(now));
}

internal sealed record Departure(LayoutNode Last, NodePlace Place, Animation<Fraction> Opacity) {
    internal Departure(LayoutNode last, NodePlace place, Fraction from, NodaTime.Duration now, TimingCurve curve)
        : this(last, place, new Animation<Fraction>(from, Fraction.MinValue, now, curve)) { }

    internal SKPoint At => Last.Frame.Location + Place.Origin;
}

internal readonly record struct LiveState(Seq<Key> Path, StyleState Tone);

internal sealed record Tweens {
    internal static Tweens Idle { get; } = new();

    internal HashMap<LiveState, Animation<Fraction>> Fades { get; init; }
    internal HashMap<(Seq<Key> Path, AnimatedProperty Property), Transition> Transitions { get; init; }
    internal HashMap<Key, Animation<Tween>> Panes { get; init; }
    internal HashMap<Seq<Key>, Departure> Leaving { get; init; }

    // --- [SAMPLING]

    internal bool Running => !Fades.IsEmpty || !Transitions.IsEmpty || !Panes.IsEmpty || !Leaving.IsEmpty;

    internal static Timing Timed(LayoutNode layout) => layout.Cascade.Theme.Timing.At(layout.Style.Motion);

    internal Tween Pane(Key pane, Tween rest, NodaTime.Duration now) => Panes.Find(pane).Map(morph => morph.At(now)).IfNone(rest);

    internal HashMap<Seq<Key>, HashMap<StyleState, float>> Tones(Key pane, HashSet<LiveState> active, NodaTime.Duration now)
        => active.Union(Fades.Keys).ToSeq().Filter(key => key.Path.Head == Some(pane))
            .Map(key => (key, Weight: Fades.Find(key).Map(fade => (float)fade.At(now)).IfNone(1f)))
            .Filter(static entry => entry.Weight > 0f)
            .Fold(HashMap<Seq<Key>, HashMap<StyleState, float>>(),
                static (held, entry) => held.AddOrUpdate(entry.key.Path, tones => tones.AddOrUpdate(entry.key.Tone, entry.Weight),
                    () => HashMap((entry.key.Tone, entry.Weight))));

    internal Seq<Seq<Key>> AnimatedPaths => Transitions.Keys.ToSeq().Map(static at => at.Path).Distinct();

    internal PaneTree Sampled(PaneTree tree, NodaTime.Duration now)
        => tree.Sampled(AnimatedPaths.Filter(path => path.Head == Some(tree.Pane)),
            layout => AnimatedProperty.Shown(layout, property => Transitions.Find((layout.Path, property)), now));

    internal Seq<Departure> Departures(Key pane) => toSeq(Leaving.AsIterable()).Filter(entry => entry.Key.Head == Some(pane)).Map(static entry => entry.Value);

    internal Damage Reach(PaneTree target, PaneTree priorShown, PaneTree nextShown) {
        Seq<SKRect> fadeAreas = Fades.Keys.ToSeq().Filter(key => key.Path.Head == Some(target.Pane))
            .Bind(key => Seq(Bounds(priorShown, key), Bounds(nextShown, key)).Somes().Map(static held => held.Damage));
        Seq<SKRect> animatedAreas = AnimatedPaths.Filter(path => path.Head == Some(target.Pane)).Bind(path =>
            Seq(ExtentIn(priorShown, path), ExtentIn(nextShown, path), ExtentIn(target, path)).Somes());
        return new Damage((fadeAreas + animatedAreas + Departures(target.Pane).Choose(static left => Damage.Extents(left.Last, left.Place))).Strict());

        static Option<SKRect> ExtentIn(PaneTree tree, Seq<Key> path)
            => tree.Places.At(path).Bind(static placed => Damage.Extents(placed.Layout, placed.Place));
    }

    // --- [TRANSITIONS]

    internal Tweens Started(PaneTree prior, PaneTree next, NodaTime.Duration now) {
        return ReferenceEquals(prior, next) ? this : Changed();

        Tweens Changed() {
            HashMap<Seq<Key>, (SKPoint Shift, bool Kept)> lists = toHashMap(next.Layout.Bearing(NodeTrait.Listing)
                .Choose(list => Carried(prior, next, list).Map(held => (list.Path, held))));
            return this with {
                Transitions = Transitions.Filter((at, _) => at.Path.Head != Some(next.Pane)).AddOrUpdateRange(
                    next.Transiting.Filter(static layout => layout.Style.Motion != MotionLevel.None && (layout.View.Key.IsSome || Chosen(layout)))
                        .Choose(layout => Placed(prior, next, layout, lists.Find(layout.Path.Init), now)
                            .Map(held => (At: (layout.Path, Property: (AnimatedProperty)AnimatedProperty.Frame), Transition: held)))
                    + next.Transiting.Bind(layout => AnimatedProperty.Stated.Choose(property => Stated(layout, property)))
                    + next.Layout.Bearing(NodeTrait.Realigning).Choose(layout => Stated(layout, AnimatedProperty.Plane))),
                Leaving = Leaving.Filter((path, _) => path.Head != Some(next.Pane) || prior.Index.ContainsKey(path) == next.Index.ContainsKey(path))
                    .AddOrUpdateRange(prior.Transiting
                        .Filter(layout => layout.View.Key.IsSome && !next.Index.ContainsKey(layout.Path) && !lists.Find(layout.Path.Init).Exists(static list => list.Kept)
                            && next.Index.Find(layout.Path.Init).Exists(static parent => parent.Style.Motion != MotionLevel.None))
                        .Choose(layout => prior.Places.Find(layout.Path).Map(place => (layout.Path, new Departure(layout, place,
                            Moving(layout.Path).Map(open => open.At(now).Alpha).IfNone(layout.View.Style.Opacity), now, layout.Style.Transition.IfNone(Timed(layout).Fade))))))
                    .Union(Departed(prior, next, now), static (_, _, departed) => departed),
            };
        }

        Option<((Seq<Key> Path, AnimatedProperty Property) At, Transition Transition)> Stated(LayoutNode layout, AnimatedProperty property)
            => prior.Index.Find(layout.Path).Bind(was => property.Started(Transitions.Find((layout.Path, property)), was, layout, now)).Map(held => ((layout.Path, property), held));
    }

    [Description("How far a scroll moved to keep the rows of a list where a person sees them, and whether the list holds the same rows in the same order")]
    private static Option<(SKPoint Shift, bool Kept)> Carried(PaneTree prior, PaneTree next, LayoutNode layout)
        => from list in layout.View.Case<View.List>()
           from was in prior.Index.Find(layout.Path).Bind(static held => held.View.Case<View.List>())
           select (layout.Path.Inits.Rev().Choose(next.ScrollerAt).Find(held => held.Axis == list.Axis).Bind(held => prior.ScrollerAt(held.Owner)
               .Map(before => (SKPoint)list.Axis.With(Vector2.Zero, held.Value - before.Value))).IfNone(SKPoint.Empty), VirtualExtentIndex.SameKeys(was, list));

    internal Tweens Restyled(PaneTree prior, PaneTree next, NodaTime.Duration now)
        => ReferenceEquals(prior, next) || prior.Layout.Cascade.Theme.Equals(next.Layout.Cascade.Theme) || !Timed(next.Layout).Hue.Animates ? this
            : Left(prior, Fraction.MaxValue, Timed(next.Layout).Hue, now);

    internal Tweens Pruned(HashMap<Key, PaneTree> trees) {
        return this with {
            Fades = Fades.Filter((state, _) => Moves(state.Path).IsSome),
            Transitions = Transitions.Filter((at, held) => Moves(at.Path).Exists(held.Reaches)),
            Panes = Panes.Filter((pane, _) => Runs(pane)),
            Leaving = Leaving.Filter((path, _) => path.Head.Exists(Runs)),
        };

        Option<LayoutNode> Moves(Seq<Key> path)
            => path.Head.Bind(trees.Find).Bind(tree => tree.Index.Find(path)).Filter(static layout => layout.Style.Motion != MotionLevel.None);

        bool Runs(Key pane) => trees.Find(pane).Exists(static tree => tree.Layout.Style.Motion != MotionLevel.None);
    }

    internal Tweens Culled(StageLayout stage)
        => this with {
            Fades = Fades.Filter((state, _) => stage.IsConservativelyVisible(state.Path)),
            Transitions = Transitions.Filter((at, _) => stage.IsConservativelyVisible(at.Path)),
            Leaving = Leaving.Filter(stage.IsExitVisible),
        };

    internal Tweens Unsettled(HashSet<Key> closing, NodaTime.Duration now)
        => this with {
            Fades = Fades.Filter(fade => !fade.Settled(now)),
            Transitions = Transitions.Filter(held => !held.Settled(now)),
            Panes = Panes.Filter((pane, morph) => !morph.Settled(now) || closing.Contains(pane)),
            Leaving = Leaving.Filter((path, left) => !left.Opacity.Settled(now) || (path.Count is 1 && path.Head.Exists(closing.Contains))),
        };

    internal Tweens Moved(Key pane, Tween from, Tween to, TimingCurve curve, NodaTime.Duration now)
        => this with {
            Panes = !curve.Animates ? Panes.Remove(pane) : Panes.Find(pane).Match(
                Some: open => Panes.AddOrUpdate(pane, open.Retargeted(to, now, curve)),
                None: () => from == to ? Panes : Panes.AddOrUpdate(pane, new Animation<Tween>(from, to, now, curve))),
        };

    internal Tweens Sized(Key pane) => this with { Transitions = Transitions.Filter((at, _) => at.Property != AnimatedProperty.Frame || at.Path.Head != Some(pane)) };

    internal Tweens Flying(Key flight, Seq<Key> left, Tween from, Tween to, TimingCurve curve, NodaTime.Duration now) => Moved(flight, from, to, curve, now) with { Leaving = Leaving.Remove(left) };

    internal Tweens Closing(PaneTree tree, SKRect frame, Tween to, TimingCurve curve, NodaTime.Duration now) {
        Tween start = Pane(tree.Pane, new Tween(frame), now);
        return Moved(tree.Pane, start, to, curve, now).Left(tree, start.Alpha, curve, now);
    }

    private Tweens Left(PaneTree tree, Fraction from, TimingCurve curve, NodaTime.Duration now)
        => this with { Leaving = Leaving.AddOrUpdate(Seq(tree.Pane), new Departure(tree.Layout, NodePlace.Root(tree.Layout, tree.Window), from, now, curve)) };

    internal bool Closed(Key pane, NodaTime.Duration now) => Leaving.Find(Seq(pane)).ForAll(exit => exit.Opacity.Settled(now)) && Panes.Find(pane).ForAll(morph => morph.Settled(now));

    private Option<Animation<Tween>> Moving(Seq<Key> path)
        => Transitions.Find((path, AnimatedProperty.Frame)).Bind(static held => held is Transition<Tween> open ? Some(open.Value) : None);

    private Option<Transition> Placed(PaneTree prior, PaneTree next, LayoutNode layout, Option<(SKPoint Shift, bool Kept)> listed, NodaTime.Duration now) {
        bool full = layout.Style.Motion == MotionLevel.Full;
        TimingCurve curve = full ? layout.Style.Transition.IfNone(Timed(layout).Move) : Timed(layout).Fade;
        Tween target = Tween.Of(layout);
        Option<LayoutNode> was = prior.Index.Find(layout.Path);
        return (Moving(layout.Path).Map(open => open with { From = Seen(open.From), To = Seen(open.To) })
                || (was.IsSome ? was.Filter(held => !ReferenceEquals(held, layout)).Map(held => Seen(Tween.Of(held))) : Arriving())
                    .Map(from => new Animation<Tween>(from, from, now, TimingCurve.Instant)))
            .Map(held => held.Retargeted(target, now, curve)).Filter(static moved => moved.Curve.Animates && !moved.From.Alike(moved.To))
            .Map<Transition>(static moved => new Transition<Tween>(AnimatedProperty.Frame, moved));

        Tween Seen(Tween held) {
            Tween seen = held with { Frame = full ? NodePlace.Absolute(held.Frame, listed.Map(static list => list.Shift).IfNone(SKPoint.Empty)) : target.Frame };
            return seen.Alike(target) ? target : seen;
        }

        Option<Tween> Arriving()
            => (full ? Slid(prior, next, layout) : None)
                || prior.Index.Find(layout.Path.Init).Filter(_ => !listed.Exists(static list => list.Kept)).Map(parent => (
                    from list in parent.View.Case<View.List>()
                    from key in layout.Path.Last
                    from slot in Lattice.Reserved(parent, list, key)
                    select Seen(target with { Frame = SKRect.Create(slot.Location, layout.Frame.Size) }))
                    .IfNone(target with { Alpha = Leaving.Find(layout.Path).Map(left => left.Opacity.At(now)).IfNone(Fraction.MinValue) }));
    }

    private static bool Chosen(LayoutNode layout) => layout.View.Style.Role == Some(StyleRole.ChosenFill);

    private static Option<Tween> Slid(PaneTree prior, PaneTree next, LayoutNode layout)
        => from owner in Some(layout).Filter(Chosen).Bind(held => next.Owner(held.Path))
           from was in prior.Transiting.Find(held => Chosen(held) && !next.Index.ContainsKey(held.Path) && prior.Owner(held.Path) == Some(owner))
           from left in prior.Places.Find(was.Path)
           from place in next.Places.Find(layout.Path)
           select new Tween(SKRect.Create(NodePlace.Absolute(was.Frame, left.Origin).Location - place.Origin, was.Frame.Size), was.View.Style.Opacity);

    private HashMap<Seq<Key>, Departure> Departed(PaneTree prior, PaneTree next, NodaTime.Duration now) {
        Option<LayoutNode> Restyled(LayoutNode layout)
            => prior.Index.Find(layout.Path).Filter(was => layout.View.Key.IsSome && !ReferenceEquals(was, layout) && was.Style.States != layout.Style.States);
        return toHashMap(next.Transiting.Choose(layout =>
            from entered in Some(layout).Filter(static held => held.Style.Motion != MotionLevel.None)
            from was in Restyled(entered)
            where !layout.Path.Inits.Init.Exists(above => next.Index.Find(above).Bind(Restyled).IsSome)
            from place in prior.Places.Find(layout.Path)
            select (layout.Path, new Departure(was, place, Leaving.Find(layout.Path).Map(held => held.Opacity.At(now)).IfNone(Fraction.MaxValue), now,
                layout.Style.Transition.IfNone(Timed(layout).Fade)))));
    }

    // --- [FADES]

    internal (Tweens Tweens, Damage Damage) Fading(PaneTree prior, PaneTree tree, HashSet<LiveState> was, HashSet<LiveState> active, NodaTime.Duration now) {
        HashSet<LiveState> changed = was.SymmetricExcept(active).Filter(key => key.Path.Head == Some(tree.Pane));
        static Option<SKRect> Ringed(PaneTree held, LiveState key) => key.Tone == StyleState.Focused ? Bounds(held, key).Map(static ring => ring.Damage) : None;
        return ((changed.IsEmpty && Fades.IsEmpty) switch {
            true => this,
            false => this with {
                Fades = changed.ToSeq().Fold(Fades.Filter((key, _) => key.Path.Head != Some(tree.Pane)
                    || tree.Index.Find(key.Path).Exists(static layout => layout.Style.Motion != MotionLevel.None)),
                (fades, key) => Faded(tree, fades, key, active, now)),
            },
        },
            new Damage((changed.ToSeq().Choose(key => Bounds(tree, key).Map(static held => held.Damage))
                + (ReferenceEquals(prior, tree) ? [] : was.Union(active).Union(Fades.Filter(fade => !fade.Settled(now)).Keys).ToSeq()
                    .Filter(key => key.Path.Head == Some(tree.Pane))
                    .Map(key => Seq(Ringed(prior, key), Ringed(tree, key)).Distinct()).Filter(static rings => rings.Count > 1).Bind(static rings => rings.Somes()))).Strict()));
    }

    private static HashMap<LiveState, Animation<Fraction>> Faded(PaneTree tree, HashMap<LiveState, Animation<Fraction>> fades,
        LiveState key, HashSet<LiveState> active, NodaTime.Duration now) {
        TimingCurve curve = Bounds(tree, key).Map(static held => held.Curve).IfNone(TimingCurve.Instant);
        Fraction target = active.Contains(key) ? Fraction.MaxValue : Fraction.MinValue;
        Animation<Fraction> fade = fades.Find(key).Map(open => open.Retargeted(target, now, curve))
            .IfNone(() => new Animation<Fraction>(target.Complement, target, now, curve));
        return fade.Settled(now) ? fades.Remove(key) : fades.AddOrUpdate(key, fade);
    }

    private static Option<(SKRect Damage, TimingCurve Curve)> Bounds(PaneTree tree, LiveState key)
        => key.Tone == StyleState.Focused
            ? tree.FocusRing(key.Path).Map(static ring => (
                ring.Place.Transform.MapRect(SKRect.Intersect(SKRect.Inflate(ring.Frame, ring.Style.Overhang, ring.Style.Overhang), ring.Place.Clip)),
                ring.Style.Transition.IfNone(() => Timed(ring.Layout).Tone)))
            : from layout in tree.Index.Find(key.Path)
              from bounds in tree.Bounds(key.Path)
              select (bounds, layout.Style.Transition.IfNone(() => Timed(layout).Tone));
}
