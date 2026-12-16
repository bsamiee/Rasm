# [TRZ2306]

Grasshopper IO restores a document object through an instance constructor with one parameter that accepts an `IReader`. A derived object that takes responsibility for storing or reading inherited state forwards the same writer or reader to its base implementation. The reader can pass through another constructor in the derived type.

Register a constructed host such as `typeof(Offset<int>)`. A generic factory can return `typeof(Offset<T>)` because the caller supplies `T`. Grasshopper IO cannot instantiate the open definition `typeof(Offset<>)`. Plug-in discovery sees that definition when a generic host is exported without a registration.

## [01]-[REPORTS]

```csharp
internal sealed class Offset() : Component(Nomen.Empty) {
    public override void Store(IWriter writer) { }
}
```

## [02]-[KEEPS]

```csharp
internal sealed class Offset : Component {
    internal Offset() : base(Nomen.Empty) { }

    internal Offset(IReader reader) : base(reader) { }

    public override void Store(IWriter writer) => base.Store(writer);
}
```
