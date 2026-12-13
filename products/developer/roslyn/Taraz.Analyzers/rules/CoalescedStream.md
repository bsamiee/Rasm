# [TRZ3029]

Pooled stream coalesced for a whole-payload operation

`RecyclableMemoryStream.GetBuffer()` can copy every pooled block into one large buffer. Copy the payload directly from `GetReadOnlySequence()` when a caller needs an independent array. An incremental hash can append each segment within the stream lifetime.

## [01]-[REFUSED]

```csharp
byte[] snapshot = stream.GetBuffer()[..(int)stream.Length];
```

## [02]-[ACCEPTED]

```csharp
byte[] snapshot = stream.GetReadOnlySequence().ToArray();
```
