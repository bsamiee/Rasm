# [TRZ2301]

UI or document read in a solver-thread `Process`, run on the UI thread.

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
