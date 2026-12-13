# [TRZ2023]

`InstanceDefinition.Index` identifies a row in its owning document. `ObjectTable.AddInstanceObject` interprets the number in the destination document, where the same row may hold another definition.

Resolve the definition's ID in the destination table and use the resulting index. If that ID is absent, bring the definition into the destination before placing an instance.
