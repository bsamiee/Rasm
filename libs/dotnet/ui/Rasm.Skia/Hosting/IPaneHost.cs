using Rasm.Editing;
using Rasm.Skia.Layout;

namespace Rasm.Skia.Hosting;

// --- [TYPES] ---------------------------------------------------------------------------

public interface IPaneHost : IDisposable {
    public IO<Stage> Stage { get; }
    public IO<HostAppearance> Appearance { get; }

    public IO<Unit> Listen(Func<HostSignal, IO<bool>> answer);
    public IO<Unit> Present(Presentation next);
    public IO<Unit> Request(HostRequest request);

    public IO<T> Invoke<T>(IO<T> work);

    public IO<Unit> Dispatch(object owner, IO<Unit> actions) => actions;
}

public interface IOverlayHost : IPaneHost {
    public IO<Unit> Cover(Seq<CoveredView> views);
    public IO<Unit> Beneath(Key view, Underlay underlay);
}
