# [TRZ1015]

Atom written under a lock on an unshared gate.

## [01]-[RULE]

| [INDEX] | [FIELD]  | [VALUE]                          |
| :-----: | :------- | :------------------------------- |
|  [01]   | Name     | `AtomUnderLock`                  |
|  [02]   | Category | `Code.LanguageExt`               |
|  [03]   | Severity | Error                            |
|  [04]   | Analyzer | `AtomUnderLockRule`              |
|  [05]   | Code fix | None                             |
|  [06]   | Reported | Per syntax, symbol, or operation |

## [02]-[REFUSES]

Atom updates under a lock on a fresh gate used only by its acquisition and release gain no synchronization. Keep a shared lock that orders a group of operations.

## [03]-[MESSAGE]

Diagnostics fill each numbered placeholder with the code the finding names:

```text
`{0}` uses a lock on an unshared gate, remove the lock and keep the atom update
```
