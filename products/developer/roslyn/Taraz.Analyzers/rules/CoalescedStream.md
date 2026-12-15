# [TRZ3029]

Pooled stream joined into one buffer for a whole-content read.

## [01]-[REPORTS]

```csharp
byte[] snapshot = stream.GetBuffer()[..(int)stream.Length];
ulong digest = XxHash64.HashToUInt64(stream.GetBuffer().AsSpan(0, (int)stream.Length));
```

## [02]-[KEEPS]

```csharp
byte[] snapshot = stream.GetReadOnlySequence().ToArray();
ReadOnlySpan<byte> held = stream.GetBuffer().AsSpan(0, (int)stream.Length);
```
