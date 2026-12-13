# [TRZ1015]

Atom written under a lock, drop the lock or the atom.

## [01]-[RULE]

| [INDEX] | [FIELD]  | [VALUE]                          |
| :-----: | :------- | :------------------------------- |
|  [01]   | Name     | `AtomUnderLock`                  |
|  [02]   | Category | `Code.LanguageExt`               |
|  [03]   | Severity | Error                            |
|  [04]   | Analyzer | `AtomUnderLockAnalyzer`          |
|  [05]   | Code fix | None                             |
|  [06]   | Reported | Per syntax, symbol, or operation |

## [02]-[REFUSES]

`Atom`, `AtomHashMap`, `AtomSeq`, `AtomQue`, and `Ref` writes serialize themselves, so a `lock`, `Monitor`, semaphore, or reader-writer lock region around one serializes the write twice.

## [03]-[MESSAGE]

Diagnostics fill each numbered placeholder with the code the finding names:

```text
`{0}` writes an atom under a lock that serializes the write twice, write through `Atom` operations without the lock or hold state in a plain field under it
```
