using Eto;
using Eto.Forms;

namespace Rasm.Rhino.UI;

// --- [TYPES] ---------------------------------------------------------------------------

internal interface IHostPlatform {
    public static IHostPlatform Current => Platform.Instance.CreateShared<IHostPlatform>();

    public HostEvent<Unit> Changed { get; }

    public IO<Unit> Digits(Control control);

    public IO<Func<bool, IO<Unit>>> FrameLink(Control view, Func<Duration, bool> tick);
}
