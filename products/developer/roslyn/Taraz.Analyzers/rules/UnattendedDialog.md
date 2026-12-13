# [TRZ2025]

Rhino batch mode has a main window and no user to dismiss a modal dialog. Use `RhinoApp.IsRunningUnattended` to skip the prompt in both batch and headless runs.

Reports resolved Eto and Grasshopper modal calls guarded against only one of those modes. Guards against both modes suffice. Check the mode where a deferred delegate runs.
