# [TRZ3123]

Effect or resource built where a retry or race discards it, build it once.

## [01]-[RULE]

| [INDEX] | [FIELD]  | [VALUE]                          |
| :-----: | :------- | :------------------------------- |
|  [01]   | Name     | `RetriedEffect`                  |
|  [02]   | Category | `Code.CSharp`                    |
|  [03]   | Severity | Error                            |
|  [04]   | Analyzer | `RetriedEffectRule`              |
|  [05]   | Code fix | None                             |
|  [06]   | Reported | Per syntax, symbol, or operation |

## [02]-[REFUSES]

Atom and `Ref` transitions rerun after a conflicting write, and get-or-add factories (`ConcurrentDictionary`, `AtomHashMap`, `ImmutableInterlocked`, `LazyInitializer`, `Lazy` under `PublicationOnly`) run once per racing caller, so a transition or factory performing an effect or creating a disposable, or an eager value a get-or-add call can drop creating one, repeats the effect or leaks each losing resource.

The rule permits writes to factory-local variables and arrays, including the compiler-created handler for an interpolated string. It reports writes through `ref` or `out` to shared storage.

## [03]-[MESSAGE]

Diagnostics fill each numbered placeholder with the code the finding names:

```text
`{0}` can discard the result of `{1}` and repeat its effects. Keep the callback pure or initialize the resource once under a lock or `Lazy<T>`
```
