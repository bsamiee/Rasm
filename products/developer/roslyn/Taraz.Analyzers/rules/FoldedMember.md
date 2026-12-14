# [TRZ3015]

Member with one reader in the assembly, fold it into the reader.

## [01]-[RULE]

| [INDEX] | [FIELD]  | [VALUE]                     |
| :-----: | :------- | :-------------------------- |
|  [01]   | Name     | `FoldedMember`              |
|  [02]   | Category | `Code.CSharp`               |
|  [03]   | Severity | Error                       |
|  [04]   | Analyzer | `SingleReaderRule`          |
|  [05]   | Code fix | None                        |
|  [06]   | Reported | At the end of a compilation |

## [02]-[REFUSES]

A method group passed as a delegate retains its method identity. Fold each non-private method, computed property, constant, and static read-only field no other assembly can read into its one reader, counted across every file of the compilation, generated code included, when every member and constructor parameter its body reads is accessible from the reader, each receiver and argument the read passes is a constant, an unwritten local or parameter, or a pure expression a pure body reads once outside a branch, loop, or lambda, no `[CallerArgumentExpression]` text the body captures changes, and a static read-only field holds a constant or its reader runs once in a static initializer.

## [03]-[MESSAGE]

Diagnostics fill each numbered placeholder with the code the finding names:

```text
Fold `{0}` into its one reader `{1}` and rebuild `{1}` around it
```
