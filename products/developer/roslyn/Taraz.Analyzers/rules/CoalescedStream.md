# [TRZ3029]

Pooled stream coalesced for a whole-payload operation

## [01]-[RULE]

| [INDEX] | [FIELD]  | [VALUE]                          |
| :-----: | :------- | :------------------------------- |
|  [01]   | Name     | `CoalescedStream`                |
|  [02]   | Category | `Code.CSharp`                    |
|  [03]   | Severity | Error                            |
|  [04]   | Analyzer | `CoalescedStreamRule`            |
|  [05]   | Code fix | `TarazCodeFix`                   |
|  [06]   | Reported | Per syntax, symbol, or operation |

## [02]-[REFUSES]

`RecyclableMemoryStream.GetBuffer()` can copy every pooled block into one large buffer. Copy the payload directly from `GetReadOnlySequence()` when a caller needs an independent array. An incremental hash can append each segment within the stream lifetime.

## [03]-[REFUSED]

```csharp
byte[] snapshot = stream.GetBuffer()[..(int)stream.Length];
```

## [04]-[ACCEPTED]

```csharp
byte[] snapshot = stream.GetReadOnlySequence().ToArray();
```

## [05]-[MESSAGE]

Diagnostics fill each numbered placeholder with the code the finding names:

```text
Use `GetReadOnlySequence()` to {0} without coalescing the pooled blocks
```
