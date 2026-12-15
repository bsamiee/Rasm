# [TRZ3044]

Property that creates a disposable on each read, so make it a method or keep one instance.

## [01]-[REPORTS]

```csharp
public Stream Content => new FileStream(path, FileMode.Open);
```

## [02]-[KEEPS]

```csharp
public Stream Content => field ??= new FileStream(path, FileMode.Open);
```
