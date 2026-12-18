# [TRZ2307]

Read a component input and write an output with the access registered for that slot. The diagnostic compares a constant index on the `Process` data argument with the slot that `AddInputs` or `AddOutputs` establishes, through base calls and helper methods that receive the adder. Slots both branches of a condition declare alike still resolve. Slots after an addition on one branch alone stay unknown.

Parameters with `AccessVariability` let users switch access. Read `AccessIn` or `AccessOut` in `Process` and choose the member from it.

## [01]-[REPORTS]

```csharp
protected override void AddInputs(InputAdder inputs) => inputs.AddNumber("Values", "V", "Values to sum", Access.Twig);

protected override void Process(IDataAccess access) => access.GetItem(0, out double value);
```

```csharp
protected override void AddOutputs(OutputAdder outputs) => outputs.AddNumber("Sums", "S", "Running sums", Access.Twig);

protected override void Process(IDataAccess access) => access.SetItem(0, 1.0);
```

## [02]-[KEEPS]

```csharp
protected override void AddInputs(InputAdder inputs) => inputs.AddNumber("Values", "V", "Values to sum", Access.Twig);

protected override void Process(IDataAccess access) => access.GetTwig(0, out Twig<double> values);
```
