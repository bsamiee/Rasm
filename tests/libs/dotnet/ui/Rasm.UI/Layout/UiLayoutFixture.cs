using NodaTime;
using Rasm.UI.Editing;
using Rasm.UI.Editing.Values;
using Rasm.UI.Hosting;
using Rasm.UI.Input;
using Rasm.UI.Layout;
using Rasm.UI.Mounting;
using Rasm.UI.Styling;
using Rasm.UI.Tests.Styling;
using Rasm.UI.Typography;
using SkiaSharp;
using Xunit;

namespace Rasm.UI.Tests.Layout;

public sealed class UiLayoutFixture : IDisposable {
    internal static Key Pane { get; } = new Key.Named(nameof(Pane));

    internal Shaping Shaping { get; } = new();
    internal SolvedTheme Theme { get; }

    public UiLayoutFixture() => Theme = ThemeTests.Solved(ThemeTests.Appearance(Shaping));

    internal Context Context => new(Theme, Phase.Of([]), Tier.Panel, Theme.Host.Format, 400f);

    internal static InputEvent.Pointer Pointer(EditPhase phase, SKPoint position, int clicks = 1)
        => new(phase, new PointerSample(position), PointerButton.Primary, clicks);

    internal static Func<T, IO<Unit>> Observe<T>(Atom<Seq<T>> events) where T : notnull
        => value => events.SwapIO(prior => prior.Add(value)).Map(static _ => unit);

    internal Mount Open(View view, SKSize size)
        => Show(Mount.Over(new Stage(SKRect.Create(size), 1f), Theme, Shaping), view, Duration.Zero);

    internal static Mount Show(Mount mount, View view, Duration now)
        => mount.Show([new PaneContent(Pane, new Place.Floating(UnitPoint.Start), Tier.Panel, view) { Width = Sizing.Fill }], now)
            .ThrowIfFail().Next;

    internal static Mount Dispatch(Mount mount, params (InputEvent Event, int At, Option<Func<View>> Rebuild)[] steps) {
        using EnvIO scope = EnvIO.New(token: TestContext.Current.CancellationToken);
        return steps.Aggregate(mount, (current, step) => {
            Duration now = Duration.FromMilliseconds(step.At);
            (Mount next, Output output) = current.Receive(Pane, step.Event, now);
            output.Effects.Iter(effect => effect.Run(scope));
            return step.Rebuild.Map(rebuild => Show(next, rebuild(), now + Duration.FromMilliseconds(1))).IfNone(next);
        });
    }

    public void Dispose() => Shaping.Dispose();
}
