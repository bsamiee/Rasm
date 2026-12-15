# [TRZ2306]

Document object cannot be stored and read back, add the `IReader` constructor and `Store`.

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
