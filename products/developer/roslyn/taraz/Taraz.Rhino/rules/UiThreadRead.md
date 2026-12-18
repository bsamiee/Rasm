# [TRZ2301]

Read the active Rhino document and access Eto controls on the UI thread. A component can select `ThreadingState.UiSingleThreaded` before `Process` starts or dispatch the UI work. Passing work from that component to a worker still requires dispatch before it touches the UI. Tasks on `TaskScheduler.FromCurrentSynchronizationContext` stay on the UI thread. The diagnostic also follows handlers attached to `AnimationServer.Progress`.

Components with a threading mode their source cannot show go unreported, as do documents the code opens headlessly.

List a UI dispatch property as `<documentation id>;UiDispatch` in an additional file named `MemberRoles.txt` or `MemberRoles.<name>.txt`. When a property dispatches an `IO.lift`, `IO.liftAsync`, or `IO.liftVAsync` effect, its callback runs on the UI thread. The caller still evaluates arguments such as `IO.pure(label.Text)` before dispatch.

## [01]-[REPORTS]

```csharp
protected override void Process(IDataAccess access) => access.SetItem(0, _label.Text);
```

## [02]-[KEEPS]

```csharp
internal Labelled(Label label) : base(Nomen.Empty) {
    Threading = ThreadingState.UiSingleThreaded;
    _label = label;
}

protected override void Process(IDataAccess access) => access.SetItem(0, _label.Text);
```
