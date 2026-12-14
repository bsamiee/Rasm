# [TRZ3034]

`TRZ3034` reports when a name-based UUID call supplies a constant Guid that UUIDNext already exposes as an IANA namespace.

## [01]-[RULE]

| [INDEX] | [FIELD]  | [VALUE]                          |
| :-----: | :------- | :------------------------------- |
|  [01]   | Name     | `UuidNamespace`                  |
|  [02]   | Category | `Code.CSharp`                    |
|  [03]   | Severity | Error                            |
|  [04]   | Analyzer | `UuidNamespaceRule`              |
|  [05]   | Code fix | `TarazCodeFix`                   |
|  [06]   | Reported | Per syntax, symbol, or operation |

## [02]-[REPORTED]

```csharp
Guid id = Uuid.NewNameBased(new Guid("6ba7b810-9dad-11d1-80b4-00c04fd430c8"), host);
```

## [03]-[REBUILT]

```csharp
Guid id = Uuid.NewNameBased(Uuid.Namespace.DNS, host);
```

Namespace and name still produce the same UUID. Custom namespaces and names parsed at runtime retain their own source.

## [04]-[MESSAGE]

Diagnostics fill each numbered placeholder with the code the finding names:

```text
Use `{0}.{1}.{2}` for this UUID namespace
```
