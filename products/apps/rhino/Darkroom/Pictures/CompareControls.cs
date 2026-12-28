using System.Globalization;
using Darkroom.Styles;
using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Values;
using Rasm.RhinoCommon.Render.Frames;
using Rasm.RhinoCommon.Viewport;
using Rasm.RhinoCommon.Widgets.Pictures;
using Rhino.Render;

namespace Darkroom.Pictures;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class CompareControls {
    internal static Option<string> ChannelName(RenderChannel channel, CultureInfo culture)
        => channel switch {
            RenderChannel.Standard { Channel: RenderWindow.StandardChannels.NormalXYZ } => Some(Wording.Write(culture, "Compare.Normal")),
            RenderChannel.Standard { Channel: RenderWindow.StandardChannels.ObjectIds } => Some(Wording.Write(culture, "Files.Layer.Objects")),
            RenderChannel.Standard { Channel: RenderWindow.StandardChannels.MaterialIds } => Some(Wording.Write(culture, "Files.Layer.Materials")),
            RenderChannel.Standard or RenderChannel.Custom => None,
        };

    internal static Seq<Row<Workspace>> Rows(Workspace workspace, PictureTool.Compare compare, CultureInfo culture) {
        string model = Wording.Write(culture, "Pill.Model");
        Workspace Adjust(Workspace held, Func<PictureTool.Compare, PictureTool.Compare> change)
            => held.View.Held<PictureTool.Compare>().Map(active => held.Tooled(Some<PictureTool>(change(active)))).IfNone(held);
        Row<Workspace> Sided(string name, CompareSide side)
            => Row.Change<Workspace>(name, held => Adjust(held, active => active with { Against = side })) with {
                Emphasis = side == compare.Against ? Emphasis.Primary : Emphasis.Standard,
            };
        Seq<RenderChannel> present = workspace.Picture.Frame.Map(static frame => frame.Channels).IfNone([]);
        Seq<Row<Workspace>> channels = present.Choose(channel =>
            ChannelName(channel, culture).Map(label => Sided(label, new CompareSide.Channel(channel))));
        Seq<(string Label, FrameKey Key)> axes = [
            ("Compare.LeftRight", compare.By is FrameKey.Line vertical && PictureDivider.IsVertical(vertical.Across) ? vertical : new FrameKey.Line(new UnitLine(UnitPoint.Bottom, UnitPoint.Top))),
            ("Compare.TopBottom", compare.By is FrameKey.Line horizontal && !PictureDivider.IsVertical(horizontal.Across)
                ? horizontal : new FrameKey.Line(new UnitLine(UnitPoint.Leading, UnitPoint.Trailing))),
            ("Pill.Light", compare.By is FrameKey.Light ? compare.By : new FrameKey.Light()),
            .. workspace.Picture.Frame.Bind(static frame => frame.DepthRange)
            .Map(depth => ("Pill.Distance", Key: compare.By is FrameKey.Distance ? compare.By
                : new FrameKey.Distance(workspace.Picture.Frame.Bind(frame => frame.DistanceAt(workspace.View.Spot))
                    .Filter(distance => distance >= depth.Near && distance <= depth.Far)
                    .IfNone(() => UnitsNet.Length.FromMeters((depth.Near.Meters + depth.Far.Meters) / 2d))))).ToSeq(),
        ];
        Seq<Row<Workspace>> dividers = axes.Map<Row<Workspace>>(choice => Row.Change<Workspace>(Wording.Write(culture, choice.Label),
            held => Adjust(held, active => active with { By = choice.Key })) with {
            Emphasis = choice.Key == compare.By ? Emphasis.Primary : Emphasis.Standard,
        });
        Seq<Row<Workspace>> looks = workspace.Looks.Stacks.Map(look => Sided(look.DisplayName(culture), new CompareSide.Look(look.Id)));
        return [
            Overlays.Said(Wording.Write(culture, "Pill.Compare")),
            Sided(Wording.Write(culture, "Pill.Render"), new CompareSide.Plain()),
            .. workspace.Picture.RegisteredPrevious.IsSome ? Seq(Sided(Wording.Write(culture, "Pill.Last"), new CompareSide.Prior())) : [],
            .. workspace.Picture.LiveViewport.Map<Row<Workspace>>(viewport => Row.Run<Workspace>(model, held =>
                from current in ViewportComparison.CurrentOf(held.Document, new ViewportTarget.Active())
                from selected in when(current.ViewportId == viewport, Workspace.Write(held.Document, view =>
                    Adjust(held with { View = view }, active => active with {
                        Against = new CompareSide.Model(current.Mode.Id, current.ViewportId),
                    }).View)).As()
                select unit) with {
                    Emphasis = compare.Against is CompareSide.Model ? Emphasis.Primary : Emphasis.Standard,
                }).ToSeq(),
            new Group<Workspace>(looks) {
                Key = new Key.Named(nameof(CompareSide.Look)),
                Name = (compare.Against is CompareSide.Look look ? workspace.Looks.FindStack(look.Id).Map(held => held.DisplayName(culture)) : None)
                    .IfNone(() => Wording.Write(culture, "Strip.Looks")),
                Folded = true,
                Shown = _ => !looks.IsEmpty,
            },
            new Group<Workspace>(channels) {
                Key = new Key.Named(nameof(RenderChannel)),
                Name = (compare.Against is CompareSide.Channel selectedChannel ? ChannelName(selectedChannel.Source, culture) : None)
                    .IfNone(() => Wording.Write(culture, "Compare.Channels")),
                Folded = true,
                Shown = _ => !channels.IsEmpty,
            },
            new Group<Workspace>(dividers) {
                Key = new Key.Named(nameof(FrameKey)),
                Name = Wording.Write(culture, axes.Find(choice => choice.Key == compare.By).Map(static choice => choice.Label).IfNone("Compare.LeftRight")),
                Folded = true,
            },
            Overlays.Done(culture),
        ];
    }
}
