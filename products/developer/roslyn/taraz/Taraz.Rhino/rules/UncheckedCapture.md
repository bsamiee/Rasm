# [TRZ2205]

An Eto control can refuse mouse capture. A gesture that records a target and then discards the capture result can keep routing input to that target after the pointer leaves the control.

## [01]-[REPORTS]

```csharp
void Begin(Target target) {
    _drag = target;
    surface.CaptureMouse();
}
```

## [02]-[KEEPS]

```csharp
void Begin(Target target) {
    _drag = target;
    if (!surface.CaptureMouse()) CancelDrag();
}
```
