# [TRZ2301]

Read the active Rhino document and access Eto controls on the UI thread. A component can select `ThreadingState.UiSingleThreaded` before `Process` starts or dispatch the UI work. Passing work from that component to the thread pool still requires dispatch before it touches the UI. The diagnostic also follows handlers attached to `AnimationServer.Progress`.

List UI dispatch properties by symbol in `taraz.ui_effects`. When a property dispatches an `IO.lift`, `IO.liftAsync`, or `IO.liftVAsync` effect, its callback runs on the UI thread. The caller still evaluates arguments such as `IO.pure(label.Text)` before dispatch.

## [01]-[REPORTS]

```csharp
internal sealed class Labelled(Label label) : Component(Nomen.Empty) {
    protected override void Process(IDataAccess access) => access.SetItem(0, label.Text);
}
```

## [02]-[KEEPS]

```csharp
internal sealed class Labelled : Component {
    private readonly Label _label;

    internal Labelled(Label label) : base(Nomen.Empty) {
        Threading = ThreadingState.UiSingleThreaded;
        _label = label;
    }

    protected override void Process(IDataAccess access) => access.SetItem(0, _label.Text);
}
```
