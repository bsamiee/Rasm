using System.ComponentModel;
using System.Globalization;
using Darkroom.Grading;
using Darkroom.Looks;
using Darkroom.Output.Formats;
using Darkroom.Queue;
using Humanizer;
using Humanizer.Configuration;
using Humanizer.Localisation;
using NodaTime;
using NodaTime.Text;
using Rasm.Editing;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.Editing.Values;
using Rasm.Imaging;
using Rasm.Imaging.Analysis;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Files;
using Rasm.Imaging.Masks;
using Rasm.Imaging.Pixels;
using Rasm.RhinoCommon;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Settings;
using Rasm.RhinoCommon.Render;
using Rasm.Skia;
using Rhino;

namespace Darkroom;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Wording {
    private sealed record SettingWords(Effect Prior, QuantityFormat Format) : EffectReader<Option<string>> {
        public override Option<string> Read<T>(Effect<T> effect)
            => Prior is Effect<T> old
                ? Property.Derived(effect.State).Find(setting => !setting.Differences(old.State, effect.State).IsEmpty).Map(setting => setting.Said(effect.State, Format))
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

    public static string Undo(Look look, Option<Look> before, bool deleted, CultureInfo culture)
        => Write(culture, deleted ? "Undo.Look.Deleted" : before.Map(prior => (prior, look) switch {
            _ when !string.Equals(prior.Name, look.Name, StringComparison.Ordinal) => "Undo.Look.Renamed",
            _ when prior.Location != look.Location => "Undo.Look.Moved",
            (Look.Stack held, Look.Stack next) when held.Controls != next.Controls => "Undo.Look.Arranged",
            _ => "Undo.Look.Updated",
        }).IfNone("Undo.Look.Kept"), ("name", look.Name), ("place", Place(look.Location, culture)));

    public static string Undo(ViewList before, ViewList after, Option<EffectChain> stack, string fallback) {
        CultureInfo culture = LocalText.Culture;
        return before.Output != after.Output
            ? OutputUndo(before.Output.Primary, after.Output.Primary, stack.IfNone(EffectChain.Empty), fallback, culture)
            : before.Starts != after.Starts
                ? Write(culture, "Undo.Queue.Start", ("start", StartText(after.Starts, culture)))
                : (after.Entries.Find(entry => !before.Entries.Exists(kept => kept.Id == entry.Id))
                        .Map(entry => Write(culture, "Undo.View.Added", ("view", entry.Label)))
                    || before.Entries.Find(entry => !after.Entries.Exists(kept => kept.Id == entry.Id))
                        .Map(entry => Write(culture, "Undo.View.Removed", ("view", entry.Label)))
                    || after.Entries.Find(entry => before.Entries.Exists(kept => kept.Id == entry.Id && kept.Active != entry.Active))
                        .Map(entry => Write(culture, entry.Active ? "Undo.View.On" : "Undo.View.Off", ("view", entry.Label))))
                    .IfNone(fallback);
    }

    public static string StartText(Option<LocalTime> at, CultureInfo culture)
        => at.Map(time => Write(culture, "Queue.Start.At", ("clock", time.ToString("t", culture)))).IfNone(() => Write(culture, "Queue.Start.Now"));

    public static string Stage(EffectStage stage, CultureInfo culture)
        => Write(culture, stage.Map(sceneLight: "Picture.StageLight", formation: "Picture.StageFormation", display: "Picture.StagePrint"));

    public static string Place(Option<PresetLocation> location, CultureInfo culture)
        => Write(culture, location.Match(
            Some: static place => place switch {
                PresetLocation.Document => "Place.Document",
                PresetLocation.User => "Place.Library",
                PresetLocation.Shared => "Place.Studio",
            },
            None: static () => "Place.Included"));

    public static Error Reason(CultureInfo culture, string key) => Error.New(Write(culture, key));

    [Description("A refusal of typed text that shows how to write it")]
    public static Error Example(string example, Error reason) => Error.New(Write(LocalText.Culture, "Refusal.Written", ("example", example)), reason);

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
            ? new DifferenceGain(4f, 60f) { Target = 170f / byte.MaxValue }
            : DifferenceGain.Fixed(4f);

    public static string FilmCaption(Effect effect, Option<PictureDifference> reach, bool hovered, CultureInfo culture)
        => (effect.On, reach, FilmGain(hovered)) switch {
            (false, _, _) => Write(culture, "Picture.FilmOff"),
            (_, _, _) when effect.Mix.Value is 0f => Write(culture, "Picture.FilmMild"),
            (true, { IsSome: true } measured, _) when measured.Exists(static value => value.Quantile < 3f / byte.MaxValue) => Write(culture, "Picture.FilmMild"),
            (true, _, { Low: var low, High: var high }) when low == high => Write(culture, "Picture.FilmShown", ("gain", low)),
            (true, var measured, var gain) => measured
                .Map(value => Write(culture, "Picture.FilmShown", ("gain", gain.Of(value))))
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

    public static Seq<string> Light(FileMetadata file, CultureInfo culture) {
        return (from peak in file.Peak
                from average in file.Average
                select Write(culture, "Files.Light", ("peak", Nits(peak)), ("average", Nits(average)))).ToSeq()
            + file.Mastered.Map(display => Write(culture, "Files.GradedOn", ("peak", Nits(display.Peak)))).ToSeq();

        static double Nits(UnitsNet.Luminance level) => double.Round(level.Nits.ToDouble(), MidpointRounding.ToEven);
    }

    public static string FormatBytes(long bytes, CultureInfo culture) => bytes.Bytes().Humanize(culture);

    public static string FormatList(Seq<string> items, CultureInfo culture) => Configurator.CollectionFormatters.ResolveForCulture(culture).Humanize(items);

    private static string OutputUndo(OutputTarget prior, OutputTarget next, EffectChain stack, string fallback, CultureInfo culture)
        => prior.Format() != next.Format()
            ? Write(culture, "Undo.Files.Format", ("format", next.Title(culture)))
            : toSeq(prior.Omitted.SymmetricExcept(next.Omitted)).Head
                .Map(key => Write(culture, next.Omitted.Contains(key) ? "Undo.Files.OmitLayer" : "Undo.Files.IncludeLayer", ("layer", key.Title(stack, culture))))
                .IfNone(fallback);

    private static string Replaced(Effect prior, Effect next, RhinoDoc doc, QuantityFormat format) {
        CultureInfo culture = format.Culture;
        string name = next.Kind.Name;
        return (prior.On != next.On, prior.Where != next.Where, prior.Blend != next.Blend) switch {
            (true, _, _) => Write(culture, next.On ? "Undo.Effect.On" : "Undo.Effect.Off", ("name", name)),
            (_, true, _) => Write(culture, WherePhrase(next.Where), ("name", name), ("where", Where(next.Where, id => OwnerName(doc, id), format))),
            (_, _, true) => Write(culture, "Undo.Effect.Blend", ("effect", name), ("blend", next.Blend.ToString())),
            _ when prior.Logarithmic != next.Logarithmic => Write(culture, "Undo.Effect.Blend", ("effect", name),
                ("blend", Write(culture, next.Logarithmic ? "Picture.BlendInStops" : "Picture.BlendInLight"))),
            _ => ChangedFile(prior, next).Map(path => Write(culture, "Undo.Effect.File", ("name", name), ("file", Path.GetFileName(path))))
                .IfNone(() => next.Read(new SettingWords(prior, format)).IfNone(() => Write(culture, "Undo.Effect.Changed", ("name", name)))),
        };
    }

    // --- [COVERAGE]

    public static string Where(Coverage coverage, Func<Guid, Option<string>> owner, QuantityFormat format, bool brief = false)
        => coverage.Layers.Map(layer => (layer.Operation, Text: Phrase(layer, owner, format, brief))).Strict() switch {
            [] => brief ? "" : Write(format.Culture, "Where.Whole"),
            [var first, .. var rest] when brief => rest.Map(static layer => layer.Operation).Distinct().Fold(first.Text, (held, operation) =>
                Write(format.Culture, operation.Map(add: "Where.More", subtract: "Where.Exceptions", multiply: "Where.Part"), ("place", held))),
            [var first, .. var rest] => rest.Fold(first.Text, (held, layer) =>
                Write(format.Culture, layer.Operation.Map(add: "Where.And", subtract: "Where.Except", multiply: "Where.In"), ("place", held), ("next", layer.Text))),
        };

    private static string Phrase(CoverageLayer layer, Func<Guid, Option<string>> owner, QuantityFormat format, bool brief) {
        CultureInfo culture = format.Culture;
        return layer.Source switch {
            CoverageSource.Objects { Ids: var ids } => Named(Owners(ids, 2, "Where.Object", "Part.Objects")),
            CoverageSource.Materials { Ids: var ids } => Named(Owners(ids, 1, "Where.Material", "Part.Materials")),
            CoverageSource.Image { Path: var path } => Named(path.Map(static file => Path.GetFileNameWithoutExtension(file)).IfNone(() => Write(culture, "Where.Image"))),
            CoverageSource.Distance { Near: var near, Far: var far } => Span(near, far, 0d, layer.Inverted, ("Part.WithinDistance", "Part.BeyondDistance", "Vary.Range")),
            CoverageSource.Elevation { Low: var low, High: var high } => Span(low, high, double.NegativeInfinity, layer.Inverted, ("Where.Below", "Where.Above", "Where.Heights")),
            CoverageSource.Light { LuminanceRamp: true } => Either("Where.TowardShadows", "Where.TowardHighlights"),
            CoverageSource.Light { Levels: var levels } => (float.IsFinite(levels.Low), float.IsFinite(levels.High)) switch {
                (true, false) => Either("Where.Darker", "Where.Brighter"),
                (false, true) => Either("Where.Brighter", "Where.Darker"),
                _ => Either("Where.Ends", "Where.Midtones"),
            },
            CoverageSource.Color => Either("Where.OtherColors", "Where.OneColor"),
            CoverageSource.Ramp { Along: var along } => Write(culture, ((along.To.Vector - along.From.Vector) * (layer.Inverted ? -1f : 1f)) switch {
                var d when float.Abs(d.Y) >= float.Abs(d.X) => d.Y >= 0f ? "Where.TowardBottom" : "Where.TowardTop",
                { X: >= 0f } => "Where.TowardRight",
                _ => "Where.TowardLeft",
            }),
            CoverageSource.Shape { Region: var region } => Either("Where.Edges", region.Placement.Center == UnitPoint.Center ? "Where.Center" : "Where.Spot"),
            CoverageSource.Clouds or CoverageSource.Soil => Either("Where.BetweenPatches", "Where.Patches"),
            CoverageSource.Scattered => Either("Where.BetweenClusters", "Where.Clusters"),
            CoverageSource.Facing { Toward: var toward } => Write(culture, (layer.Inverted ? -toward.Z : toward.Z) switch {
                > 0f => "Where.Upward",
                < 0f => "Where.Downward",
                _ => "Where.Vertical",
            }),
            CoverageSource.Subject => Either("Where.Background", "Where.Subject"),
            CoverageSource.Sky => Either("Where.Ground", "Where.Sky"),
            CoverageSource.Peaks => Either("Where.OutsideHighlights", "Where.Highlights"),
            CoverageSource.Dust => Either("Where.BesideDust", "Where.Dust"),
            CoverageSource.Regions => Either("Where.BesideRegions", "Where.Regions"),
        };

        string Either(string inverted, string plain) => Write(culture, layer.Inverted ? inverted : plain);

        string Named(string name) => layer.Inverted ? Write(culture, "Where.Outside", ("name", name)) : brief ? Write(culture, "Where.On", ("name", name)) : name;

        string Owners(Seq<Guid> ids, int most, string unnamed, string counted) {
            Seq<Guid> owners = ids.Distinct().Strict();
            return owners.IsEmpty || (brief && owners.Count > most)
                ? Write(culture, counted, ("count", owners.Count))
                : FormatList([
                    .. owners.Take(2).Map(id => owner(id).Filter(static name => !string.IsNullOrWhiteSpace(name)).IfNone(() => Write(culture, unnamed))),
                    .. Conversions.Present(owners.Count > 2, Write(culture, "Where.Others", ("count", owners.Count - 2))).ToSeq(),
                ], culture);
        }

        string Span(UnitsNet.Length start, UnitsNet.Length end, double floor, bool inverted, (string Under, string Over, string Between) keys)
            => start > end ? Span(end, start, floor, !inverted, keys)
                : (start != end && start.Meters.ToDouble() <= floor, start == end || double.IsPositiveInfinity(end.Meters.ToDouble())) switch {
                    (true, _) => Reach(inverted ? keys.Over : keys.Under, end),
                    (_, true) => Reach(inverted ? keys.Under : keys.Over, start),
                    _ => Write(culture, keys.Between, ("low", Said(inverted ? end : start)), ("high", Said(inverted ? start : end))),
                };

        string Reach(string key, UnitsNet.Length at) => Write(culture, key, ("distance", Said(at)));

        string Said(UnitsNet.Length length) => format.Write(Scale.Length.Notation, length.Meters.ToDouble());
    }

    private static string WherePhrase(Coverage coverage)
        => coverage.Layers switch {
            [] or [{ Inverted: false, Source: CoverageSource.Objects or CoverageSource.Materials or CoverageSource.Image }, ..] => "Undo.Effect.WhereOn",
            [{ Source: CoverageSource.Light or CoverageSource.Color or CoverageSource.Shape or CoverageSource.Facing or CoverageSource.Subject or CoverageSource.Sky }, ..]
                or [{ Inverted: false, Source: CoverageSource.Peaks or CoverageSource.Dust or CoverageSource.Regions }, ..] => "Undo.Effect.WhereOn",
            _ => "Undo.Effect.Where",
        };

    private static Option<string> ChangedFile(Effect prior, Effect next) {
        EffectNeeds last = prior.Needs;
        EffectNeeds now = next.Needs;
        HashSet<string> priorFiles = toHashSet(last.Luts + last.Images);
        return (now.Luts + now.Images).Find(path => !priorFiles.Contains(path));
    }

    private static string Name(EffectChain stack, Guid id, CultureInfo culture) => stack.Find(id).Map(static effect => effect.Kind.Name).IfNone(() => id.ToString("D", culture));
}
