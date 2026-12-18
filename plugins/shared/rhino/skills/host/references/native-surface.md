# [NATIVE_SURFACE]

Choose the SDK entry point by the host operation, ownership, and drawing stage.

## [01]-[SOURCES]

Read the C++ headers and RhinoCommon XML for the target build. Resolve native calls against the link library or stub for the target platform. A header declaration can lack an exported symbol.
- SDK paths below use `inc/` and `openNURBS/` for headers and `lib/` for macOS link stubs
- Header cell `GetPoint` names `rhinoSdkGetPoint.h`, spelled `RhinoSdk` in some files, and lowercase `subd` names `opennurbs_subd.h`
- Header cells starting `RhRdk` or `IRhRdk` hold a whole file name without `.h`
- RhinoCommon cells describe the managed route in the surveyed SDK. Resolve version-dependent gaps against the selected reference assembly

Rows decide a route:
- Managed member covers the operation -> Call RhinoCommon at its ownership boundary
- Native SDK exposes the operation -> Use its declared types and platform export through the smallest bridge that owns the invocation
- Header or private assembly alone declares the operation -> Keep the capability unavailable on that host until a public entry point can supply it

## [02]-[INTERFACE_OBJECTS]

`CRhinoUserInterfaceObject` in `rhinoSdkUserInterfaceObject.h` draws with `Draw` and tests pointer hits with `IsMouseOver`. `CRhinoWidget` in `rhinoSdkWidget.h` belongs to a document and serves rows [12] and [13].

| [INDEX] | [CAPABILITY]               | [SYMBOL]                            | [RHINOCOMMON]                |
| :-----: | :------------------------- | :---------------------------------- | :--------------------------- |
|  [01]   | Wheel and trackpad scroll  | `OnMouseWheel`, `OnTrackpadScroll`  | Absent                       |
|  [02]   | Keys typed on an object    | `OnKeyDown`, `OnCharacter`          | `UserInterfaceTextBox` alone |
|  [03]   | Keyboard focus set         | `SetKeyboardFocus`                  | `ClearKeyboardFocus`, no set |
|  [04]   | Focus move to a sibling    | `MoveKeyboardFocusToSibling`        | Absent                       |
|  [05]   | Order by camera depth      | `CameraDepth`                       | `DisplayOrder`, fixed value  |
|  [06]   | One viewport by id         | `BindToViewport`                    | `BoundToActiveView`, no id   |
|  [07]   | Frames until motion ends   | `Animate`, `CRhinoAnimatingDouble`  | Absent                       |
|  [08]   | Mouse capture              | `SetMouseCapture`                   | Absent                       |
|  [09]   | Cursor over an object      | `SetCursor`                         | Absent                       |
|  [10]   | Text box selection         | `SetSelection`, `SetSelectionColor` | `CaretPosition`, no range    |
|  [11]   | Text box clipboard         | `CopyToClipboard`, `SelectedText`   | Absent                       |
|  [12]   | Document widget with grips | `RhCreateWidget`, `AddToDrawCache`  | Absent                       |
|  [13]   | Widgets of an object       | `RhFindWidgetsAssociatedWithObject` | Absent                       |

- `SetCursor` takes an `NSCursor` on macOS
- Add a managed control through `RhinoDoc.ViewUserInterface` when it belongs to one document. Global registration follows every document
- `GripUserInterfaceObject.Constrain` and `SetSnapPoints` cover constrained viewport handles. `GripObject` belongs to model geometry
- Bind overlay input and drawing to the initiating viewport. Route motion and release to the captured target until capture is lost
- Derive painting and hit regions from one presented geometry revision. Clear focus, capture and hover when the target is retired

## [03]-[GUMBALL]

`GumballObject` and `GumballDisplayConduit` expose managed gumball state. Native operations come from `rhinoSdkGumball.h`.

| [INDEX] | [CAPABILITY]                     | [SYMBOL]                                      | [RHINOCOMMON]                  |
| :-----: | :------------------------------- | :-------------------------------------------- | :----------------------------- |
|  [01]   | Frame of a brep or extrusion     | `SetFromBrepObject`, `SetFromExtrusionObject` | `SetFromExtrusion`, no object  |
|  [02]   | Frame of a mesh or SubD          | `SetFromMeshObject`, `SetFromSubDObject`      | Absent                         |
|  [03]   | Frame of a morph control         | `SetFromMorphControlObject`                   | Absent                         |
|  [04]   | Scale lengths from an object     | `SetScaleFromBrepObject`                      | Absent                         |
|  [05]   | U, V, and N directions of a grip | `SetUvnExtraordinaryDirections`               | Absent                         |
|  [06]   | Frame drag to a point            | `GetDragToPoint`, `DragTo`                    | `UpdateGumball`, conduit alone |
|  [07]   | Gumball menu                     | `ShowPopUpMenu`, `RespondToPopUpMenuItem`     | Absent                         |
|  [08]   | Menu choice as command text      | `GetCommandLineString`                        | Absent                         |
|  [09]   | Base relocation                  | `RelocateBaseGumball`                         | `InRelocate`, state alone      |
|  [10]   | Draw without a conduit           | `DrawStaticGumball`, `DrawDynamicGumball`     | Absent                         |
|  [11]   | Whole drag in one call           | `DragGumball`                                 | Absent                         |

- `RhinoObject.TryGetGumballFrameForCurrentAlignment` reads a whole-object frame. World and CPlane alignment return a frame after user relocation
- Multi-object frames, subobject picks, and explicit alignment use native selection and viewport context
- Supply the initiating viewport and getter when calling `PickGumball`. Preserve `PreTransform` when the gesture relocates the pivot

## [04]-[GRIPS_AND_CAGES]

Grips edit an object through its control points, and cages deform objects a control captures:

| [INDEX] | [CAPABILITY]                | [SYMBOL]                  | [HEADER]       | [RHINOCOMMON]               |
| :-----: | :-------------------------- | :------------------------ | :------------- | :-------------------------- |
|  [01]   | Status of every grip        | `SetGripStatus`           | `Grips`        | `GripStatus`, while drawing |
|  [02]   | Delete of selected grips    | `DeleteGrips`             | `Grips`        | Absent                      |
|  [03]   | Selection across a replace  | `CRhinoCopyGripsHelper`   | `Grips`        | Absent                      |
|  [04]   | Grips moved to a new owner  | `RhinoUpdateGripOwner`    | `Grips`        | Absent                      |
|  [05]   | Cage grip by index          | `NurbsCageGrip`           | `Grips`        | Absent                      |
|  [06]   | Grip directions             | `SetGripDirections`       | `PointObject`  | `GetGripDirections`, no set |
|  [07]   | Drag constraints of a grip  | `AddDragConstraints`      | `PointObject`  | Absent                      |
|  [08]   | Transform of a moved grip   | `GetGripPointXform`       | `PointObject`  | Absent                      |
|  [09]   | Whole grip drag in one call | `DragGrip`                | `PointObject`  | Absent                      |
|  [10]   | Cage object                 | `CRhinoCageObject`        | `CageObject`   | `GetCageParameters` alone   |
|  [11]   | Cage geometry               | `ON_NurbsCage`            | `nurbssurface` | Absent                      |
|  [12]   | Cage with more points       | `ON_NurbsCage`            | `nurbssurface` | Absent                      |
|  [13]   | Surface through a cage      | `IsoSurface`              | `nurbssurface` | Absent                      |
|  [14]   | Cage as a morph control     | `CRhinoMorphControl`      | `CageObject`   | `AddMorphControl`, no cage  |
|  [15]   | Falloff of a morph          | `AddSphereLocalizer`      | `nurbssurface` | Absent                      |
|  [16]   | Capture of an object        | `RhinoCaptureObject`      | `CageObject`   | Absent                      |
|  [17]   | Captives of a control       | `m_captive_id`            | `nurbssurface` | Absent                      |
|  [18]   | Control of a captive        | `RhinoControlObject`      | `CageObject`   | Absent                      |
|  [19]   | Release of a captive        | `m_captive_id`            | `nurbssurface` | Absent                      |
|  [20]   | Captive grips               | `RhinoTurnOnCaptiveGrips` | `CageObject`   | Absent                      |
|  [21]   | Box to cage transform       | `ON_GetCageXform`         | `nurbssurface` | Absent                      |

- `ON_NurbsCage` declares `InsertKnot`, `IncreaseDegree`, `Trim`, `Extend`, `Reverse`, and `Transpose`, which no stub exports
- `ON_MorphControl` adds localizers for a control, sphere, cylinder, box, plane, and convex polygon

## [05]-[GESTURES]

`CRhinoGetPoint` and `CRhinoGetObject` run picks, and `CRhinoSnapContext` snaps to drawn geometry:

| [INDEX] | [CAPABILITY]              | [SYMBOL]                        | [HEADER]      | [RHINOCOMMON]              |
| :-----: | :------------------------ | :------------------------------ | :------------ | :------------------------- |
|  [01]   | Snaps off for one object  | `ProhibitObjectSnap`            | `GetPoint`    | `PermitObjectSnap` for all |
|  [02]   | Base object of a pick     | `SetBaseObjRef`                 | `GetPoint`    | Absent                     |
|  [03]   | Draw bounds while picking | `SetDynamicDrawBounds`          | `GetPoint`    | Absent                     |
|  [04]   | Shaded meshes in a pick   | `SetDrawsShadedMeshes`          | `GetPoint`    | Absent                     |
|  [05]   | SubD or offset constraint | `ConstrainEx`                   | `GetPoint`    | `Constrain`, no SubD       |
|  [06]   | Snapped pair of objects   | `CRhinoSnapEvent`               | `Snap`        | `OsnapEventType`, kind     |
|  [07]   | Tab lock of a direction   | `GetTabModeSettings`            | `GetPoint`    | Absent                     |
|  [08]   | Text at the cursor        | `SetStringPreview`              | `GetPoint`    | `NumberPreview`, numbers   |
|  [09]   | Elevator mode state       | `InElevatorMode`                | `GetPoint`    | `PermitElevatorMode`, set  |
|  [10]   | Picked edge of a brep     | `PointOnEdge`                   | `GetPoint`    | `PointOnBrep`, no edge     |
|  [11]   | Point snap when drawing   | `SnapToPoint`                   | `Snap`        | Absent                     |
|  [12]   | Curve snap when drawing   | `NearSnapToBezier`              | `Snap`        | Absent                     |
|  [13]   | Guide between snaps       | `CRhinoInferredCurve`           | `Snap`        | Absent                     |
|  [14]   | Pick filter of all picks  | `CRhinoPickFilter`              | `Pick`        | Absent                     |
|  [15]   | SubD component pick       | `PickSubDMeshFragment`          | `Pick`        | `PickContext`, no SubD     |
|  [16]   | Object list drag          | `CRhinoGetXform`                | `GetXform`    | `GetTransform`, no list    |
|  [17]   | Grip frame in a drag      | `SetGripFrameTransform`         | `GetXform`    | Absent                     |
|  [18]   | Number option with units  | `AddCommandOptionNumber`        | `Get`         | `AddOptionDouble`, plain   |
|  [19]   | Timeout with no wait      | `SetImmediateTimeout`           | `Get`         | `SetWaitDuration`, waits   |
|  [20]   | Task limit of a wait      | `SetMaxConcurrentTasks`         | `Get`         | `GetCancel`, no limit      |
|  [21]   | Choice of stacked objects | `RhinoChooseOneObject`          | `GetObject`   | Absent                     |
|  [22]   | Pick without children     | `EnableIgnoreHistoryDependents` | `GetObject`   | Absent                     |
|  [23]   | Keys and buttons held now | `RhinoGetAsyncKeyState`         | `Utilities`   | Absent                     |
|  [24]   | U and V indicators        | `SetShowUvIndicators`           | `AppSettings` | Absent                     |

- `RhinoGetAsyncKeyState` reads Command as `VK_CONTROL` and Option as `VK_MENU` on macOS, with no Input Monitoring permission
- `CRhinoDigitizerManager` connects and calibrates a digitizer, where `DigitizerPlugIn` sends its points and rays

## [06]-[DISPLAY_PIPELINE]

`CRhinoDisplayPipeline` draws a viewport through the `CRhinoDisplayEngine` its `Engine()` returns:

| [INDEX] | [CAPABILITY]             | [SYMBOL]                       | [HEADER]          | [RHINOCOMMON]                            |
| :-----: | :----------------------- | :----------------------------- | :---------------- | :--------------------------------------- |
|  [01]   | Metal device             | `GetMetalDevice`               | `DisplayPipeline` | Absent                                   |
|  [02]   | Metal command queue      | `GetMetalCommandQueue`         | `DisplayPipeline` | Absent                                   |
|  [03]   | Metal encoder of a frame | `GetMetalRenderCommandEncoder` | `DisplayPipeline` | Absent                                   |
|  [04]   | Frame number             | `DrawFrameBufferSerialNumber`  | `DisplayPipeline` | Absent                                   |
|  [05]   | Depth of a drawn frame   | `GetDepthBuffer`               | `DisplayPipeline` | `ZBufferCapture` redraws                 |
|  [06]   | Depth buffer copy        | `CopyDepthBufferTo`            | `DisplayPipeline` | Absent                                   |
|  [07]   | Saved depth buffer       | `SaveDepthBuffer`              | `DisplayPipeline` | Absent                                   |
|  [08]   | Projection change        | `PushProjection`               | `DisplayPipeline` | `Push2dProjection` alone                 |
|  [09]   | Lights of a frame        | `AddLight`, `ClearLights`      | `DisplayEngine`   | `GetLights`, read                        |
|  [10]   | Depth clear              | `ClearDepthBuffer`             | `DisplayEngine`   | Absent                                   |
|  [11]   | Pixels of any format     | `PixelFormat`                  | `DisplayEngine`   | `DisplayBitmap`, 8 bit                   |
|  [12]   | Filled 2D paths          | `Fill2dDisplayPath`            | `DisplayEngine`   | `Draw2dPolyline`, lines                  |
|  [13]   | Objects under a pixel    | `GetObjectAt`                  | `DisplayPipeline` | Absent                                   |
|  [14]   | Selection map            | `GetSelectionMap`              | `DisplayPipeline` | Absent                                   |
|  [15]   | Objects in a rectangle   | `GetVisibleObjects`            | `View`            | Absent                                   |
|  [16]   | Camera from an image     | `RhinoPerspectiveMatch`        | `Utilities`       | Absent                                   |
|  [17]   | Thick line state         | `IsThickDisplayActive`         | `Viewport`        | Absent                                   |
|  [18]   | Print tiles              | `DrawTileToDib`                | `PrintInfo`       | `ViewCapture`, no tiles                  |
|  [19]   | Own pipeline class       | `RegisterDisplayPipeline`      | `DisplayPipeline` | Absent                                   |
|  [20]   | Nested frame             | `DrawNestedFrame`              | `DisplayPipeline` | Absent                                   |
|  [21]   | Silhouette of an object  | `DrawSilhouette`               | `DisplayPipeline` | Absent                                   |
|  [22]   | Own list of objects      | `SetCustomDrawList`            | `DisplayPipeline` | Absent                                   |
|  [23]   | Detail under motion      | `SetLevelOfDetail`             | `DisplayPipeline` | Absent                                   |
|  [24]   | Wire mask                | `GetWiresAlphaMask`            | `DisplayPipeline` | Absent                                   |
|  [25]   | Zebra per call           | `DrawZebraPreview`             | `DisplayPipeline` | `DrawZebraPreview`                       |
|  [26]   | Curvature color per call | `DrawCurvaturePreview`         | `DisplayPipeline` | `DrawCurvaturePreview`                   |
|  [27]   | Draft angle per call     | `DrawDraftAnglePreview`        | `DisplayPipeline` | `DrawDraftAnglePreview`                  |
|  [28]   | Technical wires          | `DrawTechnicalWires`           | `DisplayEngine`   | Absent                                   |
|  [29]   | Captured frame drawn     | `DrawCapturedFrame`            | `DisplayEngine`   | Absent                                   |
|  [30]   | Multisample mode set     | `SetMultiSampleMode`           | `DisplayEngine`   | Absent                                   |
|  [31]   | Kerned text              | `DrawString`                   | `DisplayEngine`   | Absent                                   |
|  [32]   | Conduit binding replaced | `ReplaceBinding`               | `DisplayConduit`  | `Bind`, no replace                       |
|  [33]   | Scoped drawing transform | `SetObjectTransform`           | `DisplayPipeline` | `PushModelTransform` for submitted draws |
|  [34]   | Viewport model pose      | `SetModelXform`                | `Viewport`        | Absent                                   |
|  [35]   | Depth image on the CPU   | `ON_DepthImage`                | `plus_idimage`    | `HiddenLineDrawing` lines                |

- Managed `DrawZebraPreview`, `DrawCurvaturePreview`, and `DrawDraftAnglePreview` read application settings, `DrawEmapPreview` alone takes its own
- `DisplayBitmap` holds 8-bit color, and `PixelFormat` adds float formats with a stride and a `CRhinoCacheHandle`
- `GetObjectsAlphaMask` selects objects where `GetWiresAlphaMask` selects wires
- Use `DrawRoundedRectangle` for independent corner radii in screen pixels. The stroke lies inside the specified extent

Choose the stage according to visibility and invalidation.

- `PostDrawObjects` preserves depth reads and writes. `DrawForeground` runs with depth off. `DrawOverlay` serves temporary feedback
- `RedrawOverlays` can reuse the preceding model frame. A camera, projection, mode, or earlier draw stage requires a view redraw
- `PostProcessFrameBuffer` adds a readback per enabled frame. Scope the callback to capture and hand off copied pixels for processing
- Treat a Rhino Metal encoder as borrowed for its draw callback. End and submit work on encoders your code creates
- Pair depth with the source viewport, projection, extent and frame serial. A depth read from a new redraw belongs to the new frame

## [07]-[DISPLAY_MODES]

`RhinoSdkDisplayAttrsMgr.h` stores modes, and `rhinoSdkDisplayPipelineAttributes.h` declares settings of one mode:

| [INDEX] | [CAPABILITY]                | [SYMBOL]                     | [RHINOCOMMON]                                  |
| :-----: | :-------------------------- | :--------------------------- | :--------------------------------------------- |
|  [01]   | Mode settings as rows       | `SaveProfile`, `LoadProfile` | `ExportToFile`, whole file                     |
|  [02]   | Factory settings of a mode  | `GetBuiltInDefaults`         | Absent                                         |
|  [03]   | Mode id                     | `SetUuid`                    | Absent                                         |
|  [04]   | Mode kept between sessions  | `m_bProfilePersistent`       | Absent                                         |
|  [05]   | Pipeline class of a mode    | `SetPipelineId`              | `PipelineLocked`, state alone                  |
|  [06]   | Views rebuilt for a class   | `ResetViewPipelines`         | Absent                                         |
|  [07]   | Every override of an object | `m_dmref`                    | `GetDisplayModeOverride`, effective mode by id |
|  [08]   | Default override removed    | `m_dmref`                    | `RemoveDisplayModeOverride`, every entry       |

- `rhinoSdkDoc.h` declares `ResetViewPipelines`, and `opennurbs_3dm_attributes.h` declares `m_dmref`
- `ObjectAttributes.RemoveDisplayModeOverride(id)` clears one viewport's entry, and `Guid.Empty` or no argument clears the whole `m_dmref` list
- `GetDisplayModeOverride(id)` answers the default entry for a viewport with none of its own, as `FindDisplayMaterialRef` matches a nil viewport

## [08]-[RENDER]

`IRhRdkRenderWindow` holds a render and its channels, and `CRhRdkContent` a material, environment, or texture:

| [INDEX] | [CAPABILITY]         | [SYMBOL]                   | [HEADER]                   | [RHINOCOMMON]         |
| :-----: | :------------------- | :------------------------- | :------------------------- | :-------------------- |
|  [01]   | Updates paused       | `CRhRdkDisplayUpdate`      | `RhRdkPlugIn`              | Absent                |
|  [02]   | Selected contents    | `CRhRdkSdkContentSelector` | `RhRdkPlugIn`              | Absent                |
|  [03]   | Need for a bake      | `RhRdkNeedsTextureBaking`  | `RhRdkPlugIn`              | Absent                |
|  [04]   | Texture bake         | `RhRdkBakeTexture`         | `RhRdkPlugIn`              | `BakeFor`, renderers  |
|  [05]   | Data on a content    | `AttachCustomUserData`     | `RhRdkContent`             | Absent                |
|  [06]   | Window for a view    | `IRhRdkRenderWindow::New`  | `IRhRdkRenderWindow`       | `Create`, no view     |
|  [07]   | Reason a save failed | `FileResult`               | `IRhRdkRenderWindow`       | `SaveRenderImageAs`   |
|  [08]   | Channel pixel size   | `AddChannel`               | `IRhRdkRenderWindow`       | `AddChannel`, no size |
|  [09]   | Channel block read   | `GetValueRect`             | `IRhRdkRenderWindow`       | `GetValues`, floats   |
|  [10]   | Channel block write  | `SetValueRect`             | `IRhRdkRenderWindow`       | `SetValues`, RGBA     |
|  [11]   | Effects on a window  | `IRhRdkPostEffectPipeline` | `RhRdkNewPostEffectPlugIn` | `PostEffectPipeline`  |
|  [12]   | Overlay images       | `CRhinoRenderOverlays`     | `RenderOverlays`           | Absent                |
|  [13]   | Combined overlays    | `CombineOverlays`          | `RenderOverlays`           | Absent                |
|  [14]   | Session by id        | `RhRdkFindRenderSession`   | `RhRdkPlugIn`              | `FromSessionId`       |

- Calculate estimates and previews from a disposable `RenderSettings.Duplicate()`. Assigning document render settings raises change events
- `RenderWindow.Channel.GetValues` reads a rectangle into `ref float[]`. `SetValues` takes `Color4f[]` or a `PixelBuffer`
- `RenderWindow.SaveRenderImageAs` returns a `bool`, and `RenderWindow.FromSessionId` returns a window with no session status
- `PostEffectPipeline` exists inside a running effect alone
- Use `PostEffectDataFromId` and `MovePostEffectBefore` for stored effect entries. Registering a factory leaves a document's list unchanged
- Use public native `ON_PostEffects::AddPostEffect` when an authored effect needs an entry and the managed collection cannot insert it
- `RhRdk_RDP_DisplayPipeline.h` exposes `PushDynamicMeshes`, `OnPreDrawObjects` and `OnPostDrawObjects` missing from `RealtimeDisplayMode`
- Stubs lack `RhinoRenderDrawWiresInDIB`, and `RenderWindow.AddWireframeChannel` draws wires in its place

Retain document, render session and camera identity when opening a frame. Request guide channels before rendering and inspect the channels the engine supplied. A valid all-zero channel differs from an unavailable one.

- Keep the raw scene-linear channels, the graded picture, and the display transform distinct
- Read host channel blocks within their ownership scope. Grade and export from owned pixels or textures with a completion dependency
- On Metal, use `RenderWindow.ChannelGPU.TextureHandleMetal()` for an available GPU channel. Its documented retained handle needs release
- Use each channel's extent and interpretation. Integer identities need discrete sampling, while depth and optical values need their declared units
- Keep progressive updates bound to the session and capture revision. Use terminal session status to decide when to run completed-frame work
- Store a viewport mode, camera and picture look under their own identities. A change to one can keep the others

## [09]-[DOCUMENT]

`CRhinoDoc` and its `CRhinoDocProperties` hold document state:

| [INDEX] | [CAPABILITY]              | [SYMBOL]                           | [HEADER]        | [RHINOCOMMON]                                     |
| :-----: | :------------------------ | :--------------------------------- | :-------------- | :------------------------------------------------ |
|  [01]   | Snapshot saved or deleted | `SaveSnapshot`, `DeleteSnapshot`   | `DocProperties` | `SnapshotTable.Save`, `Delete`                    |
|  [02]   | Snapshot restored         | `RestoreSnapshot`                  | `DocProperties` | `SnapshotTable.Restore`                           |
|  [03]   | Clients of a snapshot     | `SnapshotsClients`                 | `DocProperties` | `SnapshotTable.RegisteredClients`, `GetClientIds` |
|  [04]   | Camera of a snapshot      | `SnapshotsGetView`                 | `DocProperties` | Absent                                            |
|  [05]   | Snapshot thumbnail        | `SnapshotGetThumbnail`             | `DocProperties` | `SnapshotTable.GetThumbnail`                      |
|  [06]   | User text of a snapshot   | `SnapshotsGetUserStrings`          | `DocProperties` | `SnapshotTable.GetUserStrings`, `SetUserString`   |
|  [07]   | State held, then restored | `SnapshotsTemporarySave`           | `DocProperties` | Absent                                            |
|  [08]   | Client data of a snapshot | `SnapshotsClientData`              | `DocProperties` | Absent                                            |
|  [09]   | Write in progress         | `WriteFileInProgress`              | `Doc`           | Absent                                            |
|  [10]   | Reason a write failed     | `WriteFailedReason`                | `FileOptions`   | Absent                                            |
|  [11]   | Path a write used         | `WriteFile`                        | `Doc`           | `WriteFile`, result alone                         |
|  [12]   | Write without textures    | `SetIncludeTextures`               | `FileOptions`   | Absent                                            |
|  [13]   | Write through a temp file | `SetUseTemporaryFileAndRename`     | `FileOptions`   | Absent                                            |
|  [14]   | Write marked as autosave  | `SetIsAutosave`                    | `FileOptions`   | Absent                                            |
|  [15]   | Undo memory culled        | `CullUndoRecords`                  | `Doc`           | `ClearUndoRecords`, all                           |
|  [16]   | Layer new dimensions take | `SetUseDimensionLayer`             | `DocProperties` | Absent                                            |
|  [17]   | Missing fonts             | `DocumentMissingFontTest`          | `Doc`           | Absent                                            |
|  [18]   | Tenuous block kept        | `PromoteTenuousInstanceDefinition` | `Instance`      | `IsTenuous`, state alone                          |
|  [19]   | Look of a linked layer    | `FindReferenceFileLayer`           | `instance`      | Absent                                            |

- `SnapshotTable.Save` replaces a same-name snapshot and clears its user strings. Read and restore metadata when updating a snapshot in place
- `SnapshotTable.Restore` accepts a client subset and independent switches for animation and unsaved state warnings
- `File3dm.AllNamedSnapshots` reads and edits snapshots in a model archive
- Use `File3dm` tables to inspect archive lights, section styles and page view groups without opening a live model
- Use `RhinoDoc.NamedSelections` for live sets of picked parts. Resolve object and subobject references in the same model before reuse

## [10]-[HISTORY]

`CRhinoHistoryRecord` links an object to its inputs:

| [INDEX] | [CAPABILITY]                 | [SYMBOL]                | [HEADER]             | [RHINOCOMMON]                  |
| :-----: | :--------------------------- | :---------------------- | :------------------- | :----------------------------- |
|  [01]   | Recording paused in a scope  | `PushRecordSetting`     | `ObjectHistory`      | `HistorySettings`, global      |
|  [02]   | Children replayed on demand  | `UpdateDescendants`     | `ObjectHistory`      | Absent                         |
|  [03]   | Missing parents              | `MissingAntecedents`    | `HistoryRecordTable` | Absent                         |
|  [04]   | Every child of an object     | `GetHistoryDescendants` | `HistoryRecordTable` | Absent                         |
|  [05]   | Parent test                  | `IsAntecedent`          | `HistoryRecordTable` | Absent                         |
|  [06]   | Broken records               | `CheckForBrokenRecords` | `ObjectHistory`      | Absent                         |
|  [07]   | Transform list read          | `GetXformValues`        | `object_history`     | `TryGetTransform`, one         |
|  [08]   | Geometry list read           | `GetGeometryValues`     | `object_history`     | Absent                         |
|  [09]   | Transform list set           | `SetXformValues`        | `Command`            | `SetTransorm`, one             |
|  [10]   | Geometry list set            | `SetGeometryValues`     | `Command`            | Absent                         |
|  [11]   | Edge chain input             | `GetPolyEdgeValue`      | `HistoryRecordTable` | Absent                         |
|  [12]   | SubD edge chain input        | `GetSubDEdgeChainValue` | `HistoryRecordTable` | Absent                         |
|  [13]   | Result as a cage or ordinate | `CRhinoObjectPair`      | `Command`            | `ReplayHistoryResult`, no cage |

- Header text of `UpdateDescendants` marks it an unsupported expert tool

## [11]-[EVENTS]

Register and enable `CRhinoEventWatcher` for its virtual methods. Subclasses of `CRhinoEventWatcherEx` override `Notify`. Render events use `CRhRdkEventWatcher` or `IRhRdkRenderWindow::IEventWatcher`.

| [INDEX] | [EVENT]                           | [SYMBOL]                                | [HEADER]             | [RHINOCOMMON]                      |
| :-----: | :-------------------------------- | :-------------------------------------- | :------------------- | :--------------------------------- |
|  [01]   | Layer delete, with a veto         | `DeleteLayerCheck`                      | `EventWatcher`       | `LayerTableEvent`, no veto         |
|  [02]   | Object replaced, after the fact   | `OnObjectReplaced`                      | `EventWatcher`       | `ReplaceRhinoObject`, before it    |
|  [03]   | Object meshed                     | `OnUpdateObjectMesh`                    | `EventWatcher`       | Absent                             |
|  [04]   | Command alias changed             | `AliasTableEvent`                       | `EventWatcher`       | Absent                             |
|  [05]   | Selection change in one notice    | `CRhinoOnChangeObjectSelectState`       | `EventWatcher`       | `SelectObjects`, in parts          |
|  [06]   | File read, before views update    | `CRhinoOnBeforePostReadViewUpdate`      | `EventWatcher`       | `EndOpenDocumentInitialViewUpdate` |
|  [07]   | Modeless panel document changed   | `CRhinoModelessUserInterfaceDocChanged` | `EventWatcher`       | Absent                             |
|  [08]   | Target document changed           | `CRhinoTargetDocChanged`                | `EventWatcher`       | Absent                             |
|  [09]   | Toolbar file or macro changed     | `CRhinoUiFileEvent`                     | `EventWatcher`       | Absent                             |
|  [10]   | Display mode settings written     | `CRhinoDisplayModeSettingsChanged`      | `EventWatcher`       | Absent                             |
|  [11]   | Render display updates paused     | `OnDisplayUpdateBegin`                  | `RhRdkEventWatcher`  | Absent                             |
|  [12]   | Render setting changed            | `OnRenderingSettingsChanged`            | `RhRdkEventWatcher`  | `Sun.Changed`, per setting         |
|  [13]   | Contents selected                 | `OnContentSelection`                    | `RhRdkEventWatcher`  | Absent                             |
|  [14]   | Content added by a person         | `OnContentAddedByUser`                  | `RhRdkEventWatcher`  | `ContentAdded`, every cause        |
|  [15]   | Content deletes itself            | `OnContentAutoDeletion`                 | `RhRdkEventWatcher`  | Absent                             |
|  [16]   | Content notes changed             | `OnContentNotesChanged`                 | `RhRdkEventWatcher`  | `ContentRenamed`, name alone       |
|  [17]   | Content factory added or deleted  | `OnFactoryAdded`, `OnFactoryDeleted`    | `RhRdkEventWatcher`  | Absent                             |
|  [18]   | Decal changed                     | `OnDecalAdded`, `OnDecalModified`       | `RhRdkEventWatcher`  | Absent                             |
|  [19]   | Render finished                   | `OnRenderingFinished`                   | `RhRdkEventWatcher`  | Absent                             |
|  [20]   | Render engine busy                | `OnRenderEngineStateChanged`            | `RhRdkEventWatcher`  | Absent                             |
|  [21]   | Object texture mapping changed    | `OnModifyObjectTextureMapping`          | `RhRdkEventWatcher`  | `TextureMappingEvent`, table       |
|  [22]   | Custom render meshes changed      | `OnCustomRenderMeshesChanged`           | `RhRdkEventWatcher`  | Absent                             |
|  [23]   | Post effect settings changed      | `OnPostEffectSettingsChanged`           | `RhRdkEventWatcher`  | Absent                             |
|  [24]   | Asynchronous bake completed       | `OnCustomEvent`                         | `RhRdkEventWatcher`  | Absent                             |
|  [25]   | Render window channel or progress | `OnRenderWindowEvent`                   | `IRhRdkRenderWindow` | Absent                             |

- `RhinoDoc.EndOpenDocumentInitialViewUpdate` fires after the view update
- `CRhRdkEventWatcher` reports tags through `OnContentTagsChanged` and decal removal through `OnDecalDeleted`
- Match `OnCustomEvent` against `uuidEventAsynchronousBakingCompleted` from `RhRdkUuids.h`
- `RhinoEnableContinuousMainLoop` of `rhinoSdkEventWatcher.h` keeps `RhinoApp.MainLoop` firing while Rhino is idle

## [12]-[MODELING]

Thread-safe operations on private openNURBS geometry can run on the calling thread without document access.

| [INDEX] | [CAPABILITY]                | [SYMBOL]                                 | [HEADER]    | [RHINOCOMMON]             |
| :-----: | :-------------------------- | :--------------------------------------- | :---------- | :------------------------ |
|  [01]   | Loft ends straight or loose | `RhinoSdkLoftEx`                         | `Loft`      | `CreateFromLoft`, tangent |
|  [02]   | Normal offset by station    | `RhinoOffsetCurveNormal`                 | `Utilities` | `OffsetNormalToSurface`   |
|  [03]   | Radius spline               | `RhinoMakeRadiusSpline`                  | `Utilities` | Absent                    |
|  [04]   | Straightened brep           | `RhinoStraightenBrep`                    | `Utilities` | Absent                    |
|  [05]   | Surface without kinks       | `RhinoMakeG1Surface`                     | `Utilities` | Absent                    |
|  [06]   | Piecewise linear curve      | `RhinoMakePiecewiseLinearCurve`          | `Utilities` | Absent                    |
|  [07]   | Piecewise linear surface    | `RhinoMakePiecewiseLinearSurface`        | `Utilities` | Absent                    |
|  [08]   | Blend across many edges     | `RhinoMakeMultiBlend`                    | `Utilities` | Absent                    |
|  [09]   | Marked edges combined       | `RhinoBrepCombineMarkedVerticesAndEdges` | `Utilities` | Absent                    |
|  [10]   | Edge chain tangents         | `CRhinoPolyEdge`                         | `PolyEdge`  | Absent                    |
|  [11]   | Curve on surface solver     | `RhinoCurveOnSurfaceSolver`              | `Utilities` | `CreateCurveOnSurface`    |
|  [12]   | Overlap modes               | `RhinoGetOverlaps`                       | `Overlap`   | `GetOverlaps`, one mode   |
|  [13]   | SubD changed while dragging | `SetDynamicDisplayForExperts`            | `SubD`      | Absent                    |

- `Curve.OffsetNormalToSurface` takes one height, and `NurbsSurface.CreateCurveOnSurface` one tolerance for every point
- `RhinoSdkSpaceMorph.h` exposes `CRhinoBendSpaceMorph::SetNonAttenuated`, which `BendSpaceMorph` lacks
- `CRhinoFlowSpaceMorph` supports `SetRadii`, `m_bStairlike` and a target surface beyond the curve inputs of `FlowSpaceMorph`
- `RhinoIntersectCurveImplicitFunction` and `RhinoIntersectSurfaceImplicitFunction` always return false

## [13]-[MESHES]

`rhinoSdkMeshUtilities.h` declares the mesh functions and edge sliders.

| [INDEX] | [CAPABILITY]                  | [SYMBOL]                                           | [RHINOCOMMON]                   |
| :-----: | :---------------------------- | :------------------------------------------------- | :------------------------------ |
|  [01]   | Vertex collapsed into another | `RhinoCollapseMeshVertex`                          | `CollapseEdge`, one edge        |
|  [02]   | One face collapsed            | `RhinoCollapseMeshFace`                            | `CollapseFacesByArea`, by size  |
|  [03]   | Chosen edges welded           | `RhinoWeldMeshEdges`                               | `Weld`, by angle                |
|  [04]   | Edge split at many points     | `RhinoSplitMeshEdge`                               | `SplitEdge`, one point          |
|  [05]   | Join that keeps attributes    | `RhinoJoinMeshesPreservingVertexAttributes`        | `Append`, matching ones         |
|  [06]   | Missing attributes added      | `RhinoMeshAddMissingVertexAttributes`              | Absent                          |
|  [07]   | Voronoi area per vertex       | `MeshVoronoiAreas`                                 | Absent                          |
|  [08]   | Gaussian at naked vertices    | `RhinoDiscreteGaussianMeshCurvatureIncludingNaked` | `ComputeCurvatureApproximation` |
|  [09]   | Laplacian of a vertex field   | `RhinoApplyTopologyLaplacianToScalar`              | Absent                          |
|  [10]   | Principal curvature computed  | `RhinoComputePrincipalMeshCurvatures`              | `PrincipalCurvatures`, stored   |
|  [11]   | Mesh edges slid along faces   | `RhinoMeshEdgeSlider`                              | Absent                          |
|  [12]   | SubD edges slid along faces   | `RhinoSubDEdgeSlider`                              | Absent                          |

- `Mesh.ComputeCurvatureApproximation` gives NaN at naked vertices and unreliable values at nonmanifold vertices
- For mean curvature at naked vertices, use `RhinoDihedralMeanMeshCurvatureIncludingNaked`
- `RhinoDiscreteGaussianMeshCurvature` alone returns the global angle defect, which no managed member computes
- Stubs lack `RhinoInsetMeshFace` and `RhinoInsetSubDFace`, and `Brep.InsetFaces` takes breps alone

## [14]-[OPENNURBS]

openNURBS members work on geometry with no document open:

| [INDEX] | [CAPABILITY]                | [SYMBOL]                     | [HEADER]   | [RHINOCOMMON]               |
| :-----: | :-------------------------- | :--------------------------- | :--------- | :-------------------------- |
|  [01]   | SubD faces split            | `SplitFace`                  | `subd`     | Absent                      |
|  [02]   | SubD faces extruded         | `ExtrudeComponents`          | `subd`     | Absent                      |
|  [03]   | SubD edges spun or expanded | `SpinEdge`, `ExpandEdges`    | `subd`     | Absent                      |
|  [04]   | SubD holes bridged          | `AutoBridge`                 | `subd`     | Absent                      |
|  [05]   | SubD holes filled           | `AutoMultiPatch`             | `subd`     | Absent                      |
|  [06]   | SubD made symmetric         | `MakeSymmetric`              | `subd`     | Absent                      |
|  [07]   | NURBS patch per SubD region | `GetSurfaceNurbs`            | `subd`     | `ToBrep`, no region         |
|  [08]   | Symmetry of a curve         | `ON_Symmetry`                | `symmetry` | Absent                      |
|  [09]   | Curve made symmetric        | `ON_Symmetry`                | `symmetry` | Absent                      |
|  [10]   | Surface intersection events | `IntersectSurface`           | `surface`  | `SurfaceSurface`, curves    |
|  [11]   | Closest points of meshes    | `ON_GetMeshMeshClosestPoint` | `mesh`     | Absent                      |
|  [12]   | Cancellable mesh tree       | `MeshTree`                   | `mesh`     | Absent                      |
|  [13]   | Shared curve tree           | `SharedCurveTree`            | `curve`    | Absent                      |
|  [14]   | Bent brep face              | `ON_BendBrepFace`            | `brep`     | Absent                      |
|  [15]   | Brep edge collapsed         | `CollapseEdge`               | `brep`     | Absent                      |
|  [16]   | Nested polycurves removed   | `RemoveNesting`              | `brep`     | Absent                      |
|  [17]   | Morph by a point lattice    | `ON_BezierCageMorph`         | `bezier`   | `MeshCageMorph`, meshes     |
|  [18]   | Decal changed in place      | `UpdateDecal`                | `decals`   | `Decals.Add`, no edit       |
|  [19]   | Decal order                 | `MoveDecalAfter`             | `decals`   | Absent                      |
|  [20]   | Text as meshes              | `GetOutlineMesh`             | `font`     | `CreateTextOutlines`, lines |
|  [21]   | Kerning of a font           | `GetGlyphListKerningOffsets` | `font`     | Absent                      |

- `Decals.Remove` removes a decal and `Decal.IsVisible` reads its visibility
- `MxBooleanOptions::m_complete_open_cuts` in `opennurbs_plus_meshbooleans_impl.h` extends cuts to a border or another cut
- `Mesh.Split` and `Mesh.SelfSplit` read `CompleteOpenCuts`. Mesh Booleans ignore it on `MeshBooleanOptions` derived from `MeshSplitOptions`
