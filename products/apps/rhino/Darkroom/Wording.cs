using System.Globalization;
using Darkroom.Grading;
using Darkroom.Looks;
using Darkroom.Output.Formats;
using Darkroom.Queue.Planning;
using Humanizer;
using Humanizer.Configuration;
using Humanizer.Localisation;
using NodaTime;
using NodaTime.Text;
using Rasm.Editing;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.Imaging;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Pixels;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Render;
using Rasm.RhinoCommon.UI;
using Rasm.Skia;
using Rhino;

namespace Darkroom;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Wording {
    private sealed record SettingWords(Effect Prior, QuantityFormat Format) : EffectReader<Option<string>> {
        public override Option<string> Read<T>(Effect<T> effect)
            => Prior is Effect<T> old
                ? Property.Derived<T>()
                    .Choose(property => property.Open(new ChangedSetting<T>(property, old.State, effect.State, Format)))
                    .Head
                : None;
    }

    private sealed record ChangedSetting<T>(Property<T> Property, T Prior, T Next, QuantityFormat Format)
        : IShapeReader<Option<string>> where T : class, IEffect<T> {
        public Option<string> Read<TValue>() where TValue : notnull
            => Property is Property<T, TValue> { Write.IsSome: true } setting && setting.Read(Prior) != setting.Read(Next)
                ? Some(setting.Said(Next, Format))
                : None;
    }

    public static Messages Catalog { get; } = Messages.Of(typeof(Wording).Assembly);

    public static string Write(CultureInfo culture, string key, params Seq<(string Name, MessageValue Value)> args) => Catalog.Write(culture, key, args);

    public static Option<string> OwnerName(RhinoDoc doc, Guid id)
        => Optional(doc.Objects.FindId(id)).Map(static item => Conversions.Present(item.Name).IfNone(() => item.ShortDescription(plural: false)))
            || Optional(doc.RenderMaterials.Find(id)).Map(static item => Conversions.Present(item.DisplayName).IfNone(() => item.Name));

    public static string Undo(EffectEdit edit, EffectChain before, RhinoDoc doc, QuantityFormat format)
        => edit switch {
            EffectEdit.Insert { Effect: var effect } => Write(format.Culture, "Undo.Effect.Added", ("name", effect.Kind.Name)),
            EffectEdit.Remove { Effect: var id } => Write(format.Culture, "Undo.Effect.Removed", ("name", Name(before, id, format.Culture))),
            EffectEdit.Move { Effect: var id } => Write(format.Culture, "Undo.Effect.Moved", ("name", Name(before, id, format.Culture))),
            EffectEdit.Replace { Effect: var effect } => before.Find(effect.Id)
                .Map(prior => Replaced(prior, effect, doc, format))
                .IfNone(() => Write(format.Culture, "Undo.Effect.Changed", ("name", effect.Kind.Name))),
        };

    public static string Undo(LookEdit edit, LookLibrary looks, CultureInfo culture)
        => edit switch {
            LookEdit.Saved { Look: var look } => Write(culture, "Undo.Look.Kept", ("name", look.Name)),
            LookEdit.Updated { Look: var id } => Write(culture, "Undo.Look.Updated", ("name", Name(looks, id, culture))),
            LookEdit.Arranged { Look: var id } => Write(culture, "Undo.Look.Arranged", ("name", Name(looks, id, culture))),
            LookEdit.Renamed { Name: var name } => Write(culture, "Undo.Look.Renamed", ("name", name)),
            LookEdit.Moved { Look: var id, Place: var place } => Write(culture, "Undo.Look.Moved", ("name", Name(looks, id, culture)), ("place", Place(place, culture))),
            LookEdit.Deleted { Look: var id } => Write(culture, "Undo.Look.Deleted", ("name", Name(looks, id, culture))),
        };

    public static string Undo(RenderQueue before, RenderQueue after, Option<EffectChain> stack, string fallback) {
        CultureInfo culture = LocalText.Culture;
        return before.Output != after.Output
            ? OutputUndo(before.Output.Primary, after.Output.Primary, stack.IfNone(EffectChain.Empty), fallback, culture)
            : before.Starts != after.Starts
                ? Write(culture, "Undo.Night.Start", ("start", StartText(after.Starts, culture)))
                : (after.Entries.Find(entry => !before.Entries.Exists(kept => kept.Id == entry.Id))
                        .Map(entry => Write(culture, "Undo.View.Added", ("view", entry.Label)))
                    || before.Entries.Find(entry => !after.Entries.Exists(kept => kept.Id == entry.Id))
                        .Map(entry => Write(culture, "Undo.View.Removed", ("view", entry.Label)))
                    || after.Entries.Find(entry => before.Entries.Exists(kept => kept.Id == entry.Id && kept.Active != entry.Active))
                        .Map(entry => Write(culture, entry.Active ? "Undo.View.On" : "Undo.View.Off", ("view", entry.Label))))
                    .IfNone(fallback);
    }

    public static string StartText(Option<LocalTime> at, CultureInfo culture)
        => at.Map(time => Write(culture, "Night.Start.At", ("clock", time.ToString("t", culture)))).IfNone(() => Write(culture, "Night.Start.Now"));

    public static string AppliedLook(string name, CultureInfo culture) => Write(culture, "Undo.Look.Applied", ("name", name));

    public static string Stage(EffectStage stage, CultureInfo culture)
        => Write(culture, stage.Map(sceneLight: "Picture.StageLight", formation: "Picture.StageFormation", display: "Picture.StagePrint"));

    public static string Place(LookPlace place, CultureInfo culture)
        => Write(culture, place.Map(included: "Place.Included", document: "Place.Document", library: "Place.Library", studio: "Place.Studio"));

    public static string Refusal(Error error, QuantityFormat format, CultureInfo culture)
        => error.FoldM(leaf => leaf switch {
            Fault<ImagingReason> { Reason: var reason, Subject: var subject } when reason == Some(ImagingReason.StageBorder) =>
                Seq(Write(culture, subject switch {
                    EffectStage stage when stage == EffectStage.Display => "Refusal.Stage.Print",
                    EffectStage stage when stage == EffectStage.Formation => "Refusal.Stage.Formation",
                    EffectStage stage when stage == EffectStage.SceneLight => "Refusal.Stage.Light",
                    _ => "Refusal.Stage.Border",
                })),
            Fault<RhinoReason> { Reason: var reason, Subject: string } when reason == Some(RhinoReason.Taken) => Seq(Write(culture, "Refusal.Look.Duplicate")),
            Fault<RhinoReason> { Reason: var reason } when reason == Some(RhinoReason.Unwritable) => Seq(Write(culture, "Refusal.Look.Included")),
            Fault<FinishingReason> { Reason: var reason } when reason == Some(FinishingReason.NoStudioFolder) => Seq(Write(culture, "Refusal.Look.NoStudio")),
            Fault<FinishingReason> { Reason: var reason, Subject: Guid look } when reason == Some(FinishingReason.MissingLook) =>
                Seq(Write(culture, "Refusal.Look.Missing", ("look", look.ToString("D", culture)))),
            Fault<SkiaReason> { Reason: var reason, Subject: var subject } when reason == Some(SkiaReason.Unfit) && subject is not null =>
                Seq(Write(culture, "Refusal.Drop.Unfit", ("file", string.Create(format.Culture, $"{subject}")))),
            _ => [],
        }).As().Head.IfNone(error.Message);

    public static DifferenceGain FilmGain(bool hovered)
        => hovered
            ? new DifferenceGain.Scaled(170f / byte.MaxValue, 4f, 60f, Quantile: 0.96f)
            : new DifferenceGain.Fixed(4f);

    public static string FilmCaption(Effect effect, Option<MeasuredValue.Reach> reach, bool hovered, CultureInfo culture)
        => (effect.On, reach, FilmGain(hovered)) switch {
            (false, _, _) => Write(culture, "Picture.FilmOff"),
            (_, _, _) when effect.Mix is 0f => Write(culture, "Picture.FilmMild"),
            (true, { IsSome: true } measured, _) when measured.Exists(static value => value.Quantile < 3f / byte.MaxValue) => Write(culture, "Picture.FilmMild"),
            (true, _, DifferenceGain.Fixed { Gain: var gain }) => Write(culture, "Picture.FilmShown", ("gain", gain)),
            (true, var measured, DifferenceGain.Scaled gain) => measured
                .Map(value => float.Clamp(float.Round(gain.Target / float.Max(value.Quantile, 1f / byte.MaxValue), MidpointRounding.ToEven), gain.Low, gain.High))
                .Map(shown => Write(culture, "Picture.FilmShown", ("gain", shown)))
                .IfNone(() => Write(culture, "Picture.FilmAdaptive")),
        };

    public static string LutOmitted(Seq<string> names, CultureInfo culture) => names.IsEmpty ? "" : Write(culture, "Files.LutOmitted", ("effects", FormatList(names, culture)));

    public static string FormatClock(Instant at, DateTimeZone zone, CultureInfo culture) => LocalTimePattern.Create("HH:mm", culture).Format(at.InZone(zone).TimeOfDay);

    public static string FormatSpan(NodaTime.Duration span, CultureInfo culture)
        => span < NodaTime.Duration.FromMinutes(1) ? Write(culture, "Span.UnderMinute")
            : span.ToTimeSpan().Humanize(precision: 2, culture: culture, maxUnit: TimeUnit.Hour, minUnit: TimeUnit.Minute);

    public static string PrintSize(System.Drawing.Size pixels, Option<PrintResolution> print, CultureInfo culture)
        => (from resolution in print
            from paper in resolution.Paper(pixels)
            let scale = RhinoMath.UnitScale(UnitSystem.Inches, resolution.Unit)
            select Write(culture, "Frame.PrintTag", ("w", pixels.Width), ("h", pixels.Height),
                ("printW", (paper.Width.Inches.ToDouble() * scale).ToString("0.0##", culture)), ("printH", (paper.Height.Inches.ToDouble() * scale).ToString("0.0##", culture)),
                ("unit", Rhino.UI.Localization.UnitSystemName(resolution.Unit, capitalize: false, singular: true, abbreviate: true)), ("dpi", resolution.PerInch)))
            .IfNone(() => Write(culture, "Frame.Pixels", ("w", pixels.Width), ("h", pixels.Height)));

    public static string FormatBytes(long bytes, CultureInfo culture) => bytes.Bytes().Humanize(culture);

    public static string FormatList(Seq<string> items, CultureInfo culture) => Configurator.CollectionFormatters.ResolveForCulture(culture).Humanize(items);

    private static string OutputUndo(OutputTarget prior, OutputTarget next, EffectChain stack, string fallback, CultureInfo culture)
        => prior.Format() != next.Format()
            ? Write(culture, "Undo.Files.Format", ("format", next.Title(culture)))
            : toSeq(prior.Omissions.SymmetricExcept(next.Omissions)).Head
                .Map(key => Write(culture, next.Omissions.Contains(key) ? "Undo.Files.OmitLayer" : "Undo.Files.IncludeLayer", ("layer", key.Title(stack, culture))))
                .IfNone(fallback);

    private static string Replaced(Effect prior, Effect next, RhinoDoc doc, QuantityFormat format) {
        CultureInfo culture = format.Culture;
        string name = next.Kind.Name;
        return (prior.On != next.On, prior.Where != next.Where, prior.Blend != next.Blend) switch {
            (true, _, _) => Write(culture, next.On ? "Undo.Effect.On" : "Undo.Effect.Off", ("name", name)),
            (_, true, _) => Write(culture, WherePhrase(next.Where), ("name", name), ("where", next.Where.Title(
                id => OwnerName(doc, id),
                length => format.Write(new Notation.Spatial(), (double)length.Meters), culture: Some(culture)))),
            (_, _, true) => Write(culture, "Undo.Effect.Blend", ("effect", name), ("blend", next.Blend.ToString())),
            _ => ChangedFile(prior, next).Map(path => Write(culture, "Undo.Effect.File", ("name", name), ("file", Path.GetFileName(path))))
                .IfNone(() => next.Read(new SettingWords(prior, format)).IfNone(() => Write(culture, "Undo.Effect.Changed", ("name", name)))),
        };
    }

    private static string WherePhrase(Coverage coverage)
        => coverage.Layers switch {
            [] or [{ Inverted: false, Source: CoverageSource.Objects or CoverageSource.Materials or CoverageSource.Image }, ..] => "Undo.Effect.WhereOn",
            [{ Source: CoverageSource.Light or CoverageSource.Color or CoverageSource.Shape or CoverageSource.Facing or CoverageSource.Subject or CoverageSource.Sky }, ..]
                or [{ Inverted: false, Source: CoverageSource.Peaks }, ..] => "Undo.Effect.WhereOn",
            _ => "Undo.Effect.Where",
        };

    private static Option<string> ChangedFile(Effect prior, Effect next) {
        EffectNeeds last = prior.Needs;
        EffectNeeds now = next.Needs;
        HashSet<string> priorFiles = toHashSet(last.Luts + last.Images);
        return (now.Luts + now.Images).Find(path => !priorFiles.Contains(path));
    }

    private static string Name(EffectChain stack, Guid id, CultureInfo culture) => stack.Find(id).Map(static effect => effect.Kind.Name).IfNone(() => id.ToString("D", culture));

    private static string Name(LookLibrary looks, Guid id, CultureInfo culture) => looks.Find(id).Map(static look => look.Name).IfNone(() => id.ToString("D", culture));
}
