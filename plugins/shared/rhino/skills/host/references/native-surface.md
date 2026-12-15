# [NATIVE_SURFACE]

Covers the choice between a native and a managed route to a Rhino capability.

## [01]-[SOURCES]

Facts hold for C++ SDK `9.4.26348.18001` and RhinoCommon `9.4.26348.18002`, which are one nightly, and cells read as follows:
- `RHINO_SDK_CPP_ROOT` holds headers in `inc/` and `openNURBS/` and link stubs in `lib/`
- Header cell `GetPoint` names `rhinoSdkGetPoint.h`, spelled `RhinoSdk` in some files, and lowercase `subd` names `opennurbs_subd.h`
- Header cells starting `RhRdk` or `IRhRdk` hold a whole file name without `.h`
- RhinoCommon cells hold `Absent`, or the member covering part of a capability with its limit after a comma
- Export cells hold a `libs/cpp/rhino` function without its `rasm_rhino_` prefix, or `None` where no export reaches a capability

Rows decide a route:
- Managed member covers the operation -> RhinoCommon
- `Absent`, or a limit the task meets, beside an export -> that export
- `None` -> new export over the row's symbol, in the header of its prefix

Export prefixes name their header under `libs/cpp/rhino/`, except `input_pick_filter_register` in `document/document.h`:

| [INDEX] | [PREFIX]                                                              | [HEADER]                |
| :-----: | :-------------------------------------------------------------------- | :---------------------- |
|  [01]   | `host_`                                                               | `interactive/hosts.h`   |
|  [02]   | `display_list_`                                                       | `interactive/lists.h`   |
|  [03]   | `gumball_`                                                            | `interactive/gumball.h` |
|  [04]   | `input_`                                                              | `interactive/input.h`   |
|  [05]   | `cages_`                                                              | `modeling/cages.h`      |
|  [06]   | `morph_`                                                              | `modeling/morphs.h`     |
|  [07]   | `modeling_`                                                           | `modeling/modeling.h`   |
|  [08]   | `display_`, `view_`, `depth_`, `zebra_`, `curvature_`, `draft_angle_` | `viewport/display.h`    |
|  [09]   | `render_`, `content_`, `texture_`, `post_effect_`                     | `render/render.h`       |
|  [10]   | `document_`                                                           | `document/document.h`   |
|  [11]   | `events_`                                                             | `events/events.h`       |

## [02]-[INTERFACE_OBJECTS]

`CRhinoUserInterfaceObject` draws and takes input in a viewport, and `CRhinoWidget` belongs to a document:

| [INDEX] | [CAPABILITY]               | [SYMBOL]                            | [HEADER]              | [RHINOCOMMON]                | [EXPORT]     |
| :-----: | :------------------------- | :---------------------------------- | :-------------------- | :--------------------------- | :----------- |
|  [01]   | Wheel and trackpad scroll  | `OnMouseWheel`, `OnTrackpadScroll`  | `UserInterfaceObject` | Absent                       | `host_add`   |
|  [02]   | Keys typed on an object    | `OnKeyDown`, `OnCharacter`          | `UserInterfaceObject` | `UserInterfaceTextBox` alone | `host_add`   |
|  [03]   | Keyboard focus set         | `SetKeyboardFocus`                  | `UserInterfaceObject` | `ClearKeyboardFocus`, no set | `host_focus` |
|  [04]   | Focus move to a sibling    | `MoveKeyboardFocusToSibling`        | `UserInterfaceObject` | Absent                       | `host_add`   |
|  [05]   | Order by camera depth      | `CameraDepth`                       | `UserInterfaceObject` | `DisplayOrder`, fixed value  | `host_add`   |
|  [06]   | One viewport by id         | `BindToViewport`                    | `UserInterfaceObject` | `BoundToActiveView`, no id   | `host_add`   |
|  [07]   | Frames until motion ends   | `Animate`, `CRhinoAnimatingDouble`  | `UserInterfaceObject` | Absent                       | None         |
|  [08]   | Mouse capture              | `SetMouseCapture`                   | `UserInterfaceObject` | Absent                       | `host_add`   |
|  [09]   | Cursor over an object      | `SetCursor`                         | `UserInterfaceObject` | Absent                       | `host_add`   |
|  [10]   | Text box selection         | `SetSelection`, `SetSelectionColor` | `UserInterfaceObject` | `CaretPosition`, no range    | `host_add`   |
|  [11]   | Text box clipboard         | `CopyToClipboard`, `SelectedText`   | `UserInterfaceObject` | Absent                       | None         |
|  [12]   | Document widget with grips | `RhCreateWidget`, `AddToDrawCache`  | `Widget`              | Absent                       | `host_add`   |
|  [13]   | Widgets of an object       | `RhFindWidgetsAssociatedWithObject` | `Widget`              | Absent                       | None         |

- `display_list_*` exports define what a host of `host_add` draws and picks
- `SetCursor` takes an `NSCursor` on macOS

## [03]-[GUMBALL]

`rhinoSdkGumball.h` declares the native gumball, and `GumballObject` and `GumballDisplayConduit` cover part of it:

| [INDEX] | [CAPABILITY]                     | [SYMBOL]                                      | [RHINOCOMMON]                  | [EXPORT]             |
| :-----: | :------------------------------- | :-------------------------------------------- | :----------------------------- | :------------------- |
|  [01]   | Frame of a brep or extrusion     | `SetFromBrepObject`, `SetFromExtrusionObject` | `SetFromExtrusion`, no object  | `gumball_frame_read` |
|  [02]   | Frame of a mesh or SubD          | `SetFromMeshObject`, `SetFromSubDObject`      | Absent                         | `gumball_frame_read` |
|  [03]   | Frame of a morph control         | `SetFromMorphControlObject`                   | Absent                         | `gumball_frame_read` |
|  [04]   | Scale lengths from an object     | `SetScaleFromBrepObject`                      | Absent                         | `gumball_frame_read` |
|  [05]   | U, V, and N directions of a grip | `SetUvnExtraordinaryDirections`               | Absent                         | `gumball_drag_run`   |
|  [06]   | Frame drag to a point            | `GetDragToPoint`, `DragTo`                    | `UpdateGumball`, conduit alone | `gumball_drag_run`   |
|  [07]   | Gumball menu                     | `ShowPopUpMenu`, `RespondToPopUpMenuItem`     | Absent                         | `gumball_drag_run`   |
|  [08]   | Menu choice as command text      | `GetCommandLineString`                        | Absent                         | None                 |
|  [09]   | Base relocation                  | `RelocateBaseGumball`                         | `InRelocate`, state alone      | `gumball_drag_run`   |
|  [10]   | Draw without a conduit           | `DrawStaticGumball`, `DrawDynamicGumball`     | Absent                         | `gumball_drag_run`   |
|  [11]   | Whole drag in one call           | `DragGumball`                                 | Absent                         | None                 |

## [04]-[GRIPS_AND_CAGES]

Grips edit an object through its control points, and cages deform objects a control captures:

| [INDEX] | [CAPABILITY]                | [SYMBOL]                  | [HEADER]       | [RHINOCOMMON]               | [EXPORT]                     |
| :-----: | :-------------------------- | :------------------------ | :------------- | :-------------------------- | :--------------------------- |
|  [01]   | Status of every grip        | `SetGripStatus`           | `Grips`        | `GripStatus`, while drawing | `host_add`                   |
|  [02]   | Delete of selected grips    | `DeleteGrips`             | `Grips`        | Absent                      | `host_add`                   |
|  [03]   | Selection across a replace  | `CRhinoCopyGripsHelper`   | `Grips`        | Absent                      | `cages_cage_set`             |
|  [04]   | Grips moved to a new owner  | `RhinoUpdateGripOwner`    | `Grips`        | Absent                      | None                         |
|  [05]   | Cage grip by index          | `NurbsCageGrip`           | `Grips`        | Absent                      | None                         |
|  [06]   | Grip directions             | `SetGripDirections`       | `PointObject`  | `GetGripDirections`, no set | `host_add`                   |
|  [07]   | Drag constraints of a grip  | `AddDragConstraints`      | `PointObject`  | Absent                      | `host_add`                   |
|  [08]   | Transform of a moved grip   | `GetGripPointXform`       | `PointObject`  | Absent                      | `host_add`                   |
|  [09]   | Whole grip drag in one call | `DragGrip`                | `PointObject`  | Absent                      | None                         |
|  [10]   | Cage object                 | `CRhinoCageObject`        | `CageObject`   | `GetCageParameters` alone   | `cages_cage_set`             |
|  [11]   | Cage geometry               | `ON_NurbsCage`            | `nurbssurface` | Absent                      | `cages_cage_read`            |
|  [12]   | Cage with more points       | `ON_NurbsCage`            | `nurbssurface` | Absent                      | `cages_cage_refine`          |
|  [13]   | Surface through a cage      | `IsoSurface`              | `nurbssurface` | Absent                      | `cages_cage_surface_read`    |
|  [14]   | Cage as a morph control     | `CRhinoMorphControl`      | `CageObject`   | `AddMorphControl`, no cage  | `cages_morph_control_create` |
|  [15]   | Falloff of a morph          | `AddSphereLocalizer`      | `nurbssurface` | Absent                      | `cages_morph_control_create` |
|  [16]   | Capture of an object        | `RhinoCaptureObject`      | `CageObject`   | Absent                      | `cages_captives_capture`     |
|  [17]   | Captives of a control       | `m_captive_id`            | `nurbssurface` | Absent                      | `cages_captives_read`        |
|  [18]   | Control of a captive        | `RhinoControlObject`      | `CageObject`   | Absent                      | `cages_captives_read`        |
|  [19]   | Release of a captive        | `m_captive_id`            | `nurbssurface` | Absent                      | `cages_captive_release`      |
|  [20]   | Captive grips               | `RhinoTurnOnCaptiveGrips` | `CageObject`   | Absent                      | None                         |
|  [21]   | Box to cage transform       | `ON_GetCageXform`         | `nurbssurface` | Absent                      | None                         |

- `ON_NurbsCage` declares `InsertKnot`, `IncreaseDegree`, `Trim`, `Extend`, `Reverse`, and `Transpose`, which no stub exports
- `ON_MorphControl` adds localizers for a control, sphere, cylinder, box, plane, and convex polygon

## [05]-[GESTURES]

`CRhinoGetPoint` and `CRhinoGetObject` run picks, and `CRhinoSnapContext` snaps to drawn geometry:

| [INDEX] | [CAPABILITY]              | [SYMBOL]                        | [HEADER]      | [RHINOCOMMON]              | [EXPORT]                     |
| :-----: | :------------------------ | :------------------------------ | :------------ | :------------------------- | :--------------------------- |
|  [01]   | Snaps off for one object  | `ProhibitObjectSnap`            | `GetPoint`    | `PermitObjectSnap` for all | `input_point_guide`          |
|  [02]   | Base object of a pick     | `SetBaseObjRef`                 | `GetPoint`    | Absent                     | `input_point_guide`          |
|  [03]   | Draw bounds while picking | `SetDynamicDrawBounds`          | `GetPoint`    | Absent                     | `input_point_guide`          |
|  [04]   | Shaded meshes in a pick   | `SetDrawsShadedMeshes`          | `GetPoint`    | Absent                     | `input_point_guide`          |
|  [05]   | SubD or offset constraint | `ConstrainEx`                   | `GetPoint`    | `Constrain`, no SubD       | `input_point_guide`          |
|  [06]   | Snapped pair of objects   | `CRhinoSnapEvent`               | `Snap`        | `OsnapEventType`, kind     | `input_snap_read`            |
|  [07]   | Tab lock of a direction   | `GetTabModeSettings`            | `GetPoint`    | Absent                     | `input_snap_read`            |
|  [08]   | Text at the cursor        | `SetStringPreview`              | `GetPoint`    | `NumberPreview`, numbers   | None                         |
|  [09]   | Elevator mode state       | `InElevatorMode`                | `GetPoint`    | `PermitElevatorMode`, set  | None                         |
|  [10]   | Picked edge of a brep     | `PointOnEdge`                   | `GetPoint`    | `PointOnBrep`, no edge     | None                         |
|  [11]   | Point snap when drawing   | `SnapToPoint`                   | `Snap`        | Absent                     | `display_list_define`        |
|  [12]   | Curve snap when drawing   | `NearSnapToBezier`              | `Snap`        | Absent                     | None                         |
|  [13]   | Guide between snaps       | `CRhinoInferredCurve`           | `Snap`        | Absent                     | None                         |
|  [14]   | Pick filter of all picks  | `CRhinoPickFilter`              | `Pick`        | Absent                     | `input_pick_filter_register` |
|  [15]   | SubD component pick       | `PickSubDMeshFragment`          | `Pick`        | `PickContext`, no SubD     | None                         |
|  [16]   | Object list drag          | `CRhinoGetXform`                | `GetXform`    | `GetTransform`, no list    | `input_list_drag`            |
|  [17]   | Grip frame in a drag      | `SetGripFrameTransform`         | `GetXform`    | Absent                     | None                         |
|  [18]   | Number option with units  | `AddCommandOptionNumber`        | `Get`         | `AddOptionDouble`, plain   | `input_option_number`        |
|  [19]   | Timeout with no wait      | `SetImmediateTimeout`           | `Get`         | `SetWaitDuration`, waits   | None                         |
|  [20]   | Task limit of a wait      | `SetMaxConcurrentTasks`         | `Get`         | `GetCancel`, no limit      | None                         |
|  [21]   | Choice of stacked objects | `RhinoChooseOneObject`          | `GetObject`   | Absent                     | None                         |
|  [22]   | Pick without children     | `EnableIgnoreHistoryDependents` | `GetObject`   | Absent                     | None                         |
|  [23]   | Keys and buttons held now | `RhinoGetAsyncKeyState`         | `Utilities`   | Absent                     | None                         |
|  [24]   | U and V indicators        | `SetShowUvIndicators`           | `AppSettings` | Absent                     | None                         |

- `RhinoGetAsyncKeyState` reads Command as `VK_CONTROL` and Option as `VK_MENU` on macOS, with no Input Monitoring permission
- `CRhinoDigitizerManager` connects and calibrates a digitizer, where `DigitizerPlugIn` sends its points and rays

## [06]-[DISPLAY_PIPELINE]

`CRhinoDisplayPipeline` draws a viewport through the `CRhinoDisplayEngine` its `Engine()` returns:

| [INDEX] | [CAPABILITY]             | [SYMBOL]                       | [HEADER]          | [RHINOCOMMON]             | [EXPORT]                    |
| :-----: | :----------------------- | :----------------------------- | :---------------- | :------------------------ | :-------------------------- |
|  [01]   | Metal device             | `GetMetalDevice`               | `DisplayPipeline` | Absent                    | `display_frame_read`        |
|  [02]   | Metal command queue      | `GetMetalCommandQueue`         | `DisplayPipeline` | Absent                    | `display_frame_read`        |
|  [03]   | Metal encoder of a frame | `GetMetalRenderCommandEncoder` | `DisplayPipeline` | Absent                    | `display_frame_read`        |
|  [04]   | Frame number             | `DrawFrameBufferSerialNumber`  | `DisplayPipeline` | Absent                    | `display_frame_read`        |
|  [05]   | Depth of a drawn frame   | `GetDepthBuffer`               | `DisplayPipeline` | `ZBufferCapture` redraws  | `display_depth_read`        |
|  [06]   | Depth buffer copy        | `CopyDepthBufferTo`            | `DisplayPipeline` | Absent                    | None                        |
|  [07]   | Saved depth buffer       | `SaveDepthBuffer`              | `DisplayPipeline` | Absent                    | `display_frame_push`        |
|  [08]   | Projection change        | `PushProjection`               | `DisplayPipeline` | `Push2dProjection` alone  | `display_frame_push`        |
|  [09]   | Lights of a frame        | `AddLight`, `ClearLights`      | `DisplayEngine`   | `GetLights`, read         | `display_frame_push`        |
|  [10]   | Depth clear              | `ClearDepthBuffer`             | `DisplayEngine`   | Absent                    | `display_frame_push`        |
|  [11]   | Pixels of any format     | `PixelFormat`                  | `DisplayEngine`   | `DisplayBitmap`, 8 bit    | `display_image_draw`        |
|  [12]   | Filled 2D paths          | `Fill2dDisplayPath`            | `DisplayEngine`   | `Draw2dPolyline`, lines   | None                        |
|  [13]   | Objects under a pixel    | `GetObjectAt`                  | `DisplayPipeline` | Absent                    | `view_hits_read`            |
|  [14]   | Selection map            | `GetSelectionMap`              | `DisplayPipeline` | Absent                    | None                        |
|  [15]   | Objects in a rectangle   | `GetVisibleObjects`            | `View`            | Absent                    | `view_visible_read`         |
|  [16]   | Camera from an image     | `RhinoPerspectiveMatch`        | `Utilities`       | Absent                    | `display_perspective_match` |
|  [17]   | Thick line state         | `IsThickDisplayActive`         | `Viewport`        | Absent                    | `display_frame_read`        |
|  [18]   | Print tiles              | `DrawTileToDib`                | `PrintInfo`       | `ViewCapture`, no tiles   | None                        |
|  [19]   | Own pipeline class       | `RegisterDisplayPipeline`      | `DisplayPipeline` | Absent                    | None                        |
|  [20]   | Nested frame             | `DrawNestedFrame`              | `DisplayPipeline` | Absent                    | None                        |
|  [21]   | Silhouette of an object  | `DrawSilhouette`               | `DisplayPipeline` | Absent                    | None                        |
|  [22]   | Own list of objects      | `SetCustomDrawList`            | `DisplayPipeline` | Absent                    | None                        |
|  [23]   | Detail under motion      | `SetLevelOfDetail`             | `DisplayPipeline` | Absent                    | None                        |
|  [24]   | Wire and object masks    | `GetWiresAlphaMask`            | `DisplayPipeline` | Absent                    | None                        |
|  [25]   | Zebra per call           | `DrawZebraPreview`             | `DisplayPipeline` | `DrawZebraPreview`        | `zebra_preview_draw`        |
|  [26]   | Curvature color per call | `DrawCurvaturePreview`         | `DisplayPipeline` | `DrawCurvaturePreview`    | `curvature_preview_draw`    |
|  [27]   | Draft angle per call     | `DrawDraftAnglePreview`        | `DisplayPipeline` | `DrawDraftAnglePreview`   | `draft_angle_preview_draw`  |
|  [28]   | Technical wires          | `DrawTechnicalWires`           | `DisplayEngine`   | Absent                    | None                        |
|  [29]   | Captured frame drawn     | `DrawCapturedFrame`            | `DisplayEngine`   | Absent                    | None                        |
|  [30]   | Multisample mode set     | `SetMultiSampleMode`           | `DisplayEngine`   | Absent                    | None                        |
|  [31]   | Kerned text              | `DrawString`                   | `DisplayEngine`   | Absent                    | `display_list_draw`         |
|  [32]   | Conduit binding replaced | `ReplaceBinding`               | `DisplayConduit`  | `Bind`, no replace        | None                        |
|  [33]   | Object pose while drawn  | `SetObjectTransform`           | `DisplayPipeline` | Absent                    | `host_add`                  |
|  [34]   | Viewport model pose      | `SetModelXform`                | `Viewport`        | Absent                    | None                        |
|  [35]   | Depth image on the CPU   | `ON_DepthImage`                | `plus_idimage`    | `HiddenLineDrawing` lines | `depth_image_render`        |

- Managed `DrawZebraPreview`, `DrawCurvaturePreview`, and `DrawDraftAnglePreview` read application settings, `DrawEmapPreview` alone takes its own
- `DisplayBitmap` holds 8-bit color, and `PixelFormat` adds float formats with a stride and a `CRhinoCacheHandle`
- No header declares the `CRhino2dDisplayPath` that `Fill2dDisplayPath` takes, and `RhCommon.tbd` exports C functions creating one

## [07]-[DISPLAY_MODES]

`RhinoSdkDisplayAttrsMgr.h` stores modes, and `rhinoSdkDisplayPipelineAttributes.h` declares settings of one mode:

| [INDEX] | [CAPABILITY]                | [SYMBOL]                     | [RHINOCOMMON]                   | [EXPORT]                                |
| :-----: | :-------------------------- | :--------------------------- | :------------------------------ | :-------------------------------------- |
|  [01]   | Mode settings as rows       | `SaveProfile`, `LoadProfile` | `ExportToFile`, whole file      | `document_display_mode_rows_read`       |
|  [02]   | Factory settings of a mode  | `GetBuiltInDefaults`         | Absent                          | `document_display_mode_rows_read`       |
|  [03]   | Mode id                     | `SetUuid`                    | Absent                          | `document_display_mode_identity`        |
|  [04]   | Mode kept between sessions  | `m_bProfilePersistent`       | Absent                          | `document_display_mode_identity`        |
|  [05]   | Pipeline class of a mode    | `SetPipelineId`              | `PipelineLocked`, state alone   | `document_display_mode_pipeline`        |
|  [06]   | Views rebuilt for a class   | `ResetViewPipelines`         | Absent                          | `document_display_mode_reset_pipelines` |
|  [07]   | Every override of an object | `m_dmref`                    | `GetDisplayModeOverride`, by id | `document_overrides_read`               |
|  [08]   | Default override removed    | `m_dmref`                    | `RemoveDisplayModeOverride`     | `document_override_write`               |

- `rhinoSdkDoc.h` declares `ResetViewPipelines`, and `opennurbs_3dm_attributes.h` declares `m_dmref`
- `ObjectAttributes.RemoveDisplayModeOverride` without a viewport clears every viewport

## [08]-[RENDER]

`IRhRdkRenderWindow` holds a render and its channels, and `CRhRdkContent` a material, environment, or texture:

| [INDEX] | [CAPABILITY]         | [SYMBOL]                   | [HEADER]                   | [RHINOCOMMON]         | [EXPORT]                      |
| :-----: | :------------------- | :------------------------- | :------------------------- | :-------------------- | :---------------------------- |
|  [01]   | Updates paused       | `CRhRdkDisplayUpdate`      | `RhRdkPlugIn`              | Absent                | `content_pause_add`           |
|  [02]   | Selected contents    | `CRhRdkSdkContentSelector` | `RhRdkPlugIn`              | Absent                | `content_selection_set`       |
|  [03]   | Need for a bake      | `RhRdkNeedsTextureBaking`  | `RhRdkPlugIn`              | Absent                | `texture_bake_needed`         |
|  [04]   | Texture bake         | `RhRdkBakeTexture`         | `RhRdkPlugIn`              | `BakeFor`, renderers  | `texture_bake`                |
|  [05]   | Data on a content    | `AttachCustomUserData`     | `RhRdkContent`             | Absent                | `content_data_write`          |
|  [06]   | Window for a view    | `IRhRdkRenderWindow::New`  | `IRhRdkRenderWindow`       | `Create`, no view     | `render_window_create`        |
|  [07]   | Reason a save failed | `FileResult`               | `IRhRdkRenderWindow`       | `SaveRenderImageAs`   | `render_window_save`          |
|  [08]   | Channel pixel size   | `AddChannel`               | `IRhRdkRenderWindow`       | `AddChannel`, no size | `render_window_channel_add`   |
|  [09]   | Channel block read   | `GetValueRect`             | `IRhRdkRenderWindow`       | `GetValues`, floats   | `render_window_channel_read`  |
|  [10]   | Channel block write  | `SetValueRect`             | `IRhRdkRenderWindow`       | `SetValues`, floats   | `render_window_channel_write` |
|  [11]   | Effects on a window  | `IRhRdkPostEffectPipeline` | `RhRdkNewPostEffectPlugIn` | `PostEffectPipeline`  | `render_effects_run`          |
|  [12]   | Overlay images       | `CRhinoRenderOverlays`     | `RenderOverlays`           | Absent                | `render_overlays_read`        |
|  [13]   | Combined overlays    | `CombineOverlays`          | `RenderOverlays`           | Absent                | None                          |
|  [14]   | Session by id        | `RhRdkFindRenderSession`   | `RhRdkPlugIn`              | `FromSessionId`       | None                          |

- `RenderWindow.SaveRenderImageAs` returns a `bool`, and `RenderWindow.FromSessionId` returns a window with no session status
- `PostEffectPipeline` exists inside a running effect alone
- `RhRdk_RDP_DisplayPipeline.h` adds `PushDynamicMeshes`, `OnPreDrawObjects`, and `OnPostDrawObjects` to `RealtimeDisplayMode`, with no export
- Stubs lack `RhinoRenderDrawWiresInDIB`, and `RenderWindow.AddWireframeChannel` draws wires in its place

## [09]-[DOCUMENT]

`CRhinoDoc` and its `CRhinoDocProperties` hold document state, and exports here omit `rasm_rhino_document_`:

| [INDEX] | [CAPABILITY]              | [SYMBOL]                           | [HEADER]        | [RHINOCOMMON]             | [EXPORT]                  |
| :-----: | :------------------------ | :--------------------------------- | :-------------- | :------------------------ | :------------------------ |
|  [01]   | Snapshot saved or deleted | `SaveSnapshot`                     | `DocProperties` | `SnapshotTable.Names`     | `snapshot_change`         |
|  [02]   | Snapshot restored         | `RestoreSnapshot`                  | `DocProperties` | Absent                    | `snapshot_change`         |
|  [03]   | Clients of a snapshot     | `SnapshotsClients`                 | `DocProperties` | Absent                    | `snapshot_clients_read`   |
|  [04]   | Camera of a snapshot      | `SnapshotsGetView`                 | `DocProperties` | Absent                    | `snapshot_camera_read`    |
|  [05]   | Snapshot thumbnail        | `SnapshotGetThumbnail`             | `DocProperties` | Absent                    | `snapshot_thumbnail_read` |
|  [06]   | User text of a snapshot   | `SnapshotsGetUserStrings`          | `DocProperties` | Absent                    | `snapshot_text_read`      |
|  [07]   | State held, then restored | `SnapshotsTemporarySave`           | `DocProperties` | Absent                    | `snapshot_hold`           |
|  [08]   | Client data of a snapshot | `SnapshotsClientData`              | `DocProperties` | Absent                    | None                      |
|  [09]   | Write in progress         | `WriteFileInProgress`              | `Doc`           | Absent                    | `write_read`              |
|  [10]   | Reason a write failed     | `WriteFailedReason`                | `FileOptions`   | Absent                    | `write_read`              |
|  [11]   | Path a write used         | `WriteFile`                        | `Doc`           | `WriteFile`, result alone | `file_write`              |
|  [12]   | Write without textures    | `SetIncludeTextures`               | `FileOptions`   | Absent                    | None                      |
|  [13]   | Write through a temp file | `SetUseTemporaryFileAndRename`     | `FileOptions`   | Absent                    | None                      |
|  [14]   | Write marked as autosave  | `SetIsAutosave`                    | `FileOptions`   | Absent                    | None                      |
|  [15]   | Undo memory culled        | `CullUndoRecords`                  | `Doc`           | `ClearUndoRecords`, all   | `undo_cull`               |
|  [16]   | Layer new dimensions take | `SetUseDimensionLayer`             | `DocProperties` | Absent                    | `dimension_layer_set`     |
|  [17]   | Missing fonts             | `DocumentMissingFontTest`          | `Doc`           | Absent                    | `fonts_missing_read`      |
|  [18]   | Tenuous block kept        | `PromoteTenuousInstanceDefinition` | `Instance`      | `IsTenuous`, state alone  | `block_keep`              |
|  [19]   | Look of a linked layer    | `FindReferenceFileLayer`           | `instance`      | Absent                    | `linked_layers_read`      |

- `File3dm.AllNamedSnapshots` edits snapshots of a file on disk, and document snapshots stay native

## [10]-[HISTORY]

`CRhinoHistoryRecord` links an object to its inputs, and exports here omit `rasm_rhino_document_history_`:

| [INDEX] | [CAPABILITY]                 | [SYMBOL]                | [HEADER]             | [RHINOCOMMON]                  | [EXPORT]          |
| :-----: | :--------------------------- | :---------------------- | :------------------- | :----------------------------- | :---------------- |
|  [01]   | Recording paused in a scope  | `PushRecordSetting`     | `ObjectHistory`      | `HistorySettings`, global      | `pause_add`       |
|  [02]   | Children replayed on demand  | `UpdateDescendants`     | `ObjectHistory`      | Absent                         | `replay`          |
|  [03]   | Missing parents              | `MissingAntecedents`    | `HistoryRecordTable` | Absent                         | `missing`         |
|  [04]   | Every child of an object     | `GetHistoryDescendants` | `HistoryRecordTable` | Absent                         | None              |
|  [05]   | Parent test                  | `IsAntecedent`          | `HistoryRecordTable` | Absent                         | None              |
|  [06]   | Broken records               | `CheckForBrokenRecords` | `ObjectHistory`      | Absent                         | None              |
|  [07]   | Transform list read          | `GetXformValues`        | `object_history`     | `TryGetTransform`, one         | `inputs_read`     |
|  [08]   | Geometry list read           | `GetGeometryValues`     | `object_history`     | Absent                         | `geometries_read` |
|  [09]   | Transform list set           | `SetXformValues`        | `Command`            | `SetTransorm`, one             | `inputs_write`    |
|  [10]   | Geometry list set            | `SetGeometryValues`     | `Command`            | Absent                         | `inputs_write`    |
|  [11]   | Edge chain input             | `GetPolyEdgeValue`      | `HistoryRecordTable` | Absent                         | None              |
|  [12]   | SubD edge chain input        | `GetSubDEdgeChainValue` | `HistoryRecordTable` | Absent                         | None              |
|  [13]   | Result as a cage or ordinate | `CRhinoObjectPair`      | `Command`            | `ReplayHistoryResult`, no cage | `result_update`   |

- Header text of `UpdateDescendants` marks it an unsupported expert tool

## [11]-[EVENTS]

`events_watcher_register` delivers every event below to one callback:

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
|  [16]   | Content notes or tags changed     | `OnContentNotesChanged`                 | `RhRdkEventWatcher`  | `ContentRenamed`, name alone       |
|  [17]   | Content factory added or deleted  | `OnFactoryAdded`, `OnFactoryDeleted`    | `RhRdkEventWatcher`  | Absent                             |
|  [18]   | Decal changed                     | `OnDecalAdded`, `OnDecalModified`       | `RhRdkEventWatcher`  | Absent                             |
|  [19]   | Render finished                   | `OnRenderingFinished`                   | `RhRdkEventWatcher`  | Absent                             |
|  [20]   | Render engine busy                | `OnRenderEngineStateChanged`            | `RhRdkEventWatcher`  | Absent                             |
|  [21]   | Object texture mapping changed    | `OnModifyObjectTextureMapping`          | `RhRdkEventWatcher`  | `TextureMappingEvent`, table       |
|  [22]   | Custom render meshes changed      | `OnCustomRenderMeshesChanged`           | `RhRdkEventWatcher`  | Absent                             |
|  [23]   | Post effect settings changed      | `OnPostEffectSettingsChanged`           | `RhRdkEventWatcher`  | Absent                             |
|  [24]   | Texture bake completed            | `OnCustomEvent`                         | `RhRdkEventWatcher`  | Absent                             |
|  [25]   | Render window channel or progress | `OnRenderWindowEvent`                   | `IRhRdkRenderWindow` | Absent                             |

- `RhinoDoc.EndOpenDocumentInitialViewUpdate` fires after the view update
- `RhinoEnableContinuousMainLoop` of `rhinoSdkEventWatcher.h` keeps `RhinoApp.MainLoop` firing while Rhino is idle, and no export reaches it

## [12]-[MODELING]

Free functions take openNURBS geometry and return new objects, and exports here omit `rasm_rhino_modeling_`:

| [INDEX] | [CAPABILITY]                | [SYMBOL]                                 | [HEADER]    | [RHINOCOMMON]             | [EXPORT]              |
| :-----: | :-------------------------- | :--------------------------------------- | :---------- | :------------------------ | :-------------------- |
|  [01]   | Loft ends straight or loose | `RhinoSdkLoftEx`                         | `Loft`      | `CreateFromLoft`, tangent | None                  |
|  [02]   | Normal offset by station    | `RhinoOffsetCurveNormal`                 | `Utilities` | `OffsetNormalToSurface`   | `curve_offset_normal` |
|  [03]   | Radius spline               | `RhinoMakeRadiusSpline`                  | `Utilities` | Absent                    | `curve_offset_normal` |
|  [04]   | Straightened brep           | `RhinoStraightenBrep`                    | `Utilities` | Absent                    | `geometry_fit`        |
|  [05]   | Surface without kinks       | `RhinoMakeG1Surface`                     | `Utilities` | Absent                    | `geometry_fit`        |
|  [06]   | Piecewise linear curve      | `RhinoMakePiecewiseLinearCurve`          | `Utilities` | Absent                    | `geometry_fit`        |
|  [07]   | Piecewise linear surface    | `RhinoMakePiecewiseLinearSurface`        | `Utilities` | Absent                    | `geometry_fit`        |
|  [08]   | Blend across many edges     | `RhinoMakeMultiBlend`                    | `Utilities` | Absent                    | `multi_blend_create`  |
|  [09]   | Marked edges combined       | `RhinoBrepCombineMarkedVerticesAndEdges` | `Utilities` | Absent                    | `topology_combine`    |
|  [10]   | Edge chain tangents         | `CRhinoPolyEdge`                         | `PolyEdge`  | Absent                    | `edge_chain_read`     |
|  [11]   | Curve on surface solver     | `RhinoCurveOnSurfaceSolver`              | `Utilities` | `CreateCurveOnSurface`    | None                  |
|  [12]   | Overlap modes               | `RhinoGetOverlaps`                       | `Overlap`   | `GetOverlaps`, one mode   | None                  |
|  [13]   | SubD changed while dragging | `SetDynamicDisplayForExperts`            | `SubD`      | Absent                    | `subd_shown_set`      |

- `Curve.OffsetNormalToSurface` takes one height, and `NurbsSurface.CreateCurveOnSurface` one tolerance for every point
- `RhinoSdkSpaceMorph.h` adds `CRhinoBendSpaceMorph::SetNonAttenuated` to `BendSpaceMorph`, and `morph_create` takes it
- `CRhinoFlowSpaceMorph` adds `SetRadii`, `m_bStairlike`, and a target surface to `FlowSpaceMorph`, and `morph_create` takes them
- `RhinoIntersectCurveImplicitFunction` and `RhinoIntersectSurfaceImplicitFunction` always return false

## [13]-[MESHES]

`rhinoSdkMeshUtilities.h` declares each function, and exports here omit `rasm_rhino_modeling_`:

| [INDEX] | [CAPABILITY]                  | [SYMBOL]                                    | [RHINOCOMMON]                   | [EXPORT]               |
| :-----: | :---------------------------- | :------------------------------------------ | :------------------------------ | :--------------------- |
|  [01]   | Vertex collapsed into another | `RhinoCollapseMeshVertex`                   | `CollapseEdge`, one edge        | `mesh_collapse_vertex` |
|  [02]   | One face collapsed            | `RhinoCollapseMeshFace`                     | `CollapseFacesByArea`, by size  | None                   |
|  [03]   | Chosen edges welded           | `RhinoWeldMeshEdges`                        | `Weld`, by angle                | `mesh_weld_edges`      |
|  [04]   | Edge split at many points     | `RhinoSplitMeshEdge`                        | `SplitEdge`, one point          | None                   |
|  [05]   | Join that keeps attributes    | `RhinoJoinMeshesPreservingVertexAttributes` | `Append`, matching ones         | `mesh_join`            |
|  [06]   | Missing attributes added      | `RhinoMeshAddMissingVertexAttributes`       | Absent                          | None                   |
|  [07]   | Voronoi area per vertex       | `MeshVoronoiAreas`                          | Absent                          | `mesh_field_read`      |
|  [08]   | Curvature at naked vertices   | `RhinoDiscreteGaussianMeshCurvature`        | `ComputeCurvatureApproximation` | `mesh_field_read`      |
|  [09]   | Laplacian of a vertex field   | `RhinoApplyTopologyLaplacianToScalar`       | Absent                          | `mesh_field_laplacian` |
|  [10]   | Principal curvature computed  | `RhinoComputePrincipalMeshCurvatures`       | `PrincipalCurvatures`, stored   | None                   |
|  [11]   | Mesh edges slid along faces   | `RhinoMeshEdgeSlider`                       | Absent                          | `edge_slider_create`   |
|  [12]   | SubD edges slid along faces   | `RhinoSubDEdgeSlider`                       | Absent                          | `edge_slider_create`   |

- `Mesh.ComputeCurvatureApproximation` returns NaN at naked vertices, where functions ending in `IncludingNaked` return a value
- Stubs lack `RhinoInsetMeshFace` and `RhinoInsetSubDFace`, and `Brep.InsetFaces` takes breps alone

## [14]-[OPENNURBS]

openNURBS members work on geometry with no document open:

| [INDEX] | [CAPABILITY]                | [SYMBOL]                     | [HEADER]   | [RHINOCOMMON]               | [EXPORT]                       |
| :-----: | :-------------------------- | :--------------------------- | :--------- | :-------------------------- | :----------------------------- |
|  [01]   | SubD faces split            | `SplitFace`                  | `subd`     | Absent                      | `modeling_subd_edit`           |
|  [02]   | SubD faces extruded         | `ExtrudeComponents`          | `subd`     | Absent                      | `modeling_subd_edit`           |
|  [03]   | SubD edges spun or expanded | `SpinEdge`, `ExpandEdges`    | `subd`     | Absent                      | `modeling_subd_edit`           |
|  [04]   | SubD holes bridged          | `AutoBridge`                 | `subd`     | Absent                      | `modeling_subd_edit`           |
|  [05]   | SubD holes filled           | `AutoMultiPatch`             | `subd`     | Absent                      | `modeling_subd_edit`           |
|  [06]   | SubD made symmetric         | `MakeSymmetric`              | `subd`     | Absent                      | `modeling_subd_edit`           |
|  [07]   | NURBS patch per SubD region | `GetSurfaceNurbs`            | `subd`     | `ToBrep`, no region         | `modeling_subd_patches_read`   |
|  [08]   | Symmetry of a curve         | `ON_Symmetry`                | `symmetry` | Absent                      | `modeling_curve_symmetry_read` |
|  [09]   | Curve made symmetric        | `ON_Symmetry`                | `symmetry` | Absent                      | `modeling_curve_symmetry_set`  |
|  [10]   | Surface intersection events | `IntersectSurface`           | `surface`  | `SurfaceSurface`, curves    | `modeling_surfaces_intersect`  |
|  [11]   | Closest points of meshes    | `ON_GetMeshMeshClosestPoint` | `mesh`     | Absent                      | `modeling_meshes_closest_read` |
|  [12]   | Cancellable mesh tree       | `MeshTree`                   | `mesh`     | Absent                      | None                           |
|  [13]   | Shared curve tree           | `SharedCurveTree`            | `curve`    | Absent                      | None                           |
|  [14]   | Bent brep face              | `ON_BendBrepFace`            | `brep`     | Absent                      | `modeling_brep_face_bend`      |
|  [15]   | Brep edge collapsed         | `CollapseEdge`               | `brep`     | Absent                      | `modeling_brep_edit`           |
|  [16]   | Nested polycurves removed   | `RemoveNesting`              | `brep`     | Absent                      | `modeling_brep_edit`           |
|  [17]   | Morph by a point lattice    | `ON_BezierCageMorph`         | `bezier`   | `MeshCageMorph`, meshes     | `morph_create`                 |
|  [18]   | Decal changed in place      | `UpdateDecal`                | `decals`   | `Decals.Add`, no edit       | `document_attributes_edit`     |
|  [19]   | Decal order                 | `MoveDecalAfter`             | `decals`   | Absent                      | `document_attributes_edit`     |
|  [20]   | Text as meshes              | `GetOutlineMesh`             | `font`     | `CreateTextOutlines`, lines | `document_text_meshes_read`    |
|  [21]   | Kerning of a font           | `GetGlyphListKerningOffsets` | `font`     | Absent                      | `document_text_meshes_read`    |

- `m_complete_open_cuts` of `opennurbs_plus_meshbooleans_impl.h` closes open cuts, which `MeshBooleanOptions` lacks, with no export

## [15]-[MANAGED]

RhinoCommon members below cover their capability whole from the release named, so a native route to one is a defect:

| [INDEX] | [CAPABILITY]                         | [MEMBER]                                                | [RELEASE] |
| :-----: | :----------------------------------- | :------------------------------------------------------ | :-------- |
|  [01]   | Interface objects in every document  | `ViewUserInterfaceTable.RegisterForAllDocuments`        | `9.0`     |
|  [02]   | Grid column widths                   | `UserInterfaceGrid.SetColumnFlexibleWidth`              | `9.0`     |
|  [03]   | Typed text in a viewport             | `UserInterfaceTextBox`                                  | `9.0`     |
|  [04]   | Gumball look and switches            | `GumballSettings`                                       | `9.0`     |
|  [05]   | Gumball pick and update              | `GumballDisplayConduit.PickGumball`                     | `5.0`     |
|  [06]   | Grips turned on by a command         | `CustomObjectGrips.RegisterGripsEnabler`                | `5.0`     |
|  [07]   | Object snap of a view point          | `GetPoint.Snap`                                         | `9.0`     |
|  [08]   | Diagonal hatch on objects            | `DisplayPipelineAttributes.SetDiagonalHatchEffect`      | `8.0`     |
|  [09]   | Color fade on objects                | `DisplayPipelineAttributes.SetColorFadeEffect`          | `8.0`     |
|  [10]   | Dithered transparency                | `DisplayPipelineAttributes.SetDitherTransparencyEffect` | `8.0`     |
|  [11]   | Rounded rectangle, radius per corner | `DisplayPipeline.DrawRoundedRectangle`                  | `9.4`     |
|  [12]   | Shaded meshes in one call            | `DisplayPipeline.DrawMeshesShaded`                      | `9.0`     |
|  [13]   | Shaded block                         | `DisplayPipeline.DrawInstanceDefinitionShaded`          | `7.15`    |
|  [14]   | Lines past clipping planes           | `DisplayPipeline.DrawLinesNoClip`                       | `8.15`    |
|  [15]   | Environment map preview              | `DisplayPipeline.DrawEmapPreview`                       | `9.0`     |
|  [16]   | Conduit on chosen viewports          | `DisplayConduit.Bind`                                   | `9.0`     |
|  [17]   | Every display mode saved             | `DisplayModeDescription.SaveDisplayModes`               | `9.0`     |
|  [18]   | Pixels of an SVG                     | `DrawingUtilities.PixelsFromSvg`                        | `8.0`     |
|  [19]   | Render channel as a Metal texture    | `ChannelGPU.TextureHandleMetal`                         | `8.0`     |
|  [20]   | Wires in a render                    | `RenderWindow.AddWireframeChannel`                      | `5.0`     |
|  [21]   | Realtime display engine              | `RealtimeDisplayMode`                                   | `6.0`     |
|  [22]   | Display mode in one viewport         | `ObjectAttributes.SetDisplayModeOverride`               | `5.0`     |
|  [23]   | Named positions                      | `NamedPositionTable`                                    | `6.0`     |
|  [24]   | Worksession                          | `Worksession`                                           | `6.0`     |
|  [25]   | Snapshots in a file                  | `File3dm.AllNamedSnapshots`                             | `9.4`     |
|  [26]   | History replay switched off          | `HistorySettings.UpdateEnabled`                         | `5.0`     |
|  [27]   | MCP permission                       | `RhinoApp.IsRhinoMCPAllowed`                            | `9.3`     |
|  [28]   | Eraser strokes of markup             | `Markup.IsEraser`                                       | `9.3`     |
|  [29]   | Tapered linetype                     | `Linetype.SetTaper`                                     | `8.0`     |
|  [30]   | Overlaps of curves and hatches       | `GeometryBase.GetOverlaps`                              | `9.0`     |
|  [31]   | Catenary                             | `Curve.CreateCatenaryCurveThroughPoint`                 | `9.0`     |
|  [32]   | Cylindrical faces merged             | `Brep.MergeCylindricalFaces`                            | `9.3`     |
|  [33]   | Sweep with rail blends               | `Brep.CreateFromSweep`                                  | `9.3`     |
|  [34]   | Variational patch                    | `Brep.CreateVariationalPatch`                           | `9.0`     |
|  [35]   | SubD loft                            | `SubD.CreateFromLoft`                                   | `7.0`     |
|  [36]   | SubD sweep                           | `SubD.CreateFromSweep`                                  | `7.0`     |
|  [37]   | Morph by a closed mesh               | `MeshCageMorph`                                         | `9.0`     |
|  [38]   | Mesh curvature at closed vertices    | `Mesh.ComputeCurvatureApproximation`                    | `8.6`     |
|  [39]   | Mesh edge swap, split, and collapse  | `MeshTopologyEdgeList.SwapEdge`                         | `5.0`     |
|  [40]   | Naked mesh edges healed              | `Mesh.HealNakedEdges`                                   | `6.0`     |

Exports repeating a managed member, with the route that replaces each:
- `modeling_cylindrical_faces_merge` -> `Brep.MergeCylindricalFaces`
- `render_channel_read` on a float channel -> `RenderWindow.Channel.GetValues`
- `document_override_write` setting a mode, or clearing one viewport -> `ObjectAttributes.SetDisplayModeOverride`, `RemoveDisplayModeOverride`
- `document_attributes_edit` removing a decal -> `Decals.Remove`
- `document_decals_read` for a decal's visibility -> `Decal.IsVisible`

## [16]-[REFRESH]

Forge pins the SDK through `flake.lock`, `nx upgrade rasm` moves that pin, and `/nix/store/*-rhino-sdk-cpp-<version>` holds an older tree until garbage collection:

```bash
OLD=$(fd -d 1 -t d -- "-rhino-sdk-cpp-<stated version>$" /nix/store)
NEW=$RHINO_SDK_CPP_ROOT
stubs() { rg -oNI '_[A-Za-z0-9_$.]+' "$1"/lib/*.tbd | sort -u | c++filt | sort -u; }
diff -ru "$OLD/inc" "$NEW/inc"
diff -ru "$OLD/openNURBS" "$NEW/openNURBS"
comm -3 <(stubs "$OLD") <(stubs "$NEW")
rg -oN 'member name="([^"]+)"' -r '$1' "<rhcore>/RhinoCommon.xml"
ilspycmd -p -o "<scratch>" "<rhcore>/RhinoCommon.dll"
```

Outputs join by operation, as one capability takes different names on each side:
1. Header diff lists added, changed, and removed declarations, and a removed symbol deletes its row
2. Stub diff lists linkable symbols, and a declaration with no stub is a fact below its table in place of a row
3. Member list and decompiled parameters decide each RhinoCommon cell, and a capability now covered whole moves to the table of managed members
4. `UnsafeNativeMethods.cs` of the decompiled assembly names each native function, and one with no caller has no managed member
5. `rg -n '<symbol>' libs/cpp/rhino` decides each export cell
6. Versions this file states become the versions read
