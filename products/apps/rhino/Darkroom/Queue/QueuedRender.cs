using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using System.Linq.Expressions;
using System.Numerics;
using System.Text.Json.Serialization;
using Darkroom.Grading;
using Darkroom.Looks;
using Darkroom.Pictures;
using NodaTime;
using Rasm.Editing.Properties;
using Rasm.Editing.Values;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Skies;
using Rasm.RhinoCommon;
using Rasm.RhinoCommon.Display.Cameras;
using Rasm.RhinoCommon.Display.Viewport;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Documents.Views;
using Rasm.RhinoCommon.Imaging;
using Rasm.RhinoCommon.Render;
using Rasm.RhinoCommon.Render.Content;
using Rasm.RhinoCommon.Render.Frames;
using Rasm.RhinoCommon.Render.Lighting;
using Rhino;
using Rhino.Render;
using UnitsNet.Units;

namespace Darkroom.Queue;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record Clay([property: Range(0f, 1f)] float Albedo = 0.8f, [property: Range(0f, 1f)] float Roughness = 0.5f);

internal sealed record AnimationSeries(AnimationSequence Sequence, [property: Range(1d, 240d)] double Rate = 24d) {
    public Option<CameraView> Opening { get; init; }

    internal NodaTime.Duration Duration => NodaTime.Duration.FromSeconds(Count / Rate);

    internal bool Moves => Sequence.Kind is not AnimationKind.Sun;

    public int Count => Sequence.Count;

    public Option<SunWindow> Sun => Sequence.Kind is AnimationKind.Sun sun ? Some(sun.Window) : None;

    public AnimationSeries Sunned(SunWindow window)
        => Sequence.Kind is AnimationKind.Sun sun
            ? this with { Sequence = Sequence with { Kind = sun with { Window = window } } }
            : this;
}

internal sealed record QueuedRender([property: Key] Guid Id, RenderView View) {
    public Option<string> Name { get; init; }
    public Option<Guid> Look { get; init; }

    [Description("What a person graded this view to, in place of its look or of the document")]
    public Option<EffectChain> Grade { get; init; }

    public bool Active { get; init; } = true;
    public RenderSize Size { get; init; } = new();
    [JsonIgnore]
    public Option<PrintResolution> Print => Size.Print;
    public Option<RenderRegion> Region { get; init; }
    [Unit(RatioUnit.DecimalFraction)] public double Overscan { get; init; }
    public Option<Clay> Clay { get; init; }
    public Option<RenderQuality> Quality { get; init; }
    public Option<Guid> Environment { get; init; }
    public Option<LocalDateTime> Sun { get; init; }
    public Option<AnimationSeries> Series { get; init; }
    public Option<CameraFraming> Framing { get; init; }
    public Option<UnitRect> Subject { get; init; }
    public Option<Guid> SourceId { get; init; }

    internal QueuedRender RenderIdentity() => this with { Series = Series.Map(static series => series with { Sequence = series.Sequence.Canonical() }) };

    public int Frames => Series.Map(static series => series.Count).IfNone(1);

    [Description("Whether it prints with a grade of its own and not with the document's")]
    internal bool Graded => Look.IsSome || Grade.IsSome;

    internal Option<CameraView> Opening => Series.Filter(static series => series.Moves).Bind(static series => series.Opening);

    internal IO<CameraView> Camera(RhinoDoc doc)
        => Opening.Match(Some: IO.pure, None: () => SourceCamera(doc)).Bind(camera => IO.lift(Framed(camera)));

    internal IO<CameraView> SourceCamera(RhinoDoc doc)
        => View.Source switch {
            RenderSettings.RenderingSources.NamedView => CameraView.Read(doc, new NamedViewState(View.Name) { Id = SourceId }),
            RenderSettings.RenderingSources.SpecificViewport => SourceId.Match(Some: id => CameraView.Read(doc, id), None: () => View.Camera(doc)),
            RenderSettings.RenderingSources.ActiveViewport or RenderSettings.RenderingSources.SnapShot => View.Camera(doc),
        };

    private Fin<CameraView> Framed(CameraView camera)
        => Framing.Filter(framing => framing.Measure.Of(camera).IsSome)
            .Map(framing => OutputCamera(camera).Bind(framing.Apply)).IfNone(() => camera);

    internal IO<CameraView> Camera(RhinoDoc doc, int moment)
        => from opening in Camera(doc)
           from camera in Series.Filter(static series => series.Moves).Map(series =>
               Motion(doc, series, opening).Bind(motion => IO.lift(motion.Frame(moment)))).IfNone(() => IO.pure(opening))
           from sized in IO.lift(OutputCamera(camera))
           select sized;

    internal Fin<CameraView> OutputCamera(CameraView camera)
        => Size.Pixels.Match(Some: pixels => camera.Sized(pixels, Subject), None: () => camera);

    internal IO<UnitRect> SourceArea(RhinoDoc doc, UnitRect area)
        => from source in Opening.Match(Some: IO.pure, None: () => SourceCamera(doc))
           from shown in Camera(doc, 0)
           let share = new Vector2((float)(shown.Window.Width / source.Window.Width), (float)(shown.Window.Height / source.Window.Height))
           select new UnitRect(Within(area.Low, share), Within(area.High, share));

    private static UnitPoint Within(UnitPoint at, Vector2 share) => UnitPoint.Clamped(UnitPoint.Center.Vector + (at.Vector - UnitPoint.Center.Vector) * share);

    internal IO<CameraSequence> Motion(RhinoDoc doc, AnimationSeries series, CameraView opening)
        => from origin in IO.lift(series.Opening.Map(Framed).IfNone(() => opening))
           from motion in series.Sequence.Resolve(doc, series.Rate, origin)
           select series.Sequence.Kind is AnimationKind.Keyframes && Framing.IsSome ? motion.Map(Framed) : motion;

    private IO<CameraSequence> SizedMotion(RhinoDoc doc, AnimationSeries series, Option<CameraView> opening)
        => opening.Match(Some: IO.pure, None: () => Camera(doc)).Bind(camera => Motion(doc, series, camera))
            .Map(motion => motion.Map(OutputCamera));

    internal IO<Seq<JobFrame>> Moments(RhinoDoc doc, Option<CameraView> opening = default)
        => Series.Match(
            Some: series => series.Moves
                ? SizedMotion(doc, series, opening).Bind(static motion => IO.lift(JobFrame.Of(motion)))
                : Hours(doc, series),
            None: static () => IO.pure(Seq<JobFrame>()));

    [Description("Hours of a study of the sun, each under its own sky where one lights the model and this view has no environment of its own")]
    private IO<Seq<JobFrame>> Hours(RhinoDoc doc, AnimationSeries series)
        => JobFrame.Of(doc, series.Sequence, series.Rate).Bind(moments =>
            series.Sun.Filter(_ => Environment.IsNone).Map(window => SkyLighting.Through(doc, window, moments)).IfNone(() => IO.pure(moments)));

    internal IO<(JobFrame Moment, Option<CameraView> Previous)> PreviewMoment(RhinoDoc doc, int index, Option<CameraView> opening)
        => Series.Match(
            Some: series => series.Moves ?
                from motion in SizedMotion(doc, series, opening)
                from moment in IO.lift(JobFrame.At(motion, index))
                from previous in index is 0 ? IO.pure(moment.Camera) : IO.lift(motion.Frame(index - 1)).Map(Some)
                select (moment, previous)
                : from moments in Hours(doc, series)
                  from selected in IO.lift(moments.At(index).ToFin(Fault.Of(RhinoReason.OutOfRange, index)))
                  select (selected, Option<CameraView>.None),
            None: () => IO.pure((new JobFrame(), Option<CameraView>.None)));

    internal IO<RenderJob> JobFor(RhinoDoc doc)
        => from source in Source(doc)
           from environment in Environment.Traverse(id => Contents.Find<RenderEnvironment>(doc, id)).As()
           let resolved = this with { SourceId = None, View = source }
           from camera in Framing.IsSome || Subject.IsSome ? resolved.Camera(doc).Bind(framed => IO.lift(resolved.OutputCamera(framed))).Map(Some) : IO.pure(Option<CameraView>.None)
           from sky in Sun.IsSome && Environment.IsNone && Series.ForAll(static series => series.Moves) ? SkyLighting.Of(doc) : IO.pure(Option<Sky>.None)
           from memory in IO.lift(static () => GC.GetGCMemoryInfo().TotalAvailableMemoryBytes)
           select resolved.Job with {
               Camera = camera,
               Staged = sky.Map(weather => weather.Lighting(doc)).ToSeq(),
               Tiles = Conversions.Present((Region.IsNone || Size.Pixels.IsSome) && source.Source is not RenderSettings.RenderingSources.SnapShot,
                   PictureTiles.Within(memory / 4, GradedFrame.BytesPerPixel)),
           };

    internal IO<RenderView> Source(RhinoDoc doc)
        => SourceId.Match(Some: id => View.Source switch {
            RenderSettings.RenderingSources.NamedView => new NamedViewState(View.Name) { Id = id }.Read(doc, static row => IO.pure(RenderView.Named(row.Name))),
            RenderSettings.RenderingSources.SpecificViewport => Viewports.With(doc, id, static row => IO.pure(RenderView.Viewport(row.Viewport.Name))).OnMainThread,
            RenderSettings.RenderingSources.ActiveViewport or RenderSettings.RenderingSources.SnapShot => IO.pure(View),
        }, None: () => IO.pure(View));

    internal static IO<Option<Guid>> Identify(RhinoDoc doc, RenderView source)
        => (source.Source switch {
            RenderSettings.RenderingSources.NamedView => new NamedViewState(source.Name).Read(doc, static view => IO.pure(Conversions.Present(view.NamedViewId))),
            RenderSettings.RenderingSources.SpecificViewport => Viewports.With(doc, source.Target, static view => IO.pure(Conversions.Present(view.Viewport.Id))),
            RenderSettings.RenderingSources.ActiveViewport or RenderSettings.RenderingSources.SnapShot => IO.pure(Option<Guid>.None),
        }).OnMainThread;

    public RenderJob Job
        => new() {
            View = Some(View),
            Size = Some(Size),
            Region = Region,
            Overscan = Overscan,
            Settings = [
                ChannelRequest.Including(GradedFrame.CaptureChannels),
                .. Quality.Map(static quality => quality.Chosen).IfNone([]),
                .. Environment.Map(RenderEnvironments.Throughout).ToSeq(),
                .. Sun.Map(static local => RenderSettingsSource.Part(static settings => settings.Sun, SunSite.Shining(local))).ToSeq(),
            ],
            Materials = Clay.Map(static clay => MaterialOverride.Clay(clay.Albedo, clay.Roughness)).ToSeq(),
        };

    public string Label
        => Name.IfNone(() => View == RenderView.Active ? nameof(RenderView.Active) : View.Name);

    public Fin<EffectChain> Stack(LookLibrary looks, EffectChain documentStack) => looks.Resolve(Look, documentStack, Grade);

    [Description("This view in a look as it was saved, or without one in the grade of the document")]
    internal QueuedRender Wearing(Option<Guid> look) => this with { Look = look, Grade = None };

    [Description("This view in a grade of its own. One that is its look again is let go, so the view follows the look")]
    internal QueuedRender Regraded(DocumentGrade next, LookLibrary looks, EffectChain documentStack) {
        QueuedRender worn = Wearing(next.ActiveLook);
        return worn.Stack(looks, documentStack).ToOption() == Some(next.Stack) ? worn : worn with { Grade = Some(next.Stack) };
    }

    public Option<string> LookName(LookLibrary looks, Option<Guid> activeLook, EffectChain documentStack)
        => (Look.Bind(looks.FindStack) || activeLook.Bind(looks.FindStack) || looks.Matching(documentStack)).Map(static look => look.Name);

    [Description("What a proof is headed by: the view and its look")]
    internal Seq<string> Caption(LookLibrary looks, Option<Guid> activeLook, EffectChain documentStack) => [Label, .. LookName(looks, activeLook, documentStack).ToSeq()];

    [Description("This view once more in each proportion, with its longest side, its look and every setting")]
    internal Seq<QueuedRender> InFormats(System.Drawing.Size pixels, params Seq<FrameRatio> ratios) {
        System.Drawing.Size stated = Size.Pixels.IfNone(pixels);
        return ratios.Map(ratio => this with {
            Name = Some(Wording.Write(LocalText.Culture, "Views.FormatOf", ("view", Label), ("format", ratio.Title(LocalText.Culture)))),
            Size = Size with { Pixels = FrameRatio.Within(int.Max(stated.Width, stated.Height), ratio.AspectAt(stated)) },
        }).Strict();
    }

    [Description("What a view states in place of the document: whether it does, then every setting of it")]
    internal static Seq<Property<QueuedRender>> Stated<T>(Expression<Func<QueuedRender, Option<T>>> part, T initial) where T : notnull {
        Property<QueuedRender, Option<T>> own = Property.Of(part);
        Property<QueuedRender> stated = own.Mapped(static held => held.IsSome, enabled => Conversions.Present(enabled, initial));
        return stated.Cons(Property.Derived<T>().Map(setting => setting.Under(own.Inside())));
    }

    public static QueuedRender Of(RenderView view) => new(Guid.CreateVersion7(), view);
}
