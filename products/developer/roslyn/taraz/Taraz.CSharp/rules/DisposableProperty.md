# [TRZ3044]

Property that creates a disposable on each read, so make it a method or keep one instance.

Constructors, `File` openers, SDK members that return a new native copy, and factories in the same project create a resource. Getters that store it in a member or pass it to an owner keep it.

## [01]-[REPORTS]

```csharp
public Stream Content => new FileStream(path, FileMode.Open);

public DisplayModeDescription Mode => viewport.DisplayMode;
```

## [02]-[KEEPS]

```csharp
public Stream Content => field ??= new FileStream(path, FileMode.Open);
```
