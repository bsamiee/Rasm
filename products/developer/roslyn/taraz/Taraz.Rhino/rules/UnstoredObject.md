# [TRZ2306]

Grasshopper IO restores a document object through an instance constructor with one parameter that accepts an `IReader`. A derived object that takes responsibility for storing or reading inherited state forwards the same writer or reader to its base implementation. The reader can pass through another constructor in the derived type.

Register a constructed host such as `typeof(Offset<int>)`. A generic factory can return `typeof(Offset<T>)` because the caller supplies `T`. Grasshopper IO cannot instantiate the open definition `typeof(Offset<>)`. Plug-in discovery sees that definition when a generic host is exported without a registration.

## [01]-[REPORTS]

```csharp
internal Offset(IReader reader) : base(Nomen.Empty) { }

public override void Store(IWriter writer) => writer.Integer32("Count", _count);
```

## [02]-[KEEPS]

```csharp
internal Offset(IReader reader) : base(reader) => _count = reader.Integer32("Count");

public override void Store(IWriter writer) {
    writer.Integer32("Count", _count);
    base.Store(writer);
}
```
