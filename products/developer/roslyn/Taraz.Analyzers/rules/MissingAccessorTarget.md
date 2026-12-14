# [TRZ3041]

`UnsafeAccessor` names a member its target does not have.

## [01]-[RULE]

| [INDEX] | [FIELD]  | [VALUE]                          |
| :-----: | :------- | :------------------------------- |
|  [01]   | Name     | `MissingAccessorTarget`          |
|  [02]   | Category | `Code.CSharp`                    |
|  [03]   | Severity | Error                            |
|  [04]   | Analyzer | `MissingAccessorTargetRule`      |
|  [05]   | Code fix | None                             |
|  [06]   | Reported | Per syntax, symbol, or operation |

## [02]-[REFUSES]

`UnsafeAccessor` methods whose name, kind, or parameter count matches no member of the target type in the referenced assembly. `UnsafeAccessorType` names resolve the same way. The runtime looks at the named type alone, so a member its base declares is reported too.

Targets in source and in reference assemblies, which omit private members, stay silent.

## [03]-[MESSAGE]

Diagnostics fill each numbered placeholder with the code the finding names:

```text
`{0}` names {1} `{2}`, and `{3}` in `{4}` has none with that shape, so its first call throws
```
