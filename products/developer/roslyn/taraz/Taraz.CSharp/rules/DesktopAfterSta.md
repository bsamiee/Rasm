# [TRZ3144]

Attach a new thread to its desktop before entering a single-threaded apartment.

COM creates a hidden window when the thread enters the apartment. Windows then refuses to switch the thread to another desktop. On CoreCLR, release the new thread's initial apartment on the thread itself before selecting the desktop.

## [01]-[REPORTS]

```csharp
Thread worker = new(() => {
    nint desktop = CreateDesktopW(name, 0, 0, 0, access, 0);
    Attach(desktop);
    Run();
});
worker.SetApartmentState(ApartmentState.STA);
worker.Start();
```

## [02]-[KEEPS]

```csharp
Thread worker = new(() => {
    Thread.CurrentThread.SetApartmentState(ApartmentState.Unknown);
    nint desktop = CreateDesktopW(name, 0, 0, 0, access, 0);
    Attach(desktop);
    Thread.CurrentThread.SetApartmentState(ApartmentState.STA);
    Run();
});
worker.Start();
```
