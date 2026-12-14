using Eto;
using Eto.Forms;

namespace Rasm.RhinoCommon.UI;

// --- [TYPES] ---------------------------------------------------------------------------

internal interface IHostPlatform {
    public static IHostPlatform Current => Platform.Instance.CreateShared<IHostPlatform>();

    public HostEvent<Unit> Changed { get; }

    public bool PicksPreview { get; }

    public HostEvent<Unit> Picked(ColorPicker picker);

    public IO<AccessibilityDisplay> Accessibility { get; }

    public IO<Unit> Digits(Control control);

    public IO<Func<bool, IO<Unit>>> FrameLink(Control view, Func<NodaTime.Duration, bool> tick);
}

// --- [MODELS] --------------------------------------------------------------------------

internal sealed record AccessibilityDisplay(bool IncreaseContrast, bool DifferentiateWithoutColor, bool ReduceTransparency, bool ReduceMotion);
