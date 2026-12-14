using System.Drawing;
using Rasm.RhinoCommon.Document.Files;
using Rasm.RhinoCommon.Render.Views;
using Rhino.Commands;
using Rhino.Render;
using Rhino.Render.DataSources;

namespace Rasm.RhinoCommon.Render.Settings;

// --- [MODELS] --------------------------------------------------------------------------

[RegularUnion(ConversionFromValue = ConversionOperatorsGeneration.None)]
public abstract partial record RenderSize {
    public sealed record Viewport(Size Port) : RenderSize;

    public sealed record Custom : RenderSize;

    public sealed record Preset(Size Size) : RenderSize;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Framing {

    // --- [EXTENTS]

    public static ReadModel<Size> Extent { get; } = new(
        [ReadModel.Marks(Documents.PropertiesChanged.Documents()),
         ReadModel.Marks(Subscriptions.On<UndoRedoEventArgs>(static h => Command.UndoRedo += h, static h => Command.UndoRedo -= h).Documents(static args => args.DocumentSerialNumber))],
        static doc => IO.lift(() => RenderPipeline.RenderSize(doc, fromRenderSources: true)));

    // --- [SIZES]

    public static Seq<RenderSize> Sizes(RhinoSettings settings, Size screenPort)
        => [new RenderSize.Viewport(screenPort), new RenderSize.Custom(), .. toSeq(settings.GetCustomRenderSizes()).Map<RenderSize>(static size => new RenderSize.Preset(size))];

    public static IO<Unit> Choose(RenderSettingsSource.Section section, RenderSize size)
        => SectionModels.Write(section.Host, Provider.RhinoSettings, data =>
            use(Products.Of(data.GetRenderSettings)).Bind(settings => IO.lift(() => {
                settings.UseViewportSize = size is RenderSize.Viewport;
                size.Switch(settings, viewport: static (held, port) => held.ImageSize = port.Port, custom: static (_, _) => { }, preset: static (held, preset) => held.ImageSize = preset.Size);
                data.SetRenderSettings(settings);
                data.CustomImageSizeIsPreset = size is RenderSize.Preset;
            })).Bracket());

    // --- [GUIDES]

    public static Option<Rectangle> Action(SafeFrame frame, Size size)
        => Guide(size, frame.Enabled && frame.ActionFrameOn, frame.ActionFrameXScale, frame.ActionFrameLinked ? frame.ActionFrameXScale : frame.ActionFrameYScale);

    public static Option<Rectangle> Title(SafeFrame frame, Size size)
        => Guide(size, frame.Enabled && frame.TitleFrameOn, frame.TitleFrameXScale, frame.TitleFrameLinked ? frame.TitleFrameXScale : frame.TitleFrameYScale);

    private static Option<Rectangle> Guide(Size size, bool on, double x, double y)
        => Conversions.Present(on, Rectangle.FromLTRB(Edge(size.Width, (1d - x) / 2d), Edge(size.Height, (1d - y) / 2d), Edge(size.Width, (1d + x) / 2d), Edge(size.Height, (1d + y) / 2d)));

    private static int Edge(int side, double fraction) => (int)((float)fraction * side);
}
