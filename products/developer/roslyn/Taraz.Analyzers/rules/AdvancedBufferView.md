# [TRZ3025]

Writable buffer view used after advance.

An indexed write through `^` or `??=` uses the same borrowed storage. Returning a writable element by reference also exposes that storage.

A readonly writer field can still change in a constructor. The rule follows the field when the body contains no assignment to it.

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
