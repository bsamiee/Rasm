using Darkroom.Queue;
using Rasm.Imaging.Effects;
using Rasm.RhinoCommon.Render.Frames;
using Rasm.UI;
using Rasm.UI.Controls;
using Rasm.UI.Editing;
using Rasm.UI.Editing.Properties;
using Rasm.UI.Editing.Quantities;
using Rasm.UI.Editing.Values;
using Rasm.UI.Interfaces;
using Rasm.UI.Layout;
using Rasm.UI.Plotting;
using Rasm.UI.Styling;

namespace Darkroom.Interface;

// --- [COMPOSITION] ---------------------------------------------------------------------

internal static class DarkroomPanes {

    // --- [CONSTANTS]

    private static readonly Sizing s_frame = new Sizing.Fixed(new Metric.Points(64f));
    private static readonly Rasm.UI.Media.Filter.Magnify s_magnify = new(Zoom: 8f, Inset: 1f);
    private const float LoupeSpan = 15f;

    // --- [TILES]

    public static Pane<DarkroomState> Tiles { get; } = new("Tiles", new Place.Beside(),
        new(Row.Run<DarkroomState>("Render", static room => QueueRun.Act(room.Document, new RunAct.Now(room.Now))) with { Emphasis = Emphasis.Primary }),
        new(Tile(nameof(PictureTool.Light), new PictureTool.Light(UnitPoint.Center)), Tile(nameof(PictureTool.Strip), new PictureTool.Strip(new TestStrip.Looks()))),
        new(
            Tile(nameof(PictureTool.Compare), new PictureTool.Compare(new FrameKey.Line(new UnitLine(new UnitPoint(Fraction.Half, Fraction.MinValue), new UnitPoint(Fraction.Half, Fraction.MaxValue))), new CompareSide.Plain())),
            Tile(nameof(PictureTool.Stops), new PictureTool.Stops()),
            Tile(nameof(PictureTool.Frame), new PictureTool.Frame(FrameRatio.Whole))),
        new(
            Row.Change("Print", static (DarkroomState room) => room.Walled switch {
                true => room.Shut,
                false => room with { View = room.View with { Wall = new WallState.Open() } },
            }) with { Shown = static room => !room.Run.Kept.IsEmpty },
            Row.Run<DarkroomState>("Bare", static room => DarkroomPanel.Interface.Show(room.Document).Bind(static shown => shown.Session.Show(static state => state with { Hidden = true }))))) {
        Arrangement = new Arrangement.Icons(),
        Tier = Tier.Strip,
    };

    public static Pane<DarkroomState> Pill { get; } = new("Pill", new Place.Beside(Some<Key>(new Key.Named(nameof(Tiles)))), [
        .. Group.Derived<PictureTool>().Map(static group => group.Under<DarkroomState>(static room => room.View.Tool, static (room, tool) => room.Tooled(Some(tool)))),
        new Group<DarkroomState>(
            Row.Change("Finer", static (DarkroomState room) => Refined(room, 0.5f)),
            Row.Change("Wider", static (DarkroomState room) => Refined(room, 2f))) {
            Shown = static room => room.View.Held<PictureTool.Strip>().Exists(static strip => strip.Bands is TestStrip.Values),
        },
        new Group<DarkroomState>(
            Row.Change("Clear region", static (DarkroomState room) => room with { View = room.View with { Region = None } }) with { Shown = static room => room.View.Region.IsSome },
            Row.Change("Done", static (DarkroomState room) => room.Tooled(None)))]) {
        Arrangement = new Arrangement.Line(),
        Tier = Tier.Strip,
        Shown = static room => room.View.Tool.IsSome,
    };

    // --- [STRIPS]

    public static Pane<DarkroomState> Film { get; } = new("Film", new Place.Floating(UnitPoint.Bottom) { Movable = true },
        new Group<DarkroomState>(
            Row.Change("Strip", static (DarkroomState room) => room.Tooled(Some<PictureTool>(new PictureTool.Strip(room.Effect
                .Map(static effect => (TestStrip)new TestStrip.Values(effect.Id))
                .IfNone(static () => new TestStrip.Looks()))))),
            LookRows.Apply with { Shown = static room => room.Effect.IsNone },
            Row.Choose("Steps", static (DarkroomState room) => room.Effect.Map(static effect => effect.Kind.Around(effect, 5)).IfNone(Seq<Effect>()),
                static (room, step) => room.Stack.Applied(new EffectEdit.Replace(step)).Map(stack => room with { Stack = stack })) with {
                Shown = static room => room.Effect.IsSome,
                Arrangement = new Arrangement.Frames { Height = s_frame },
                Face = static (room, step) => new Item<Effect>(step.Kind.Name) {
                    Value = step.Kind.Main.Map(EffectRows.Valued),
                    Picture = Some<ItemPicture>(new ItemPicture.Live((room.Stack, step), size => RenderPicture.Of(room, room.Stack.Applied(new EffectEdit.Replace(step)), size))),
                },
            },
            LookRows.Save)) {
        Tools = ["Picture"],
        Arrangement = new Arrangement.Frames { Height = s_frame },
        Tier = Tier.Strip,
    };

    public static Pane<DarkroomState> Views { get; } = new("Views", new Place.Floating(UnitPoint.Bottom) { Movable = true }, new Group<DarkroomState>(
        QueueRows.Entries,
        new Field<DarkroomState, int>(Property.Of(static (DarkroomState room) => room.View.Moment) with {
            Domain = static room => new Domain<int>.Measured(Scale.Count.Within(0d, room.Chosen.Map(static entry => entry.Frames - 1).IfNone(0))),
        }) with {
            Shown = static room => room.Chosen.Exists(static entry => entry.Series.IsSome),
        })) {
        Tools = ["Views"],
        Arrangement = new Arrangement.Frames { Height = s_frame },
        Tier = Tier.Strip,
    };

    // --- [READINGS]

    public static Pane<DarkroomState> Levels { get; } = new("Levels", new Place.Beside(),
        new(Row.Of(static (DarkroomState room) => room.View.Scope), Row.Show<DarkroomState>("Scope", static room => room.Picture.Drawn(room.View.Scope))),
        new(Row.Show<DarkroomState>("Response", static room => Charts.Line(("Film", room.Picture.Response)))),
        new(
            Row.Of(static (DarkroomState room) => room.Picture.Brightness),
            Row.Of(static (DarkroomState room) => room.Picture.Contrast),
            Row.Of(static (DarkroomState room) => room.Picture.Clipped)) { Arrangement = new Arrangement.Line() }) {
        Shown = static room => room.View.Held<PictureTool.Stops>().Exists(static stops => stops.Levels),
        Width = new Sizing.Share(Fraction.Half),
    };

    public static Pane<DarkroomState> Legend { get; } = new("Legend", new Place.Floating(new UnitPoint(Fraction.MaxValue, Fraction.MinValue)) { Region = Region.Each },
        new Group<DarkroomState>(new Display<DarkroomState>(static (room, _) => room.Picture.Legend.Map(static View (axis) => new Rasm.UI.Plotting.Legend.Ramp(axis))) {
            Name = nameof(PictureTool.Stops),
        })) {
        Shown = static room => room.Picture.Legend.IsSome,
        Captured = true,
    };

    public static Pane<DarkroomState> Reading { get; } = new("Reading", new Place.Pointer(),
        new Group<DarkroomState>(
            Row.At<DarkroomState, Wacton.Unicolour.Unicolour>("Color", static (room, spot) => room.Picture.At(spot).Map(static sample => sample.Color)),
            Row.At<DarkroomState, float>("Stops", static (room, spot) => room.Picture.At(spot).Map(static sample => sample.Stops)),
            Row.At<DarkroomState, UnitsNet.Length>("Distance", static (room, spot) => room.Picture.At(spot).Bind(static sample => sample.Distance), Rasm.UI.Editing.Quantities.Scale.Length),
            Row.At<DarkroomState, string>("Object", static (room, spot) => room.Picture.At(spot).Bind(static sample => sample.Object)
                .Bind(id => Optional(room.Document.Objects.FindId(id))).Map(static found => found.Name ?? found.ShortDescription(plural: false))),
            Row.At<DarkroomState, string>("Material", static (room, spot) => room.Picture.At(spot).Bind(static sample => sample.Material)
                .Bind(id => Optional(room.Document.RenderMaterials.Find(id))).Map(static found => found.DisplayName)))) {
        Shown = static room => room.View.Held<PictureTool.Stops>().IsSome,
    };

    public static Pane<DarkroomState> Loupe { get; } = new("Loupe", new Place.Pointer(),
        new Group<DarkroomState>(new Display<DarkroomState>(static (room, spot) => spot.Bind(at => room.Picture.Frame.Map(frame => (View)new ImageView(room.Picture.Still) {
            Loupe = Lensed(at, frame.Extent.Width, frame.Extent.Height).Map(static lens => new Rasm.UI.Controls.Loupe(lens, s_magnify)),
        }))) { Name = nameof(Loupe) })) {
        Shown = static room => room.View.Loupe,
    };

    public static Pane<DarkroomState> Wall { get; } = new("Wall", new Place.Floating(UnitPoint.Center) { Region = Region.Active },
        new Group<DarkroomState>(
            Row.Choose("Mark", static (DarkroomState room) => room.Queue.Entries.Filter(entry => room.Run.Kept.Exists(id => id == entry.Id)),
                static (room, entry) => room with {
                    View = room.View with {
                        Entry = Some(entry.Id),
                        Marked = room.View.Marked.Contains(entry.Id) ? room.View.Marked.Remove(entry.Id) : room.View.Marked.Add(entry.Id),
                    },
                }) with {
                Arrangement = new Arrangement.Gallery(),
                Face = static (room, entry) => new Item<QueuedRender>(entry.Label) {
                    Note = room.View.Marked.Contains(entry.Id) ? Some(nameof(DarkroomView.Marked)) : None,
                    Picture = Some<ItemPicture>(new ItemPicture.Live((room.Stack, entry, room.Run.Kept), size => RenderPicture.Of(room, entry, size))),
                },
            },
            OutputRows.Marked,
            Row.Change("Done", static (DarkroomState room) => room.Shut))) {
        Shown = static room => room.Walled,
        Tier = Tier.Card,
    };

    // --- [ROWS]

    private static Update<DarkroomState> Tile<TTool>(string name, TTool first) where TTool : PictureTool
        => Row.Change(name, (DarkroomState room) => room.Tooled(room.View.Held<TTool>().IsSome switch {
            true => None,
            false => Some<PictureTool>(first),
        }));

    private static DarkroomState Refined(DarkroomState room, float factor)
        => room.Tooled(room.View.Held<PictureTool.Strip>().Map(PictureTool (strip) => strip with {
            Bands = strip.Bands switch {
                TestStrip.Values values => values.Refined(factor),
                TestStrip.Looks or TestStrip.Family => strip.Bands,
            },
        }));

    private static Option<UnitRect> Lensed(Spot spot, int width, int height)
        => (Fraction.Validated(spot.Share.X - LoupeSpan / width / 2f), Fraction.Validated(spot.Share.Y - LoupeSpan / height / 2f),
                Fraction.Validated(spot.Share.X + LoupeSpan / width / 2f), Fraction.Validated(spot.Share.Y + LoupeSpan / height / 2f))
            .Apply(static (left, top, right, bottom) => new UnitRect(new UnitPoint(left, top), new UnitPoint(right, bottom)))
            .As()
            .ToOption();
}
