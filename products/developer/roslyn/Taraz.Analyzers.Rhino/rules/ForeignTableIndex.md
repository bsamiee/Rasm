# [TRZ2023]

Table index of one Rhino document used in another, find its row in the target document.

## [01]-[REPORTS]

```csharp
int index = source.InstanceDefinitions.Find("Frame").Index;
target.Objects.AddInstanceObject(index, Transform.Identity);
```

## [02]-[KEEPS]

```csharp
InstanceDefinition definition = source.InstanceDefinitions.Find("Frame");
target.Objects.AddInstanceObject(target.InstanceDefinitions.Find(definition.Id, true).Index, Transform.Identity);
```
