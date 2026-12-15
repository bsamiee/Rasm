using Rasm.UI.Layout;
using Rasm.UI.Typography;

namespace Rasm.UI.Hosting;

// --- [TYPES] ---------------------------------------------------------------------------

public interface IPaneHost : IDisposable {
    IO<Stage> Stage { get; }
    IO<HostAppearance> Appearance { get; }
    Shaping Shaping { get; }

    IO<Unit> Listen(Func<HostSignal, IO<bool>> answer);
    IO<Unit> Apply(Seq<PaneChange> changes);
    IO<Unit> Run(bool frames);
}
