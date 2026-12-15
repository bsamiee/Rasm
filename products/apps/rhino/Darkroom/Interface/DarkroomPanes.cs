using Darkroom.Queue;
using Rasm.Data.Records;
using Rasm.Imaging.Effects;
using Rasm.UI;
using Rasm.UI.Controls;
using Rasm.UI.Editing;
using Rasm.UI.Editing.Values;
using Rasm.UI.Interfaces;
using Rasm.UI.Layout;
using Rasm.UI.Media;
using Rasm.UI.Plotting;
using Rasm.UI.Styling;

namespace Darkroom.Interface;

// --- [COMPOSITION] ---------------------------------------------------------------------

internal static class DarkroomPanes {

    // --- [CONSTANTS]

    private static readonly UnitLine s_upright = new(new UnitPoint(Fraction.Half, Fraction.MinValue), new UnitPoint(Fraction.Half, Fraction.MaxValue));
    private static readonly Sizing s_frame = new Sizing.Fixed(new Metric.Points(64f));
    private static readonly Sizing s_half = new Sizing.Share(Fraction.Half);
    private static readonly Filter.Magnify s_magnify = new(Zoom: 8f, Inset: 1f);
    private const float LoupeSpan = 15f;

    // --- [TILES]

    public static Pane<DarkroomState> Tiles { get; } = new("Tiles", new Place.Beside(),
        new(Row.Run<DarkroomState>("Render", static room => FinSucc(QueueRun.Act(room.Document, new RunAct.Now(room.Now)))) with { Emphasis = Emphasis.Primary }),
        new(Tile(new PictureTool.Light(UnitPoint.Center)), Tile(new PictureTool.Strip(new TestStrip.Looks()))),
        new(Tile(new PictureTool.Compare(s_upright, new CompareSide.Plain())), Tile(new PictureTool.Stops()), Tile(new PictureTool.Frame(FrameRatio.Whole))),
        new(Row.Run<DarkroomState>("Bare", static room => FinSucc(DarkroomPanel.Interface.Show(room.Document).Bind(static shown => shown.Session.Show(static state => state with { Hidden = true })))))) {
        Arrangement = new Arrangement.Icons(),
        Tier = Tier.Strip,
    };

    public static Pane<DarkroomState> Pill { get; } = new("Pill", new Place.Beside(Some<Key>(new Key.Named(nameof(Tiles)))), [
        .. Group.Derived<PictureTool>().Map(static group => group.Under<DarkroomState>(static room => room.View.Tool, static (room, tool) => room.Tooled(Some(tool)))),
        new Group<DarkroomState>(Row.Change("Done", static (DarkroomState room) => room.Tooled(None)))]) {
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
                Face = static (room, step) => new Item<Effect>(EffectRows.Named(step.Kind)) {
                    Value = step.Kind.Main.Map(EffectRows.Valued),
                    Picture = Some<ItemPicture>(new ItemPicture.Live((room.Stack, step), size => RenderPicture.Of(room, room.Stack.Applied(new EffectEdit.Replace(step)), size))),
                },
            },
            LookRows.Save)) {
        Arrangement = new Arrangement.Frames { Height = s_frame },
        Tier = Tier.Strip,
    };

    public static Pane<DarkroomState> Views { get; } = new("Views", new Place.Floating(UnitPoint.Bottom) { Movable = true }, new Group<DarkroomState>(QueueRows.Entries)) {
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
        Shown = static room => room.View.Tool.Exists(static tool => tool is PictureTool.Stops { Levels: true }),
        Width = s_half,
    };

    public static Pane<DarkroomState> Legend { get; } = new("Legend", new Place.Floating(new UnitPoint(Fraction.MaxValue, Fraction.MinValue)) { Region = Region.Each },
        new Group<DarkroomState>(Row.Show<DarkroomState>("Stops", static room => Stops(room)
            .ToFin(Fault.Of(DarkroomReason.Missing, nameof(PictureTool.Stops)))
            .Bind(room.Picture.Legend)
            .Match(Succ: static axis => (View)new Rasm.UI.Plotting.Legend.Ramp(axis), Fail: static error => new View.Text(error.Message) { Role = TypeRole.Note })))) {
        Shown = static room => Stops(room).IsSome,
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
        Shown = static room => Stops(room).IsSome,
    };

    public static Pane<DarkroomState> Loupe { get; } = new("Loupe", new Place.Pointer(),
        new Group<DarkroomState>(new Display<DarkroomState>(static (room, spot) => spot.Bind(at => room.Picture.Frame.Map(frame => (View)new ImageView(room.Picture.Still) {
            Loupe = Lensed(at, frame.Extent.Width, frame.Extent.Height).Map(static lens => new Rasm.UI.Controls.Loupe(lens, s_magnify)),
        }))) { Name = nameof(Loupe) })) {
        Shown = static room => room.View.Loupe,
    };

    public static Pane<DarkroomState> Wall { get; } = new("Wall", new Place.Floating(UnitPoint.Center) { Region = Region.Active },
        new Group<DarkroomState>(Row.Choose("Mark", static (DarkroomState room) => room.Queue.Entries,
            static (room, entry) => room with {
                View = room.View with {
                    Entry = Some(entry.Id),
                    Marked = room.View.Marked.Contains(entry.Id) ? room.View.Marked.Remove(entry.Id) : room.View.Marked.Add(entry.Id),
                },
            }) with {
            Arrangement = new Arrangement.Gallery(),
            Face = static (room, entry) => new Item<QueuedRender>(entry.Label) {
                Note = room.View.Marked.Contains(entry.Id) ? Some(nameof(DarkroomView.Marked)) : None,
                Picture = Some<ItemPicture>(new ItemPicture.Live((room.Stack, entry), size => RenderPicture.Of(room, entry, size))),
            },
        })) {
        Shown = static room => room.View.Wall && room.Run.Work.Exists(static item => item.Status == WorkStatus.Completed),
        Tier = Tier.Card,
    };

    // --- [ROWS]

    private static Update<DarkroomState> Tile(PictureTool first)
        => Row.Change(first.GetType().Name, (DarkroomState room) => room.Tooled(room.View.Tool.Exists(held => held.GetType() == first.GetType()) switch {
            true => None,
            false => Some(first),
        }));

    private static Option<PictureTool.Stops> Stops(DarkroomState room)
        => room.View.Tool.Bind(static tool => tool switch {
            PictureTool.Stops stops => Some(stops),
            PictureTool.Light or PictureTool.Strip or PictureTool.Compare or PictureTool.Frame => None,
        });

    private static Option<UnitRect> Lensed(Spot spot, int width, int height)
        => (Fraction.Validated(spot.Share.X - LoupeSpan / width / 2f), Fraction.Validated(spot.Share.Y - LoupeSpan / height / 2f),
                Fraction.Validated(spot.Share.X + LoupeSpan / width / 2f), Fraction.Validated(spot.Share.Y + LoupeSpan / height / 2f))
            .Apply(static (left, top, right, bottom) => new UnitRect(new UnitPoint(left, top), new UnitPoint(right, bottom)))
            .As()
            .ToOption();
}
