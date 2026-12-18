using System.Drawing;
using System.Globalization;
using System.Numerics;
using Darkroom.Looks;
using Rasm.Data.Records;
using Rasm.Drafting;
using Rasm.Imaging.Color;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Pixels;
using Rasm.RhinoCommon.Render.Frames;
using Rasm.RhinoCommon.Render.Settings;
using Rasm.RhinoCommon.UI;
using Rasm.RhinoCommon.UI.Styling;
using Rasm.RhinoCommon.Viewport.Cameras;
using Rasm.UI.Editing;
using Rasm.UI.Editing.Properties;
using Rasm.UI.Editing.Quantities;
using Rasm.UI.Editing.Values;
using Rasm.UI.Mounting;
using Rasm.UI.Plotting;
using Rhino;
using Wacton.Unicolour;

namespace Darkroom.Interface;

// --- [MODELS] --------------------------------------------------------------------------

internal closed record CompareSide {
    internal sealed record Plain : CompareSide;
    internal sealed record Prior : CompareSide;
    internal sealed record Model(Guid Mode) : CompareSide;
    internal sealed record Channel(RenderChannel Source) : CompareSide;
}

internal closed record PictureKind {
    internal sealed record Graded(EffectChain Stack) : PictureKind;
    internal sealed record Plain : PictureKind;
    internal sealed record Stops(EffectChain Stack, Unicolour Above, float BurnStops = 3.4f, float Step = ScopeKind.ContourInterval) : PictureKind;
    internal sealed record Keyed(EffectChain Stack, FrameKey Key, CompareSide Against) : PictureKind;
    internal sealed record Isolated(EffectChain Stack, Coverage Mask, bool DimOutside, Unicolour Outline, Option<IsolationHatch> Hatch = default) : PictureKind;
    internal sealed record Film(EffectChain Stack, Guid Effect, DifferenceGain Gain, bool LightTheme) : PictureKind;
    internal sealed record ModelCapture(CameraView Camera, Guid Mode) : PictureKind;
}

[SmartEnum]
internal sealed partial class PartBy {
    public static readonly PartBy Material = new();
    public static readonly PartBy Object = new();
    public static readonly PartBy Light = new();
    public static readonly PartBy Distance = new();
}

[SmartEnum]
internal sealed partial class VaryBy {
    public static readonly VaryBy Place = new();
    public static readonly VaryBy Distance = new();
    public static readonly VaryBy Light = new();
    public static readonly VaryBy Patches = new();
    public static readonly VaryBy Frames = new();
    public static readonly VaryBy Unlike = new();
}

internal closed record PictureTool {
    internal sealed record Light : PictureTool;
    internal sealed record Strip(TestStrip Bands) : PictureTool;
    internal sealed record Compare(FrameKey By, CompareSide Against) : PictureTool;
    internal sealed record Stops : PictureTool;
    internal sealed record Frame(FrameRatio Ratio) : PictureTool {
        public bool SafeFrames { get; init; }
    }
    internal sealed record Part(Guid Effect, PartBy By) : PictureTool;
    internal sealed record Vary(Guid Effect, Key Setting) : PictureTool;
    internal sealed record HuePick(Guid Effect, Key Setting) : PictureTool;
    internal sealed record Changes : PictureTool;
    internal sealed record Layers : PictureTool {
        public HashSet<Key> Hidden { get; init; }
    }
}

internal closed record PicturePreview {
    internal sealed record Look(Guid Id) : PicturePreview;
    internal sealed record Chain(EffectChain Stack, Option<Guid> Difference = default) : PicturePreview;
}

internal closed record StripContent {
    internal sealed record Looks : StripContent;
    internal sealed record Strengths(StripSource.Strengths Source) : StripContent;
    internal sealed record Views : StripContent;
    internal sealed record Levels : StripContent;
    internal sealed record Night : StripContent;
}

internal closed record WallState(Option<WorkId> Seen) {
    internal sealed record Closed(Option<WorkId> Seen) : WallState(Seen);
    internal sealed record Every(Option<WorkId> Seen, Option<Guid> Target = default) : WallState(Seen);
    internal sealed record Morning(Option<WorkId> Seen) : WallState(Seen);
}

internal closed record StripSource {
    internal sealed record Looks : StripSource;
    internal sealed record Family(EffectFamily Kind) : StripSource;
    internal sealed record Strengths(Guid Effect, Key Setting) : StripSource;
}

internal sealed record TestBand(int Index, string Label, bool Current, Option<EffectChain> Chain, Func<DarkroomState, Fin<IO<Unit>>> Pick) {
    internal Option<Guid> Look { get; init; }
}

internal sealed record TestStrip(StripSource Source, int StepZoom = 0,
    Option<(int Index, long Started)> Filling = default) {
    public int Page { get; init; }

    internal int PageCount(DarkroomState room) => Source is StripSource.Looks ? ComparisonPage.Count(room.Looks.Stacks.Count) : 1;

    internal int PageOf(DarkroomState room) => ComparisonPage.Clamped(Page, PageCount(room));

    internal TestStrip AtLook(DarkroomState room, Option<Guid> look)
        => this with {
            Page = look.Bind(id => room.Looks.Stacks.Map((saved, index) => (saved.Id, Index: index))
            .Find(item => item.Id == id).Map(static item => item.Index / ComparisonPage.Length)).IfNone(0)
        };

    public Fin<TestStrip> Zoom(Scale scale, int shift) {
        TestStrip next = this with { StepZoom = StepZoom + shift };
        return Step(scale) == next.Step(scale) ? Error.New(DarkroomWords.Write(LocalText.Culture,
            shift > 0 ? "Refusal.Strip.FullRange" : "Refusal.Strip.SmallestStep")) : next;
    }

    private static readonly Property<Effect, float> s_exposure = Effect.Setting(static (SceneExposure exposure) => exposure.Stops);

    public Seq<TestBand> Bands(DarkroomState room) {
        QuantityFormat format = RhinoQuantities.Of(room.Document);
        return Source switch {
            StripSource.Looks => new TestBand(0, DarkroomWords.Write(format.Culture, "Strip.Model"),
                Current: false, None, static state => DarkroomPanel.Interface.Toggle(state.Document, PanelState.Closed))
                .Cons(ComparisonPage.Of(room.Looks.Stacks, Page).Map((look, index) => {
                    bool current = room.BaseLook.Exists(held => held.Id == look.Id);
                    return (current ? Some(room.Stack) : look.On(room.Stack).ToOption()).Map(stack =>
                        new TestBand(index + 1, look.Name, current, Some(stack),
                            state => when(!current, LookLibrary.Apply(state.Document, look, DarkroomWords.AppliedLook(look.Name, format.Culture))).As()) { Look = Some(look.Id) });
                }).Somes()),
            StripSource.Family family => new TestBand(0, DarkroomWords.Write(format.Culture, "Strip.AsItIs"), Current: true, Some(room.Stack), static _ => unitIO)
                .Cons(EffectRows.Available(room.Stack).Filter(kind => kind.Family == family.Kind).Map((kind, index) =>
                    EffectRows.Tried(room.Stack, kind).ToOption().Map(trial =>
                        new TestBand(index + 1, kind.Name, Current: false, Some(trial.Stack), state => state.Apply(trial.Edit)))).Somes()),
            StripSource.Strengths strengths => room.Stack.Find(strengths.Effect)
                .Map(effect => effect.Read(new Strengths(this, strengths.Setting, room.Stack, format))).IfNone([]),
        };
    }

    private double Step(Scale scale) {
        (double low, double high) = scale.Usual.IfNone((scale.Low.At, scale.High.At));
        double range = high - low;
        double divisions = Source is StripSource.Strengths strengths && strengths.Setting == s_exposure.Key ? 16d : 9d;
        double initial = double.IsFinite(range) ? range / divisions : double.Max(scale.Step, 1d);
        return double.Min(double.Max(double.ScaleB(initial, StepZoom), double.Min(scale.Step, initial)), (scale.High.At - scale.Low.At) / 4d);
    }

    private sealed record Strengths(TestStrip Strip, Key Setting, EffectChain Stack, QuantityFormat Format) : EffectReader<Seq<TestBand>> {
        public override Seq<TestBand> Read<T>(Effect<T> effect)
            => effect.Kind.Strength.Filter(main => main.Key == Setting).Match(
                Some: main => main.Open(new Steps<Effect>(this, main, effect, identity)),
                None: () => Property.Derived<T>().Find(member => member.Key == Setting)
                    .Map(member => member.Open(new Steps<T>(this, member, effect.State, state => effect with { State = state }))).IfNone([]));
    }

    private sealed record Steps<TState>(Strengths Bands, Property<TState> Property, TState Current,
        Func<TState, Effect> Make) : IShapeReader<Seq<TestBand>> where TState : notnull {
        public Seq<TestBand> Read<T>() where T : notnull
            => Property is Property<TState, T> member && member.Domain(Current) is Domain<T>.Measured { Scale: var scale }
                && Bands.Strip.Step(scale) is > 0d and var step
                ? member.Read(Current).Bind(static value => Domain.Number(value)).Map(center => {
                    double low = double.Clamp(center - 2d * step, scale.Low.At, double.Max(scale.Low.At, scale.High.At - 4d * step));
                    int nearest = int.CreateSaturating(double.Round((center - low) / step, MidpointRounding.ToEven));
                    return toSeq(Range(0, 5)).Choose(index => Property.Changed(Current, _ => index == nearest ? center : low + index * step)
                        .Bind(static changed => changed.ToOption()).Bind(value => {
                            EffectEdit.Replace edit = new(Make(value));
                            return Bands.Stack.Applied(edit).ToOption().Map(stack =>
                                new TestBand(index, Property.Said(value, Bands.Format), index == nearest, Some(stack), state => state.Apply(edit)));
                        }));
                }).IfNone([])
                : [];
    }
}

internal closed record FrameRatio {
    internal sealed record Whole : FrameRatio;
    internal sealed record Proportion(int Wide, int Tall) : FrameRatio;

    internal sealed record Paper(SheetSize Size, SheetOrientation Orientation, double Dpi = 300d) : FrameRatio {
        public bool Metric => Size.Convention == DraftingConvention.Iso;

        public UnitSystem PrintUnit => Metric ? UnitSystem.Centimeters : UnitSystem.Inches;

        public Size Pixels {
            get {
                (UnitsNet.Length width, UnitsNet.Length height) = Orientation.Extent(Size);
                return new Size(int.CreateChecked(double.Round(width.Inches.ToDouble() * Dpi, MidpointRounding.AwayFromZero)),
                    int.CreateChecked(double.Round(height.Inches.ToDouble() * Dpi, MidpointRounding.AwayFromZero)));
            }
        }

        public RenderSize.Fixed RenderSize => new(Pixels) { Print = Some((Dpi, PrintUnit)) };
    }

    public static FrameRatio ThreeTwo { get; } = new Proportion(3, 2);
    public static FrameRatio SixteenNine { get; } = new Proportion(16, 9);
    public static FrameRatio TwoOne { get; } = new Proportion(2, 1);
    public static FrameRatio Square { get; } = new Proportion(1, 1);

    public static Seq<RenderSize.Fixed> Presets(double aspect)
        => Seq(2160, 4320, 5760).Map(width => new RenderSize.Fixed(Extent(width, aspect)));

    public static Size Extent(int width, double aspect)
        => new(width, int.Max(1, int.CreateSaturating(double.Round(width / aspect, MidpointRounding.AwayFromZero))));

    public static RegionInfo RegionOf(CultureInfo culture) => culture.IsNeutralCulture || culture.Equals(CultureInfo.InvariantCulture) ? RegionInfo.CurrentRegion : new(culture.Name);

    public static Seq<Paper> Regional(RegionInfo region, double dpi = 300d)
        => (region.IsMetric
            ? Seq(SheetSize.Standard.A1, SheetSize.Standard.A2, SheetSize.Standard.A3)
            : Seq(SheetSize.Standard.ArchD, SheetSize.Standard.ArchC, SheetSize.Standard.ArchB, SheetSize.Standard.AnsiC))
            .Map(size => new Paper(size, SheetOrientation.Landscape, dpi));

    public Option<Factor> Aspect
        => this switch {
            Whole => None,
            Proportion ratio => Factor.Validated((float)ratio.Wide / ratio.Tall).ToOption(),
            Paper { Pixels: var pixels } => Factor.Validated((float)pixels.Width / pixels.Height).ToOption(),
        };

    public double AspectAt(Size view)
        => Aspect.Map(static factor => (double)(float)factor).IfNone(() => view is { Width: > 0, Height: > 0 } ? (double)view.Width / view.Height : 1d);

    public Option<UnitRect> Area(Size view)
        => Aspect.Filter(_ => view is { Width: > 0, Height: > 0 })
            .Map(wide => (float)wide * view.Height / view.Width)
            .Map(static across => across switch {
                > 1f => new Vector2(1f, 1f / across),
                _ => new Vector2(across, 1f),
            })
            .Map(static share => new UnitRect(UnitPoint.Clamped((Vector2.One - share) / 2f), UnitPoint.Clamped((Vector2.One + share) / 2f)));

    public UnitRect Resized(UnitRect prior, UnitRect moved, Size view) {
        Vector2 size = moved.High.Vector - moved.Low.Vector;
        return size.X * view.Width < 1f || size.Y * view.Height < 1f
            ? prior
            : Area(view)
                .Map(area => area.High.Vector - area.Low.Vector)
                .Map(span => span * float.Min(size.X / span.X, size.Y / span.Y))
                .Map(extent => prior.Low == moved.Low
                    ? new UnitRect(prior.Low, UnitPoint.Clamped(prior.Low.Vector + extent))
                    : new UnitRect(UnitPoint.Clamped(prior.High.Vector - extent), prior.High))
                .IfNone(moved);
    }
}

[SmartEnum]
internal sealed partial class ScopeKind {
    private static readonly Fin<PixelExtent> s_plot = PixelExtent.Validated(256, 256);

    internal const int ContourInterval = 2;

    public static AxisRange Stops { get; } = AxisRange.Validated(-8f, 6f).ThrowIfFail();

    public static readonly ScopeKind Histogram = new(static working => Scope.Histogram.Validated(112, Stops.Low, Stops.High, working).Map(static Scope (scope) => scope));
    public static readonly ScopeKind Waveform = new(static working => s_plot.Map(plot => (Scope)new Scope.Waveform(plot, working)));
    public static readonly ScopeKind Vectorscope = new(static _ => s_plot.Bind(static plot => Scope.Vectorscope.Validated(plot,
        YbrConfiguration.Rec709, magnification: 1f)).Map(static Scope (scope) => scope));
    public static readonly ScopeKind Chromaticity = new(static working => s_plot.Map(plot =>
        (Scope)new Scope.Chromaticity(plot, new ColorEncoding(working, new Transfer.Linear()))));

    [UseDelegateFromConstructor]
    public partial Fin<Scope> Scoped(Gamut working);
}
