# [TRZ2307]

Read a component input with the access mode registered for that slot. The diagnostic compares a constant index on the `Process` data argument with the slot the component's input adder establishes. Matching slots still resolve if a conditional declaration produces the same layout on both paths. A layout with unresolved changes leaves the access mode unknown.

## [01]-[REPORTS]

```csharp
protected override void AddInputs(InputAdder inputs) => inputs.AddNumber("Values", "V", "Values to sum", Access.Twig);

protected override void Process(IDataAccess access) => access.GetItem(0, out double value);
```

## [02]-[KEEPS]

```csharp
protected override void AddInputs(InputAdder inputs) => inputs.AddNumber("Values", "V", "Values to sum", Access.Twig);

protected override void Process(IDataAccess access) => access.GetTwig(0, out Twig<double> values);
```
