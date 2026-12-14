# [TRZ3033]

`TRZ3033` reports a typed UnitsNet conversion whose result is read immediately as a scalar.

## [01]-[RULE]

| [INDEX] | [FIELD]  | [VALUE]                          |
| :-----: | :------- | :------------------------------- |
|  [01]   | Name     | `QuantityProjection`             |
|  [02]   | Category | `Code.CSharp`                    |
|  [03]   | Severity | Error                            |
|  [04]   | Analyzer | `QuantityProjectionRule`         |
|  [05]   | Code fix | `TarazCodeFix`                   |
|  [06]   | Reported | Per syntax, symbol, or operation |

## [02]-[REPORTED]

```csharp
QuantityValue value = temperature.ToUnit(unit, converter).Value;
```

## [03]-[REBUILT]

```csharp
QuantityValue value = temperature.As(unit, converter);
```

Both calls use that converter's typed conversion. The scalar overload also preserves affine conversions such as Celsius to Fahrenheit. Read another quantity when its unit remains part of the result. Custom quantity implementations can apply their own construction policy and keep their conversion path.

## [04]-[MESSAGE]

Diagnostics fill each numbered placeholder with the code the finding names:

```text
Read the converted value directly with `{0}`
```
