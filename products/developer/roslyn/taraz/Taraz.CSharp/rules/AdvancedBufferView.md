# [TRZ3025]

Writable buffer view used after advance.

Indexed writes through `^` or `??=` use the same borrowed storage, and returning a writable element by reference exposes it.

Readonly writer fields can change in a constructor. Analysis follows a field when the body holds no assignment to it.

## [01]-[REPORTS]

```csharp
internal static void Fill(IBufferWriter<byte> writer) {
    Span<byte> rows = writer.GetSpan(4);
    writer.Advance(4);
    rows[0] = 9;
}
```

## [02]-[KEEPS]

```csharp
internal static void Fill(IBufferWriter<byte> writer) {
    Span<byte> rows = writer.GetSpan(4);
    writer.Advance(4);
    rows = writer.GetSpan(1);
    rows[0] = 9;
}
```
