# [TRZ3044]

Property that creates a disposable on each read, so make it a method or keep one instance.

A return inside a local function or lambda belongs to that function. Only a return from the getter can transfer a newly constructed resource to its reader.

## [01]-[REPORTS]

```csharp
public Stream Content => new FileStream(path, FileMode.Open);
```

## [02]-[KEEPS]

```csharp
public Stream Content => field ??= new FileStream(path, FileMode.Open);
```
