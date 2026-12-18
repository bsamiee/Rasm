# [GRASSHOPPER_2]

Choose a component, document, canvas or Rhino viewport operation by the object that owns its state.

## [01]-[COMPONENTS]

- Resolve the referenced Grasshopper 2 assembly and the running assembly separately. Web API pages can describe an earlier signature
- Keep a component's `IoId`, reader constructor and persisted port identities across open, paste and undo
- Register a type assistant and parameter when a custom value needs conversion, preview or editing beyond a generic parameter
- Match `IDataAccess` reads and writes to the declared item, twig or tree access. Use input coverage to address a matched value
- Build trees with `Garden`. Keep `Site`, `Path`, null slots and item metadata when mapping or replacing values
- Use pear constructors or one metadata slot per item when a twig includes metadata. Omit the metadata collection when absent
- Read or copy shared input geometry. Mutating operations on a mesh, curve or Brep take an owned duplicate
- Use the solve token in expensive operations. Keep working data local to the current solution or iteration
- Bind the Rhino model, units and tolerances at the entry point. Grasshopper can solve while another Rhino model becomes active
- Use an explicit bake or host action for document writes. Solver callbacks can run concurrently on worker threads

## [02]-[DOCUMENTS_AND_SOLUTIONS]

- Use `DocumentIO.Open` and `DocumentIO.Save` for `.ghz`. Use `SaveCopy` when the open document must keep its file identity
- For unattended reads, set `reportErrors: false` and `resolvePlugins: false`. Resolve required plug-ins before reading component state
- Use an inert document for isolated evaluation. Keep both the copied source graph and any outer document scoped to the evaluation
- For named input and output, expose the copied graph as a `Cluster` and bind `Listen` and `Shout` using the indices from `EnsureMaps`
- Reject duplicate names and unknown inputs before assignment. Restore declared fallback trees when a reused evaluator omits an input
- Capture one graph action set per edit and apply it on the host thread. Use `DelayedExpire` for bursts of edits to the same input
- Await `Solution.Start` for an explicit result. Concurrent starts can coalesce, so correlate its returned token and solution ID
- Read the graph phase and required objects' phases, messages and fault exceptions when the solver stops
- `CurrentId` belongs to retained data. `ProcessId` belongs to the latest attempt. Expiry, cancellation or fault can retain older output
- Read named output after its expected solve, preserving absent mappings, missing trees, empty branches and null items

## [03]-[CANVAS_AND_VIEWPORT]

- Add canvas input through component attributes and a responder. Use canvas content coordinates for hits and client coordinates for UI
- Pass unclaimed input to the editor and keep text shortcuts with the focused editor. Release capture on cancellation and focus loss
- Read the current paint `Skin` for colors and layout. `Settings.CanvasDarkMode` reflects the independent canvas appearance setting
- Apply preview rules and guises to the owning document. Global preview defaults affect other graphs
- Use typed output for ordinary preview and `PopulateDisplay` with `DisplayBag` for cached geometry, including shaded meshes
- Use `AddMesh` or `AddMeshes` for shaded mesh preview. Draw mesh edges when the mesh owns them and include guides in draw bounds
- Use `IDragAware` for writable persistent shapes. Include grips in `DragBounds` and apply `HitShape`'s metadata visibility predicate
- Resolve `DragHit` against its press tree and site. Apply accumulated motion to the press value and preserve metadata on replacement
- Use the stock editor or dragger's undo when it owns the gesture. Custom input owns its snapshot, commit and cancellation
- For a custom Rhino point pick from the editor, enter through `Editor.BeginRhinoGetter(model)` and honor a refused request
- Keep wired, expressed or modified values read-only in a control unless that control can edit the actual driver
- Use an owned Rhino overlay or conduit for live feedback, with the same document, viewport and revision for drawing and picking

## [04]-[ANIMATION_AND_CAPTURE]

- For exported frames, apply all tracks for the sampled time before solving. Use an explicit Rhino model and viewport for capture
- Wait for both the requested solution and its presentation in the capture view. A completed solution can precede preview adoption
- Use a presentation receipt from an owned preview. Internal Grasshopper display waits are implementation details
- Cancel and await owned playback before releasing its document. Restore only the live state owned by the playback
