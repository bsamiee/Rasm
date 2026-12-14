# [TRZ3012]

Forwarding property, read member at its uses.

## [01]-[RULE]

| [INDEX] | [FIELD]  | [VALUE]                     |
| :-----: | :------- | :-------------------------- |
|  [01]   | Name     | `ForwardingProperty`        |
|  [02]   | Category | `Code.CSharp`               |
|  [03]   | Severity | Error                       |
|  [04]   | Analyzer | `SingleReaderRule`          |
|  [05]   | Code fix | None                        |
|  [06]   | Reported | At the end of a compilation |

## [02]-[REFUSES]

Properties and indexers add behavior or implement a contract instead of returning another owner's accessible member unchanged, counted across every reader in the assembly.

Properties other assemblies can read stay silent.

## [03]-[MESSAGE]

Diagnostics fill each numbered placeholder with the code the finding names:

```text
`{0}` forwards `{1}`, read `{1}` at each use
```
