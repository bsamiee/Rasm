using System.ComponentModel.DataAnnotations;
using System.Drawing;
using System.Numerics;
using Darkroom.Looks;
using Darkroom.Queue;
using Rasm.Data.Files;
using Rasm.Data.Records;
using Rasm.Imaging.Color;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Pixels;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Render.Effects;
using Rasm.RhinoCommon.Render.Frames;
using Rasm.RhinoCommon.Render.Settings;
using Rasm.RhinoCommon.Viewport;
using Rasm.Traversals;
using Rasm.UI;
using Rasm.UI.Editing;
using Rasm.UI.Editing.Properties;
using Rasm.UI.Editing.Values;
using Rhino;
using Rhino.Display;
using Wacton.Unicolour;

namespace Darkroom.Interface;

// --- [MODELS] --------------------------------------------------------------------------

internal closed record PictureKind {
    internal sealed record Graded : PictureKind;
    internal sealed record Plain : PictureKind;
    internal sealed record Stops(float Low, float High) : PictureKind;
    internal sealed record Keyed(FrameKey Key, CompareSide Against) : PictureKind;
}

internal closed record PictureTool {
    internal sealed record Light(UnitPoint At) : PictureTool {
        public Option<PickKind> Picking { get; init; }
    }

    internal sealed record Strip(TestStrip Bands) : PictureTool;

    internal sealed record Compare(FrameKey By, CompareSide Against) : PictureTool;

    internal sealed record Stops(float Low = -16f, float High = 8f) : PictureTool {
        public bool Levels { get; init; } = true;
    }

    internal sealed record Frame(FrameRatio Ratio) : PictureTool {
        public bool SafeFrames { get; init; } = true;
    }
}

internal closed record CompareSide {
    internal sealed record Plain : CompareSide;
    internal sealed record Model(Guid Mode) : CompareSide;
    internal sealed record Channel(RenderChannel Source) : CompareSide;
}

internal closed record TestStrip {
    internal sealed record Values(Guid Effect) : TestStrip {
        [Range(2, 24)] public int Count { get; init; } = 5;
        public Fraction Span { get; init; } = Fraction.MaxValue;

        public Values Refined(float factor) => this with { Span = Fraction.Clamped((float)Span * factor) };

        public Seq<Effect> Steps(Effect effect) => effect.Kind.Main.Map(main => main.Open(new Narrowed(main, effect, this))).IfNone(() => effect.Kind.Around(effect, Count));
    }

    internal sealed record Looks : TestStrip;
    internal sealed record Family(EffectFamily Of) : TestStrip;
}

[SmartEnum]
internal sealed partial class FrameRatio {
    public static readonly FrameRatio Whole = new(None);
    public static readonly FrameRatio ThreeTwo = new(Factor.Validated(3f / 2f).ToOption());
    public static readonly FrameRatio SixteenNine = new(Factor.Validated(16f / 9f).ToOption());
    public static readonly FrameRatio TwoOne = new(Factor.Validated(2f).ToOption());
    public static readonly FrameRatio Square = new(Some(Factor.Unit));

    public Option<Factor> Aspect { get; }

    public Option<UnitRect> Area(Size view)
        => Aspect.Filter(_ => view is { Width: > 0, Height: > 0 })
            .Map(wide => (float)wide * view.Height / view.Width)
            .Map(static across => across switch {
                > 1f => new Vector2(1f, 1f / across),
                _ => new Vector2(across, 1f),
            })
            .Map(static share => new UnitRect(
                new UnitPoint(Fraction.Clamped((1f - share.X) / 2f), Fraction.Clamped((1f - share.Y) / 2f)),
                new UnitPoint(Fraction.Clamped((1f + share.X) / 2f), Fraction.Clamped((1f + share.Y) / 2f))));
}

internal closed record WallState {
    internal sealed record Open : WallState;
    internal sealed record Closed(Option<WorkId> Seen) : WallState;
}

[SmartEnum]
internal sealed partial class ScopeKind {
    private static readonly Fin<PixelExtent> s_plot = PixelExtent.Validated(256, 256);

    public static readonly ScopeKind Histogram = new(static working => Scope.Histogram.Validated(binsPerStop: 8, topStop: 8, working).Map(static scope => (Scope)scope));
    public static readonly ScopeKind Waveform = new(static working => s_plot.Map(plot => (Scope)new Scope.Waveform(plot, working)));
    public static readonly ScopeKind Vectorscope = new(static _ => s_plot.Bind(static plot => Scope.Vectorscope.Validated(plot, YbrConfiguration.Rec709, magnification: 1f)).Map(static scope => (Scope)scope));
    public static readonly ScopeKind Chromaticity = new(static working => s_plot.Map(plot => (Scope)new Scope.Chromaticity(plot, new ColorEncoding(working, new Transfer.Linear()))));

    [UseDelegateFromConstructor]
    public partial Fin<Scope> Scoped(Gamut working);
}

internal sealed record DarkroomView {
    public bool Picture { get; init; } = true;
    public bool Plain { get; init; }
    public bool Loupe { get; init; }
    public Option<PictureTool> Tool { get; init; }
    public Option<UnitRect> Region { get; init; }
    public bool Browser { get; init; }
    public bool Checks { get; init; }
    public WallState Wall { get; init; } = new WallState.Closed(None);
    public HashSet<Guid> Marked { get; init; }
    public ScopeKind Scope { get; init; } = ScopeKind.Histogram;
    public Option<Guid> Effect { get; init; }
    public Option<Guid> Entry { get; init; }
    public int Moment { get; init; }

    public Option<TTool> Held<TTool>() where TTool : PictureTool => Tool.Bind(static tool => tool is TTool held ? Some(held) : None);
}

internal sealed record DarkroomState(RhinoDoc Document, EffectChain Stack, LookLibrary Looks, RenderQueue Queue, RunReading Run, PictureReading Picture, DarkroomView View) {
    private static readonly FileExtension s_look = FileExtension.Create(".json");
    private static readonly Rasm.Data.StoreCodec<EffectChain> s_chain = EffectCatalog.Standard.Info;

    // --- [READINGS]

    public Option<Effect> Effect => View.Effect.Bind(Stack.Find);

    public Option<string> Named(Guid owner)
        => Optional(Document.Objects.FindId(owner)).Map(static found => found.Name ?? found.ShortDescription(plural: false))
            || Optional(Document.RenderMaterials.Find(owner)).Map(static found => found.DisplayName);

    public Option<QueuedRender> Chosen => View.Entry.Bind(id => Queue.Entries.Find(entry => entry.Id == id));

    public QueuedRender Now
        => View.Region.Fold(Chosen.IfNone(static () => QueuedRender.Of(new RenderView.Active())), static (entry, area) => entry with { Region = new RenderRegion.Share(area) });

    public PictureKind Shown
        => View.Plain switch {
            true => new PictureKind.Plain(),
            false => View.Tool.Bind(static Option<PictureKind> (tool) => tool switch {
                PictureTool.Stops { Low: var low, High: var high } => Some<PictureKind>(new PictureKind.Stops(low, high)),
                PictureTool.Compare { By: var key, Against: var against } => Some<PictureKind>(new PictureKind.Keyed(key, against)),
                PictureTool.Light or PictureTool.Strip or PictureTool.Frame => None,
            }).IfNone(static () => new PictureKind.Graded()),
        };

    public Option<SunWindow> Sun {
        get => Chosen.Bind(static entry => entry.Series).Bind(static series => series.Sun);
        init => Queue = Chosen.Match(Some: entry => Queue.Replaced(entry with { Series = entry.Series.Map(series => value.Fold(series, static (held, window) => held.Sunned(window))) }), None: Queue);
    }

    public bool Walled
        => (View.Wall, Run.Work.Filter(static item => item.Status is WorkStatus.Completed)) switch {
            (WallState.Open, _) => !Run.Kept.IsEmpty,
            (WallState.Closed { Seen: var seen }, { IsSome: true } done) => done.Map(static item => item.Id) != seen,
            (WallState.Closed, _) => false,
        };

    public DarkroomState Shut => this with { View = View with { Wall = new WallState.Closed(Run.Work.Map(static item => item.Id)) } };

    // --- [EDITS]

    public DarkroomState Tooled(Option<PictureTool> tool)
        => this with {
            View = View with {
                Tool = tool,
                Region = (View with { Tool = tool }).Held<PictureTool.Frame>().Match(
                    Some: frame => frame.Ratio.Area(Picture.Frame.Map(static graded => graded.Camera.Pixels).IfNone(Size.Empty)),
                    None: () => View.Region),
            },
        };

    public Fin<IO<Unit>> Taking(Seq<FilePath> files) => files.Traverse(Took).As().Map(static takes => takes.MapM(static take => take).Map(static _ => unit));

    private Fin<IO<Unit>> Took(FilePath file)
        => file.Extension.ToFin(Fault.Of(UIReason.Unfit, file)).Bind(extension => (
                Effect.Bind(effect => effect.Read(new FileSetting(file, extension))).Map(static EffectEdit (effect) => new EffectEdit.Replace(effect))
                || EffectCatalog.Standard.Kinds.Choose(kind => kind.First.Read(new FileSetting(file, extension))).Head
                    .Map(static EffectEdit (effect) => new EffectEdit.Insert(effect with { Id = Guid.CreateVersion7() })))
            .Map(edit => StackEffect.Of<DarkroomEffect>(Document).Write(new Commit<EffectChain>(nameof(Taking), stack => stack.Applied(edit))))
            .Match(
                Some: static write => Fin.Succ(write),
                None: () => (extension == s_look) switch {
                    true => Imported(file),
                    false => Fault.Of(UIReason.Unfit, file),
                }));

    private IO<Unit> Imported(FilePath file)
        => FilePublication.Read(file, s_chain)
            .Bind(read => IO.lift(read.ToFin(Fault.Of(UIReason.Unreadable, file))))
            .Bind(stack => LookLibrary.Of(Document).Write(new Commit<LookLibrary>(nameof(Taking), library => library.Applied(
                new LookEdit.Saved(new Darkroom.Looks.Look.Stack(Guid.CreateVersion7(), Path.GetFileNameWithoutExtension(file.To()), LookPlace.Document, stack))))));

    // --- [SOURCES]

    public static StateSource<DarkroomState> Of(RhinoDoc doc) => Of(doc, Moded(doc, StateSource.Held(new DarkroomView()), Atom(Option<(Guid Viewport, Guid Mode)>.None)));

    private static StateSource<DarkroomState> Of(RhinoDoc doc, StateSource<DarkroomView> view)
        => StateSource.Join(
            StateSource.Join(
                StateSource.Join(
                    StackEffect.Of<DarkroomEffect>(doc), LookLibrary.Of(doc), RenderQueue.Of(doc), view,
                    static (stack, looks, queue, shown) => (Stack: stack, Looks: looks, Queue: queue, View: shown),
                    static parts => parts),
                QueueRun.Reading.State(doc),
                static (parts, run) => (Parts: parts, Run: run),
                static held => held.Parts),
            PictureReading.Of(doc, view),
            (held, picture) => new DarkroomState(doc, held.Parts.Stack, held.Parts.Looks, held.Parts.Queue, held.Run, picture, held.Parts.View),
            static room => (Parts: (room.Stack, room.Looks, room.Queue, room.View), room.Run));

    private static StateSource<DarkroomView> Moded(RhinoDoc doc, StateSource<DarkroomView> view, Atom<Option<(Guid Viewport, Guid Mode)>> replaced)
        => view with {
            Write = commit =>
                from written in view.Write(commit)
                from shown in view.Read
                from held in replaced.ValueIO
                from moded in (shown.Head.Bind(static next => next.Held<PictureTool.Compare>()).Bind(static compare => compare.Against switch {
                    CompareSide.Model { Mode: var mode } => Some(mode),
                    CompareSide.Plain or CompareSide.Channel => None,
                }), held) switch {
                    ( { IsSome: true } wanted, _) => Viewports.Edit(doc, new ViewportSet.One(new ViewportTarget.Active()), viewport =>
                            from kept in replaced.SwapIO(prior => prior || Some((Viewport: viewport.Id, Mode: viewport.DisplayMode.Id)))
                            from shows in wanted.Traverse(mode => IO.lift(() => Displayed(viewport, mode))).As()
                            select unit,
                        new Redraw.AllViews()).Map(static _ => unit),
                    (_, { IsSome: true } kept) => kept.Traverse(prior => Viewports.Edit(doc, new ViewportSet.One(new ViewportTarget.Id(prior.Viewport)),
                            viewport => IO.lift(() => Displayed(viewport, prior.Mode)), new Redraw.AllViews())
                        .Bind(_ => replaced.SwapIO(static _ => None))).As().Map(static _ => unit),
                    _ => unitIO,
                }
                select unit,
        };

    private static Fin<Unit> Displayed(RhinoViewport viewport, Guid mode)
        => Optional(DisplayModeDescription.GetDisplayMode(mode)).ToFin(Fault.Of(UIReason.Missing, mode)).Map(found => ignore(viewport.DisplayMode = found));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

file sealed record Narrowed(Property<Effect> Main, Effect Effect, TestStrip.Values Strip) : IShapeReader<Seq<Effect>> {
    public Seq<Effect> Read<T>() where T : notnull => Spread((Property<Effect, T>)Main);

    private Seq<Effect> Spread<T>(Property<Effect, T> main) where T : notnull
        => main.Read(Effect).Bind(static value => Domain.Number(value))
            .Bind(center => main.Domain(Effect) switch {
                Domain<T>.Measured { Scale: { Low.At: > double.NegativeInfinity and var low, High.At: < double.PositiveInfinity and var high } scale } => Some<Domain<T>>(new Domain<T>.Measured(
                    scale.Within(double.Max(low, center - (high - low) * (float)Strip.Span / 2d), double.Min(high, center + (high - low) * (float)Strip.Span / 2d)))),
                Domain<T>.Measured or Domain<T>.Any or Domain<T>.Offered or Domain<T>.Text or Domain<T>.File => None,
            })
            .Map(domain => main with { Domain = _ => domain })
            .IfNone(main)
            .Across(Effect, Strip.Count);
}

file sealed record FileSetting(FilePath File, FileExtension Extension) : EffectReader<Option<Effect>> {
    public override Option<Effect> Read<T>(Effect<T> effect)
        => Property.Derived<T>()
            .Choose(property => property switch {
                Property<T, Option<string>> path when path.Domain(effect.State) is Domain<Option<string>>.File { Rules.Kinds: var kinds }
                    && kinds.Exists(kind => kind.Extensions.Exists(held => FileExtension.From(held).ToOption() == Some(Extension)))
                    => path.Write.Bind(write => write(effect.State, Some(File.To())).ToOption()),
                _ => None,
            })
            .Head
            .Map(Effect (state) => effect with { State = state });
}
