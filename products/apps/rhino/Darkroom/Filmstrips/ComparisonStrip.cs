using System.ComponentModel;
using System.Globalization;
using Darkroom.Grading;
using Darkroom.Looks;
using Darkroom.Pictures;
using Darkroom.Queue;
using Darkroom.Styles;
using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.Editing.Values;
using Rasm.Imaging.Color.Grading;
using Rasm.Imaging.Effects;
using Rasm.RhinoCommon;
using Rasm.RhinoCommon.Display.Cameras;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Imaging;
using Rasm.RhinoCommon.Panels;
using Rasm.RhinoCommon.Widgets;
using Rasm.RhinoCommon.Widgets.Interactions;
using Rasm.RhinoCommon.Widgets.Pictures;
using Rasm.Skia;
using Rasm.Skia.Controls.Forms;
using Rasm.Skia.Input;
using Rasm.Skia.Styling;
using Rasm.Traversals;
using Rhino;
using Wacton.Unicolour;

namespace Darkroom.Filmstrips;

// --- [TYPES] ---------------------------------------------------------------------------

internal closed record StripSource {
    internal sealed record Looks : StripSource;
    internal sealed record LookSettings(Guid Look) : StripSource;
    internal sealed record Family(EffectFamily Kind) : StripSource;
    internal sealed record Strengths(Guid Effect, Key Setting) : StripSource;
}

internal sealed record TestBand(Key Id, string Label, Fin<Option<EffectChain>> Grade, IO<Unit> Pick) {
    internal bool Current { get; init; }
    internal Option<Look.Stack> Look { get; init; }
    internal Option<EffectChain> Chain => Grade.ToOption().Flatten();
    internal Fin<IO<Unit>> Offered => Grade.Map(_ => Pick);
}

internal sealed record TestStrip(StripSource Source, int StepZoom = 0, Option<(Key Id, long Started)> Filling = default) {
    private static readonly Property<Effect, float> s_exposure = Effect.Setting(static (SceneExposure exposure) => exposure.Stops);
    private static readonly Seq<float> s_shares = [0f, 0.25f, 0.5f, 0.75f, 1f];

    internal Guid Session { get; } = Guid.CreateVersion7();
    public int Page { get; init; }
    [Description("View a picked look goes to, unset for the document")]
    public Option<Guid> Target { get; init; }
    internal ComparisonPage Comparison => new(Session, Page);

    internal int PageCount(Workspace workspace)
        => Source switch {
            StripSource.Looks => ComparisonPage.Count(workspace.Looks.Stacks.Count),
            StripSource.LookSettings selected => workspace.Looks.FindStack(selected.Look)
                .Map(look => ComparisonPage.Count(s_shares.Count + workspace.Looks.Variations(look).Count)).IfNone(1),
            StripSource.Family or StripSource.Strengths => 1,
        };

    internal static IO<Unit> Open(Workspace workspace, StripSource source, Option<Guid> look = default)
        => workspace.Write(live => live.Tooled(Some<PictureTool>(new PictureTool.Strip(new TestStrip(source) {
            Page = (source is StripSource.Looks ? look || live.WornLook : None).Bind(id => live.Looks.Stacks.Map(static (saved, index) => (saved.Id, Index: index)).Find(item => item.Id == id))
                .Map(static item => item.Index / ComparisonPage.Length).IfNone(0),
        }))));

    // --- [STEPS]

    public Fin<TestStrip> Zoom(Scale scale, int shift) {
        TestStrip next = this with { StepZoom = StepZoom + shift };
        return Step(scale) == next.Step(scale) ? Error.New(Wording.Write(LocalText.Culture,
            shift > 0 ? "Refusal.Strip.FullRange" : "Refusal.Strip.SmallestStep")) : next;
    }

    private double Step(Scale scale) {
        (double low, double high) = scale.Usual.IfNone((scale.Low.At, scale.High.At));
        double range = high - low;
        double divisions = Source is StripSource.Strengths { Setting: var setting } && setting == s_exposure.Key ? 16d : 9d;
        double initial = double.IsFinite(range) ? range / divisions : double.Max(scale.Step, 1d);
        return double.Min(double.Max(double.ScaleB(initial, StepZoom), double.Min(scale.Step, initial)), (scale.High.At - scale.Low.At) / 4d);
    }

    internal static Option<Property<Effect>> Strength(Effect effect, Key setting)
        => effect.Kind.Strength.Filter(main => main.Key == setting) || effect.Settings.Find(member => member.Key == setting);

    // --- [BANDS]

    public Seq<TestBand> Bands(Workspace workspace) {
        QuantityFormat format = RhinoQuantities.Of(workspace.Document);
        return Source switch {
            StripSource.Looks => LookBands(workspace, format.Culture),
            StripSource.LookSettings selected => workspace.Looks.FindStack(selected.Look).Map(look => SettingsBands(workspace, look, format)).IfNone([]),
            StripSource.Family family => Unchanged(workspace, new Key.Named(nameof(EffectChain)), Wording.Write(format.Culture, "Strip.AsItIs"))
                .Cons(EffectGallery.Available(workspace.Stack).Filter(kind => kind.Family == family.Kind).Choose(kind => workspace.Stack.TryInsert(kind.First).ToOption()
                    .Map(trial => new TestBand(new Key.Named(kind.Key), kind.Name, Some(trial.Stack), workspace.Apply(trial.Edit))))),
            StripSource.Strengths strengths => (from effect in workspace.Stack.Find(strengths.Effect)
                                                from property in Strength(effect, strengths.Setting)
                                                from scale in property.Measure(effect)
                                                let step = Step(scale)
                                                where double.IsFinite(step) && step > 0d
                                                from center in property.Number(effect)
                                                select Around(workspace, effect, property, format, scale, center, step)).IfNone([]),
        };
    }

    private Seq<TestBand> LookBands(Workspace workspace, CultureInfo culture)
        => new TestBand(new Key.Named(nameof(WorkspaceView.ModelReference)), Wording.Write(culture, "Strip.Model"), Option<EffectChain>.None, Referred(workspace, Some(workspace.Picture.SourceId))) {
            Current = workspace.ShowingModel,
        }.Cons(LooksFor(workspace, Target, ComparisonPage.Of(workspace.Looks.Stacks, Page), culture).Map(band => band with { Current = band.Current && !workspace.ShowingModel }));

    [Description("Looks a person chooses from for a view, or without one for the document. A chosen view with a grade of its own is the one, but over the sheet of every view. The grade of the document comes first where a view can follow it, and one that is no saved look has a band too")]
    internal static Seq<TestBand> LooksFor(Workspace workspace, Option<Guid> view, Seq<Look.Stack> looks, CultureInfo culture) {
        EffectChain document = workspace.Grade.Stack;
        Option<QueuedRender> target = view.Bind(id => workspace.Queue.Entries.Find(entry => entry.Id == id)) || workspace.Own.Filter(_ => !workspace.ShowsSheet);
        DocumentGrade graded = workspace.Grade.For(target, workspace.Looks);
        Option<Guid> worn = target.Exists(entry => !entry.Graded || entry.Stack(workspace.Looks, document).IsFail) ? None
            : workspace.Looks.LookOf(graded).Filter(look => look.Matches(graded.Stack)).Map(static look => look.Id);
        return target.Map(entry => new TestBand(new Key.Named(nameof(Workspace.Grade)), Wording.Write(culture, "Views.DocumentLook"), Some(document),
                ViewRows.Dressed(workspace, entry.Id, None) >> Referred(workspace, None)) { Current = !entry.Graded }).ToSeq()
            + Conversions.Present(worn.IsNone && target.ForAll(static entry => entry.Grade.IsSome), new TestBand(new Key.Named(nameof(Workspace.Stack)),
                Wording.Write(culture, graded.Stack == EffectChain.Empty ? "Light.AsRendered" : "Strip.Edits"), Some(graded.Stack), Referred(workspace, None)) { Current = true }).ToSeq()
            + looks.Map(look => new TestBand(PanelInterface.KeyOf(look.Id), look.DisplayName(culture), (worn == Some(look.Id) ? graded.Stack : workspace.Picture.Frame.Match(
                    Some: frame => LookLibrary.ForFrame(look, document, frame),
                    None: () => workspace.Looks.Resolve(Some(look.Id), document))).Map(Some),
                when(worn != Some(look.Id), target.Map(entry => ViewRows.Dressed(workspace, entry.Id, Some(look)))
                    .IfNone(() => LookLibrary.Apply(workspace.Document, look, everyView: true))).As() >> Referred(workspace, None)) {
                Look = Some(look), Current = worn == Some(look.Id),
            });
    }

    private static IO<Unit> Referred(Workspace workspace, Option<Guid> model) => Workspace.Write(workspace.Document, view => view with { ModelReference = model, Preview = None });

    private Seq<TestBand> SettingsBands(Workspace workspace, Look.Stack look, QuantityFormat format) {
        LookControls controls = workspace.Looks.Controls(look);
        bool worn = workspace.ActiveLook == Some(look.Id);
        EffectChain baseline = worn ? workspace.Stack : look.Effects;
        Property<EffectChain, float> strength = controls.Settings[0];
        return ComparisonPage.Of(s_shares.Map(share => At(strength, share, format.Write(Scale.Percent.Notation, share), Valued(share).Under(strength.Key)))
            + controls.Settings.Tail.Map(variation => At(variation, 1f, variation.Name, variation.Key)), Page);

        TestBand At(Property<EffectChain, float> setting, float value, string label, Key id) {
            Fin<EffectChain> grade = setting.Written(baseline, value);
            return new(id, label, grade.Map(Some), IO.lift(grade).Bind(stack =>
                DocumentGrade.Worked(workspace.Document).Write(new Commit<DocumentGrade>(label, _ => new DocumentGrade(stack, Some(look.Id)))))) {
                Current = worn && setting.Read(baseline).Exists(current => current == value),
            };
        }
    }

    private static Seq<TestBand> Around(Workspace workspace, Effect effect, Property<Effect> property, QuantityFormat format, Scale scale, double center, double step) {
        const int Count = 5;
        const int Intervals = Count - 1;
        double low = double.Clamp(center - Intervals * step / 2d, scale.Low.At, double.Max(scale.Low.At, scale.High.At - Intervals * step));
        int nearest = int.CreateSaturating(double.Round((center - low) / step, MidpointRounding.ToEven));
        Key subject = property.Key.Under(PanelInterface.KeyOf(effect.Id)).Under(new Key.Named(nameof(StripSource.Strengths)));
        TestBand baseline = effect.On ? Unchanged(workspace, Valued(center).Under(subject), property.Said(effect, format))
            : Unchanged(workspace, new Key.Named(nameof(Effect.On)).Under(subject), Wording.Write(format.Culture, "Strip.AsItIs"));
        Seq<TestBand> bands = toSeq(toSeq(Range(0, Count)).Choose(index => index == nearest && effect.On
            ? Some(baseline)
            : from changed in property.Changed(effect, _ => index == nearest ? center : low + index * step).Bind(static made => made.ToOption())
              let edit = new EffectEdit.Replace(changed with { On = true })
              from value in property.Number(edit.Effect)
              where !effect.On || !value.Equals(center)
              from result in workspace.Stack.Applied(edit).ToOption()
              select new TestBand(Valued(value).Under(subject), property.Said(edit.Effect, format), Some(result), workspace.Apply(edit))).DistinctBy(static band => band.Id)).Strict();
        return effect.On ? bands : baseline.Cons(bands);
    }

    private static TestBand Unchanged(Workspace workspace, Key id, string label) => new(id, label, Some(workspace.Stack), unitIO) { Current = true };

    private static Key Valued(double value) => new Key.Named(value.ToString("R", CultureInfo.InvariantCulture));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class ComparisonStrip {
    private static readonly Unicolour s_chosen = new("#FFCE8C");

    // --- [ROWS]

    public static Seq<Row<Workspace>> Rows(Workspace workspace, TestStrip strip, Snapshot<Workspace> state, SolvedTheme theme) {
        CultureInfo culture = state.Format.Culture;
        Seq<TestBand> bands = strip.Bands(workspace).Strict();
        (string title, Option<string> hint, Option<Scale> limits) = strip.Source switch {
            StripSource.Looks => (Wording.Write(culture, "Strip.RenderLooks"), Wording.Write(culture, "Strip.LooksHint"), None),
            StripSource.LookSettings selected => (workspace.Looks.FindStack(selected.Look).Map(look => look.DisplayName(culture))
                .IfNone(() => Wording.Write(culture, "Strip.RenderLooks")), None, None),
            StripSource.Family family => (family.Kind.Caption, Wording.Write(culture, "Strip.FamilyHint"), None),
            StripSource.Strengths strengths => (from effect in workspace.Stack.Find(strengths.Effect)
                                                from main in TestStrip.Strength(effect, strengths.Setting)
                                                let format = RhinoQuantities.Of(workspace.Document)
                                                let measured = MeasureStep(effect, main, bands, format)
                                                select (main.Said(effect, format),
                                                    measured.Map(step => Wording.Write(culture, "Strip.StepHint", ("step", step.Label))),
                                                    measured.Map(static step => step.Scale))).IfNone((Wording.Write(culture, "Strip.Steps"), None, None)),
        };
        int pages = strip.PageCount(workspace);
        return [
            .. Menu(title, state, Laid(workspace, strip, bands, theme.Motion).Bands, hint),
            .. workspace.Chosen.Filter(entry => strip.Source is StripSource.Looks && !entry.Graded).Map(entry => Row.Change(Wording.Write(culture, "Strip.ThisView", ("view", entry.Label)), (Workspace held) =>
                held.Tooled(Some<PictureTool>(new PictureTool.Strip(strip with { Target = Conversions.Present(strip.Target.IsNone, entry.Id) })))).Chosen(strip.Target.IsSome)).ToSeq(),
            .. Pages(culture, ComparisonPage.Clamped(strip.Page, pages), pages, (held, page) => held.Tooled(Some<PictureTool>(new PictureTool.Strip(strip with { Page = page })))),
            .. limits.ToSeq().Bind(scale => Seq(-1, 1).Map(shift => Row.Change(Wording.Write(culture, shift < 0 ? "Strip.Finer" : "Strip.Wider"),
                (Workspace held) => strip.Zoom(scale, shift).Map(next => held.Tooled(Some<PictureTool>(new PictureTool.Strip(next))))))),
            Row.Change(Wording.Write(culture, "Strip.Cancel"), static (Workspace held) => held.Tooled(None)),
        ];
    }

    public static Seq<Row<Workspace>> Rows(Workspace workspace, ViewportComparison styles, Snapshot<Workspace> state, MotionLevel motion) {
        CultureInfo culture = state.Format.Culture;
        string title = Wording.Write(culture, "Views.StyleCompareTitle");
        (Key scope, Seq<PictureBand> bands) = Laid(workspace, styles, motion);
        return [
            .. styles.Stands(workspace) ? Menu(title, state, bands) : [Overlays.Said(title, Wording.Write(culture, "Views.StyleCompareMoved"))],
            .. styles.Stands(workspace) && styles.Editing.IsNone ? Seq<Row<Workspace>>(Row.Run<Workspace>(Wording.Write(culture, "Style.Edit"), held => styles.Edit(held,
                state.Hovered.Bind(key => styles.Choices(held).Find(choice => PanelInterface.KeyOf(choice.Id).Under(scope) == key)).IfNone(styles.Current)))) : [],
            Row.Run<Workspace>(Wording.Write(culture, "Strip.RenderLooks"), static held => TestStrip.Open(held, new StripSource.Looks())),
            .. Pages(culture, styles.Page, styles.PageCount(workspace), (held, page) => held with { View = held.View with { ViewportComparison = Some(styles with { Page = page }) } }),
            Row.Run<Workspace>(Wording.Write(culture, "Strip.Cancel"), held => styles.Cancel(held.Document)),
        ];
    }

    private static Seq<Row<Workspace>> Pages(CultureInfo culture, int page, int pages, Func<Workspace, int, Workspace> turned)
        => pages <= 1 ? [] : [
            Row.Change(Wording.Write(culture, "Strip.PreviousPage"), (Workspace held) => turned(held, page - 1)) with { Shown = _ => page > 0 },
            Row.Show<Workspace>(nameof(Pages), _ => new View.Text(Wording.Write(culture, "Strip.Page", ("page", page + 1), ("pages", pages))) {
                Role = TypeRole.Value, Style = StyleRole.Caption, VerticalAlignment = Fraction.Half,
            }),
            Row.Change(Wording.Write(culture, "Strip.NextPage"), (Workspace held) => turned(held, page + 1)) with { Shown = _ => page + 1 < pages },
        ];

    private static Seq<Row<Workspace>> Menu(string title, Snapshot<Workspace> state, Seq<PictureBand> bands, Option<string> hint = default) {
        Option<string> detail = state.Hovered.Bind(key => bands.Find(band => band.Id == key)).Map(static band => band.Label)
            || bands.Find(static band => band.Current).Map(static band => band.Label) || hint;
        return [
            new Group<Workspace>(bands.Map<Row<Workspace>>((band, index) => (Row.Run<Workspace>(band.Label, _ => band.Pick) with { Key = band.Id })
                .Styled(keys: index < 9 && band.Pick.IsSucc ? Some<Shortcut>(new Shortcut.Pressed(ConsoleKey.D1 + index) { Modifiers = KeyModifiers.None }) : None)
                .Chosen(band.Current))) { Key = new Key.Named(nameof(ComparisonStrip)), Name = title, Folded = true },
            .. detail.Map<Row<Workspace>>(static said => Overlays.Said(said)).ToSeq(),
        ];
    }

    private static Option<(Scale Scale, string Label)> MeasureStep(Effect effect, Property<Effect> property, Seq<TestBand> bands, QuantityFormat format)
        => from scale in property.Measure(effect)
           from center in property.Number(effect)
           let values = toSeq(bands.Choose(band => band.Chain.Bind(chain => chain.Find(effect.Id)).Bind(property.Number)).Distinct().Order())
           let lower = values.Filter(value => value < center).Last.Map(value => center - value)
           let upper = values.Find(value => value > center).Map(value => value - center)
           let steps = (lower || upper).IfNone(scale.Step)
           select (scale, (from left in lower
                           from right in upper
                           where !left.Equals(right)
                           select string.Join(" / ", format.Write(scale.Notation, left), format.Write(scale.Notation, right)))
               .IfNone(() => format.Write(scale.Notation, steps)));

    // --- [BANDS]

    [Description("Grade of the band a person points at in the picture or among its buttons, or else of the one that is worn")]
    internal static Option<EffectChain> Pointed(Workspace workspace, TestStrip strip, Option<Key> hovered) {
        Key scope = Scope(strip.Comparison);
        Seq<TestBand> bands = strip.Bands(workspace).Strict();
        return (hovered.Bind(key => bands.Find(band => band.Id.Under(scope) == key)) || bands.Find(static band => band.Current)).Bind(static band => band.Chain);
    }

    public static Option<Widget> Shown(WidgetState<Workspace> workspace, ViewportComparison styles)
        => from camera in workspace.Value.Picture.Viewer.Filter(_ => styles.Stands(workspace.Value)).Map(static viewer => viewer.Camera)
           from theme in workspace.Theme
           from drawn in Drawn(workspace, camera, Laid(workspace.Value, styles, theme.Motion, Some(camera)), styles.Filling)
           select drawn;

    public static Option<Widget> Shown(WidgetState<Workspace> workspace, GradedFrame frame, TestStrip strip)
        => workspace.Theme.Bind(theme => Drawn(workspace, frame.Camera, Laid(workspace.Value, strip, strip.Bands(workspace.Value), theme.Motion, Some(frame.Camera)), strip.Filling));

    private static Option<Widget> Drawn(WidgetState<Workspace> workspace, CameraView camera, (Key Scope, Seq<PictureBand> Bands) laid, Option<(Key Id, long Started)> filling) {
        PictureReading picture = workspace.Value.Picture;
        return new PictureBands(laid.Scope, camera, laid.Bands) {
            Unavailable = (Wording.Write(LocalText.Culture, "Strip.Loading"), Wording.Write(LocalText.Culture, "Strip.Unavailable")),
            Filling = filling.Map(fill => fill.Id.Under(laid.Scope)),
            Over = from viewer in picture.Viewer
                   from tolerance in picture.Tolerance
                   select (viewer.Camera, tolerance),
            Chosen = Some(s_chosen),
        }.In(workspace);
    }

    private static (Key Scope, Seq<PictureBand> Bands) Laid(Workspace workspace, ViewportComparison styles, MotionLevel motion, Option<CameraView> camera = default) {
        Key scope = Scope(new ComparisonPage(styles.Session.IfNone(styles.ViewportId), styles.Page));
        return (scope, styles.Choices(workspace).Map(choice => new PictureBand(PanelInterface.KeyOf(choice.Id).Under(scope), choice.Name,
            workspace.View.ViewportComparison.IsSome ? Pick(workspace, styles, choice, motion) : styles.Apply(workspace, choice)) {
            Current = choice.Id == styles.Current.Id,
            Picture = camera.Filter(_ => choice.Id != styles.Current.Id).Map(seen =>
                new CameraPicture(seen, choice.Id, (seen, workspace.Picture.SceneStamp, styles.Appearance(choice)),
                    size => RenderPicture.Styled(workspace, seen, styles, choice, size)) {
                    Projection = new PictureProjection.Matched(Some(styles.ViewportId)),
                    FrameGroup = styles.Session.Map<object>(static id => id),
                }),
        }).Strict());
    }

    private static (Key Scope, Seq<PictureBand> Bands) Laid(Workspace workspace, TestStrip strip, Seq<TestBand> bands, MotionLevel motion, Option<CameraView> camera = default) {
        Key scope = Scope(strip.Comparison);
        return (scope, bands.Map(band => new PictureBand(band.Id.Under(scope), band.Label, band.Grade.Map(_ => Pick(workspace.Document, strip, band, motion))) {
            Current = band.Current,
            Picture = from seen in camera
                      from stack in band.Chain
                      from frame in workspace.Picture.Frame
                      select new CameraPicture(seen, band.Id, (frame, workspace.Picture.Revision, stack),
                          size => RenderPicture.Slice(workspace, frame, stack, strip.Comparison, size)) {
                          FrameGroup = Some<object>(strip.Session),
                      },
        }).Strict());
    }

    private static Key Scope(ComparisonPage page) => new Key.Ordinal((uint)page.Index).Under(PanelInterface.KeyOf(page.Session));

    // --- [PICKS]

    private static IO<Unit> Pick(Workspace workspace, ViewportComparison styles, ViewportStyleChoice choice, MotionLevel motion)
        => Filled(workspace.Document, motion, PanelInterface.KeyOf(choice.Id),
            view => view.ViewportComparison.Filter(held => held.Session == styles.Session).Bind(static held => held.Filling),
            (view, filling) => view with { ViewportComparison = view.ViewportComparison.Map(held => held.Session == styles.Session ? held with { Filling = filling } : held) },
            view => view.ViewportComparison.Map(held => held.Apply(workspace with { View = view }, choice)).IfNone(unitIO));

    private static IO<Unit> Pick(RhinoDoc doc, TestStrip strip, TestBand band, MotionLevel motion) {
        return Filled(doc, motion, band.Id, view => Laying(view).Bind(static held => held.Filling),
            (view, filling) => Laying(view).Map(held => view with { Tool = filling.Map<PictureTool>(fill => new PictureTool.Strip(held with { Filling = Some(fill) })) }).IfNone(view),
            _ => Workspace.Read(doc).Bind(state => strip.Bands(state).Find(held => held.Id == band.Id && held.Grade == band.Grade)
                .Map(static held => IO.lift(held.Offered).Bind(static pick => pick)).IfNone(unitIO)));

        Option<TestStrip> Laying(WorkspaceView view) => view.Held<PictureTool.Strip>().Map(static tool => tool.Bands).Filter(held => held.Session == strip.Session);
    }

    private static IO<Unit> Filled(RhinoDoc doc, MotionLevel motion, Key band, Func<WorkspaceView, Option<(Key Id, long Started)>> read,
        Func<WorkspaceView, Option<(Key Id, long Started)>, WorkspaceView> write, Func<WorkspaceView, IO<Unit>> pick)
        => IO.lift(DarkroomPlugIn.Clock.GetTimestamp).Bind(start => {
            Option<(Key Id, long Started)> filling = Some((band, start));
            return (from begun in Workspace.Write(doc, view => write(view, filling))
                    from waited in PictureBands.Filled(DarkroomPlugIn.Clock, motion)
                    from views in Workspace.ViewOf(doc).Read
                    from picked in views.Head.Filter(view => read(view) == filling).Map(pick).IfNone(unitIO)
                    select picked).Ensuring(Workspace.Write(doc, view => read(view) == filling ? write(view, None) : view));
        }).OnMainThread;
}
