# [RASM.MATERIALS]

Rasm.Materials builds procedural materials from stages. You can search by name or appearance, compare designs and export texture maps.

Open a library with `MaterialLibrary.Open()` and create a catalog with `MaterialCatalog.Of(library)`. Pass a `MaterialSearch` to `catalog.Find` with `Words` for a text query or `Look` for a reference appearance. Each `MaterialMatch` reports its score and the reasons for the match.

Call `match.Material.Open(library)` to edit a result that includes a design. Dispose of the catalog before disposing of the library you opened.

Use `MaterialFormat.Of(path)` to select a format by file name. The package supports MaterialX, glTF, USD, OpenEXR and texture sets.
