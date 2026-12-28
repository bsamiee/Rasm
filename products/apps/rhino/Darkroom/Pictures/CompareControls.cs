using System.Globalization;
using Darkroom.Styles;
using Rasm.RhinoCommon.Render.Frames;
using Rasm.RhinoCommon.Viewport;
using Rasm.Skia.Editing.Values;
using Rasm.Skia.Editing;
using Rasm.Skia.Interfaces;
using Rhino.Render;

namespace Darkroom.Pictures;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class CompareControls {
    internal static Option<string> ChannelName(RenderChannel channel, CultureInfo culture)
        => channel switch {
            RenderChannel.Standard { Channel: RenderWindow.StandardChannels.NormalXYZ } => Some(DarkroomWords.Write(culture, "Compare.Normal")),
            RenderChannel.Standard { Channel: RenderWindow.StandardChannels.ObjectIds } => Some(DarkroomWords.Write(culture, "Files.Layer.Objects")),
            RenderChannel.Standard { Channel: RenderWindow.StandardChannels.MaterialIds } => Some(DarkroomWords.Write(culture, "Files.Layer.Materials")),
            RenderChannel.Standard or RenderChannel.Custom => None,
        };

    internal static Seq<Row<DarkroomState>> Rows(DarkroomState room, PictureTool.Compare compare, Snapshot<DarkroomState> state) {
        CultureInfo culture = state.Format.Culture;
        string model = DarkroomWords.Write(culture, "Pill.Model");
        DarkroomState Adjust(DarkroomState held, Func<PictureTool.Compare, PictureTool.Compare> change)
            => held.View.Held<PictureTool.Compare>().Map(active => held.Tooled(Some<PictureTool>(change(active)))).IfNone(held);
        Row<DarkroomState> Sided(string name, CompareSide side)
            => Row.Change<DarkroomState>(name, held => Adjust(held, active => active with { Against = side })) with {
                Emphasis = side == compare.Against ? Emphasis.Primary : Emphasis.Standard,
            };
        Seq<RenderChannel> present = room.Picture.Frame.Map(static frame => frame.Channels).IfNone([]);
        Seq<Row<DarkroomState>> channels = present.Choose(channel =>
            ChannelName(channel, culture).Map(label => Sided(label, new CompareSide.Channel(channel))));
        Seq<(string Label, FrameKey Key)> axes = [
            ("Compare.LeftRight", compare.By is FrameKey.Line vertical && PictureTool.Compare.IsVertical(vertical) ? vertical : new FrameKey.Line(new UnitLine(UnitPoint.Bottom, UnitPoint.Top))),
            ("Compare.TopBottom", compare.By is FrameKey.Line horizontal && !PictureTool.Compare.IsVertical(horizontal)
                ? horizontal : new FrameKey.Line(new UnitLine(UnitPoint.Leading, UnitPoint.Trailing))),
            ("Pill.Light", compare.By is FrameKey.Light ? compare.By : new FrameKey.Light()),
            .. room.Picture.Frame.Bind(static frame => frame.DepthRange)
            .Map(depth => ("Pill.Distance", Key: compare.By is FrameKey.Distance ? compare.By
                : new FrameKey.Distance(room.Picture.Frame.Bind(frame => frame.DistanceAt(room.View.Spot))
                    .Filter(distance => distance >= depth.Near && distance <= depth.Far)
                    .IfNone(() => UnitsNet.Length.FromMeters((depth.Near.Meters + depth.Far.Meters) / 2d))))).ToSeq(),
        ];
        Seq<Row<DarkroomState>> dividers = axes.Map<Row<DarkroomState>>(choice => Row.Change<DarkroomState>(DarkroomWords.Write(culture, choice.Label),
            held => Adjust(held, active => active with { By = choice.Key })) with {
            Emphasis = choice.Key == compare.By ? Emphasis.Primary : Emphasis.Standard,
        });
        string method = DarkroomWords.Write(culture, axes.Find(choice => choice.Key == compare.By).Map(static choice => choice.Label)
            .IfNone("Compare.LeftRight"));
        string channelLabel = (compare.Against is CompareSide.Channel selectedChannel ? ChannelName(selectedChannel.Source, culture) : None)
            .IfNone(() => DarkroomWords.Write(culture, "Compare.Channels"));
        Seq<Row<DarkroomState>> looks = room.Looks.Stacks.Map(look => Sided(look.DisplayName(culture), new CompareSide.Look(look.Id)));
        return [
            DarkroomPanes.Said(DarkroomWords.Write(culture, "Pill.Compare")),
            Sided(DarkroomWords.Write(culture, "Pill.Render"), new CompareSide.Plain()),
            .. room.Picture.RegisteredPrevious.IsSome ? Seq(Sided(DarkroomWords.Write(culture, "Pill.Last"), new CompareSide.Prior())) : [],
            .. room.Picture.LiveViewport.Map<Row<DarkroomState>>(viewport => Row.Run<DarkroomState>(model, held =>
                from current in ViewportComparison.CurrentOf(held.Document, new ViewportTarget.Active())
                from selected in when(current.ViewportId == viewport, DarkroomState.Write(held.Document, view =>
                    Adjust(held with { View = view }, active => active with {
                        Against = new CompareSide.Model(current.Mode.Id, current.ViewportId),
                    }).View)).As()
                select unit) with {
                    Emphasis = compare.Against is CompareSide.Model ? Emphasis.Primary : Emphasis.Standard,
                }).ToSeq(),
            .. looks.IsEmpty ? [] : Seq<Row<DarkroomState>>(DarkroomPanes.MenuFor(new Key.Named(nameof(CompareSide.Look)),
                (compare.Against is CompareSide.Look look ? room.Looks.FindStack(look.Id).Map(held => held.DisplayName(culture)) : None)
                    .IfNone(() => DarkroomWords.Write(culture, "Strip.Looks")), looks, state)),
            .. channels.IsEmpty ? [] : Seq<Row<DarkroomState>>(DarkroomPanes.MenuFor(new Key.Named(nameof(RenderChannel)), channelLabel, channels, state)),
            DarkroomPanes.MenuFor(new Key.Named(nameof(FrameKey)), method, dividers, state),
            DarkroomPanes.Done(culture),
        ];
    }
}
