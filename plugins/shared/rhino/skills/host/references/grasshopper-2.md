# [GRASSHOPPER_2]

Covers Grasshopper 2 SDK members for documents, solutions, canvas input, and preview.

## [01]-[DOCUMENTS_AND_SOLUTIONS]

- `DocumentIO.SaveCopy(<path>)` writes a `.ghz` and leaves `Document.File.Path` unchanged, where `Save` points the document at the new path
- `Solution.Start` serves start requests made before its pump runs with one `Task<Solution>`, and a new solution cancels the one running
- `Solution.DelayedExpire(<object>)` expires at once when idle, lets a solution that just started finish first, and cancels one running for a while
- `Settings.CanvasDarkMode` follows Rhino's `DarkMode` only while `CanvasAppearance` follows Rhino, and `CanvasDarkModeChanged` reports each change

## [02]-[CANVAS_AND_PREVIEW]

- `ActiveObject.PopulateDisplay(SolutionData, DisplayBag, CancellationToken)` caches preview geometry for a solution
- `DisplayBag.AddMesh(<mesh>, drawEdges)` and `AddMeshes` draw shaded meshes, with edges for meshes that are geometry in their own right
- `IDragAware.DragBounds` includes grips beyond the geometry, and `HitShape` skips values its `isHidden` predicate hides
- `IDragAware.DragShape` moves the `DragHit` taken at the press, with its `Site` and `Tree`, by accumulated motion and leaves expiry to the caller
- `Editor.BeginRhinoGetter(<doc>)` hides the editor for a Rhino getter and returns `false` with no target document or another getter active
