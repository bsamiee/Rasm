# [GIS_SITE]

Covers site and geospatial work.

## [01]-[ROUTES]

Site models sit at world origin in local meters with site ground at z 0, and scene georeference names the origin's map position. With Blender locations in float32, stepping 0.25 m at a UTM northing, every import sits at an offset from the georeference origin:

| [INDEX] | [TASK]                          | [ROUTE]                                                                 |
| :-----: | :------------------------------ | :---------------------------------------------------------------------- |
|  [01]   | Read the site                   | `GeoScene`, Blosm keys, Sun Position, grid north in one call            |
|  [02]   | New site                        | `GeoScene` CRS then origin, Blosm keys, Sun Position site and north     |
|  [03]   | Terrain, United States          | `curl` of 3DEP in scene CRS, `importgis.georaster` DEM, ground to z 0   |
|  [04]   | Orthoimage                      | `curl` of NAIP or Esri export in scene CRS, `importgis.georaster` drape |
|  [05]   | OSM buildings and roads         | `curl` of an Overpass map file, `importgis.osm_file` on the terrain     |
|  [06]   | OSM buildings with roofs, parts | Same file through `blosm.import_data`, frame matrix onto scene CRS      |
|  [07]   | Survey TIN                      | `import_scene.landxml_tin`, object matrix from the stored origin        |
|  [08]   | LiDAR or scan                   | `import_scene.point_cloud_las` or `_e57`, placed from offset or poses   |
|  [09]   | Shapefile                       | `importgis.shapefile` in its CRS, on the terrain                        |
|  [10]   | Sun at a moment, study, diagram | Sun Position fields, keyed `time`, diagram operators                    |

Background runs and GUI sessions run every routed operator, a background run holding the window BlenderGIS query operators read. BlenderGIS and Blosm download with no `bpy.app.online_access` read.

## [02]-[SITE_READ]

Every task starts from one read of georeference stores and grid north, the clockwise angle of true north from +Y in scene CRS at origin:

```python
import math

from BlenderGIS.geoscene import GeoScene
import bpy
from pyproj import Proj


def projected(geo: GeoScene, /) -> dict[str, object]:
    projection = Proj(geo.crs)
    x, y = projection(geo.lon, geo.lat)
    return {"projected_drift": [x - geo.crsx, y - geo.crsy], "grid_north": -projection.get_factors(geo.lon, geo.lat).meridian_convergence}


scene = bpy.context.scene
geo, sun = GeoScene(scene), scene.sun_pos_properties
result = {
    "georeference": [geo.crs, geo.lon, geo.lat, geo.crsx, geo.crsy],
    "blosm": [scene.get("lat"), scene.get("lon")],
    "sun_site": [sun.latitude, sun.longitude, math.degrees(sun.north_offset)],
    "sun_bound": [sun.sun_object and sun.sun_object.name, sun.sky_texture],
    **(projected(geo) if geo.isFullyGeoref else {}),
}
```

| [INDEX] | [READING]                                                     | [NEXT_STEP]                   |
| :-----: | :------------------------------------------------------------ | :---------------------------- |
|  [01]   | Drift zero, Blosm and Sun Position at the origin, north equal | Work on the site as it stands |
|  [02]   | No `projected_drift`, or a non-zero one                       | New site sequence             |
|  [03]   | Blosm keys or Sun Position site off the origin                | Both writes from new site     |
|  [04]   | `north_offset` off `grid_north`                               | `sun.north_offset` write      |
|  [05]   | `sun_bound` holding `None` or an empty sky name               | Sun binding                   |

With `isFullyGeoref` holding while a stale projected origin sits beside a moved latitude and longitude, drift is the read that finds it.

## [03]-[NEW_SITE]

One call writes the georeference, Blosm's center, and Sun Position's site, moment, and north:

```python
from datetime import datetime, timedelta
import math
from zoneinfo import ZoneInfo

from BlenderGIS.geoscene import GeoScene
import bpy
from pyproj import Proj
from pyproj.aoi import AreaOfInterest
from pyproj.database import query_utm_crs_info

scene = bpy.context.scene
latitude, longitude = <latitude>, <longitude>
moment = datetime(<year>, <month>, <day>, <hour>, <minute>, tzinfo=ZoneInfo("<zone>"))
geo = GeoScene(scene)
geo.delOrigin()
zone, *_ = query_utm_crs_info("WGS 84", AreaOfInterest(longitude, latitude, longitude, latitude))
geo.crs = f"EPSG:{zone.code}"
geo.setOriginGeo(longitude, latitude)
scene["lat"], scene["lon"] = latitude, longitude
sun = scene.sun_pos_properties
sun.latitude, sun.longitude = latitude, longitude
sun.UTC_zone, sun.use_daylight_savings = (moment.utcoffset() - moment.dst()) / timedelta(hours=1), bool(moment.dst())
sun.north_offset = -math.radians(Proj(geo.crs).get_factors(longitude, latitude).meridian_convergence)
sun.year, sun.month, sun.day, sun.time = moment.year, moment.month, moment.day, moment.hour + moment.minute / 60
```

- `geo.lon` and `geo.lat` writes leave projected origin and CRS on the old site with no error
- `geo.updOriginGeo(lon, lat)` moves an existing site and shifts every root object by projected delta, keeping placed data on the map
- `sun.north_offset` takes grid north in radians, a UTM scene's sun sitting off by meridian convergence until the write
- `sun.UTC_zone` takes standard offset, `use_daylight_savings` holding the daylight hour
- `sun.use_refraction` false reads the geometric elevation other solar tools report
- Scene CRS stays metric (UTM, a metric State Plane), BlenderGIS placing CRS units as Blender meters

## [04]-[FRAMES]

Data in a frame other than scene CRS meets scene through one object matrix, the Jacobian from source-local to scene-local meters at source origin with origin's scene position as translation, accurate to a centimeter within 1 km:

```python
from collections.abc import Callable
from itertools import starmap

from BlenderGIS.geoscene import GeoScene
from mathutils import Matrix


def framed(geo: GeoScene, to_map: Callable[[float, float], tuple[float, float]], height: float, /) -> Matrix:
    (x, y), east, north = starmap(to_map, ((0.0, 0.0), (100.0, 0.0), (0.0, 100.0)))
    return Matrix((
        ((east[0] - x) / 100.0, (north[0] - x) / 100.0, 0.0, x - geo.crsx),
        ((east[1] - y) / 100.0, (north[1] - y) / 100.0, 0.0, y - geo.crsy),
        (0.0, 0.0, 1.0, height),
        (0.0, 0.0, 0.0, 1.0),
    ))
```

| [INDEX] | [SOURCE]                | [TO_MAP]                                                                                |
| :-----: | :---------------------- | :-------------------------------------------------------------------------------------- |
|  [01]   | Survey in another CRS   | `reprojPt("<source EPSG>", geo.crs, east + x / unit, north + y / unit)`                 |
|  [02]   | Blosm import            | `reprojPt(4326, geo.crs, *reversed(TransverseMercator(lat=, lon=).toGeographic(x, y)))` |
|  [03]   | Survey in the scene CRS | `(east * unit + x, north * unit + y)`, a translation                                    |

`to_map` answers map coordinates as Python floats, `Vector` rounding a northing to float32. `reprojPt` and `Proj` run offline through the `pyproj` BlenderGIS puts on the import path. Height is source origin's elevation minus site elevation. Calls placing data through `framed` define it in the same call.

## [05]-[TERRAIN]

United States terrain comes from keyless USGS 3DEP image service in scene CRS at 1 m pixels over the site box:

```bash
curl -fsS -o <dir>/dem.tif 'https://elevation.nationalmap.gov/arcgis/rest/services/3DEPElevation/ImageServer/exportImage?bbox=<west>,<south>,<east>,<north>&bboxSR=<epsg>&imageSR=<epsg>&size=<pixels>,<pixels>&format=tiff&pixelType=F32&interpolation=RSP_BilinearInterpolation&f=image'
```

```python
import bpy

bpy.ops.importgis.georaster(filepath="<dir>/dem.tif", importMode="DEM", subdivision="mesh")
dem = bpy.context.view_layer.objects.active
_, ground, *_ = dem.ray_cast((0.0, 0.0, 10000.0), (0.0, 0.0, -1.0), depsgraph=bpy.context.evaluated_depsgraph_get())
dem.location.z = -ground.z
result = {"terrain": dem.name, "site_elevation": ground.z}
```

- Box corners are `geo.crsx` and `geo.crsy` plus and minus half extent, and `<pixels>` the extent in meters up to 8000
- Site elevation is DEM height at the origin, later imports at absolute height taking `location.z -= <site elevation>`
- `georaster` reads rasters in the scene CRS, its `rastCRS` taking only CRS strings its preference lists
- With DEMs reading GeoTIFFs by absolute path, GeoTIFFs stay beside the `.blend`
- `importgis.dem_query` writes a fixed `srtm.tif` each call, a second query overwriting the first terrain's image
- Sites outside the United States take OpenTopography `demServer` entries with `opentopography_api_key` set

## [06]-[IMAGERY]

Orthoimages come in scene CRS over the DEM box and drape through its UV map. United States sites take USGS NAIP Plus, and other sites Esri World Imagery as PNG with a world file:

```bash
curl -fsS -o <dir>/naip.tif 'https://imagery.nationalmap.gov/arcgis/rest/services/USGSNAIPPlus/ImageServer/exportImage?bbox=<west>,<south>,<east>,<north>&bboxSR=<epsg>&imageSR=<epsg>&size=<pixels>,<pixels>&bandIds=0,1,2&format=tiff&f=image'
curl -fsS -o <dir>/ortho.png 'https://services.arcgisonline.com/arcgis/rest/services/World_Imagery/MapServer/export?bbox=<west>,<south>,<east>,<north>&bboxSR=<epsg>&imageSR=<epsg>&size=<pixels>,<pixels>&format=png24&f=image'
printf '%s\n0\n0\n-%s\n%s\n%s\n' <pixel size> <pixel size> <west + pixel size / 2> <north - pixel size / 2> > <dir>/ortho.pgw
```

```python
import bpy

bpy.data.objects["<terrain>"].data.materials.clear()
bpy.ops.importgis.georaster(filepath="<dir>/<image>", importMode="MESH", objectsLst=str(bpy.context.scene.objects.find("<terrain>")))
```

- `objectsLst` takes the mesh's index in `scene.objects` as a string
- Drapes clear the mesh's materials first, `georaster` appending a slot that faces on slot 0 never show
- `importMode="PLANE"` imports the image as a textured plane at z 0
- Images stay external by absolute path, and `bpy.ops.file.pack_all()` before a save holds them in the `.blend`

## [07]-[OSM]

OSM data comes once as a file, the Overpass `map` call returning every feature in a box to an identifying user agent, and both importers read it:

```bash
curl -fsS -A '<application name>' -o <dir>/site.osm 'https://overpass-api.de/api/map?bbox=<min lon>,<min lat>,<max lon>,<max lat>'
```

```python
from BlenderGIS.operators import io_import_osm
import bpy

io_import_osm.OSMTAGS = io_import_osm.getTags()
bpy.ops.importgis.osm_file(filepath="<dir>/site.osm", filterTags={"building", "highway"}, separate=True, useElevObj=True, objElevLst=str(bpy.context.scene.objects.find("<terrain>")))
result = {collection.name: len(collection.objects) for collection in bpy.data.collections["OSM"].children}
```

- Box corners come from the terrain extent through `reprojPt(geo.crs, 4326, geo.crsx + <x>, geo.crsy + <y>)`
- `io_import_osm.OSMTAGS = io_import_osm.getTags()` precedes each script call, `filterTags` validating against a list the dialog fills
- `separate` links one object per feature into a child collection per tag under `OSM`, tags as custom properties
- Building height reads `height`, else `building:levels` times `levelHeight`, else `defaultHeight`, with flat roofs
- OSM data stays inside terrain extent, features off the terrain sitting at its object z
- Overpass answers 406 to curl's default and browser user agents

## [08]-[BLOSM]

Blosm builds roof shapes and `building:part` stacks in a spherical transverse Mercator about `scene["lat"]` and `scene["lon"]` that turns and stretches against UTM. Terrain enters Blosm's frame through inverse frame matrix, and frame matrix places the result:

```python
from functools import partial

from BlenderGIS.core.proj import reprojPt
from BlenderGIS.geoscene import GeoScene
import bpy
from expression.collections import seq
from mathutils import Matrix
from util.transverse_mercator import TransverseMercator


def reframed(frame: Matrix, obj: bpy.types.Object, /) -> None:
    obj.matrix_world = frame @ obj.matrix_world


scene = bpy.context.scene
geo = GeoScene(scene)
scene["lat"], scene["lon"] = geo.lat, geo.lon
projection = TransverseMercator(lat=geo.lat, lon=geo.lon)
frame = framed(geo, lambda x, y: reprojPt(4326, geo.crs, *reversed(projection.toGeographic(x, y))), 0.0)
dem = bpy.data.objects["<terrain>"]
mesh = bpy.data.meshes.new_from_object(dem.evaluated_get(bpy.context.evaluated_depsgraph_get()))
mesh.transform(frame.inverted() @ dem.matrix_world)
terrain = bpy.data.objects.new("<terrain>_blosm", mesh)
scene.collection.objects.link(terrain)
settings = scene.blosm
settings.dataType, settings.mode, settings.osmSource, settings.osmFilepath = "osm", "3Dsimple", "file", "<dir>/site.osm"
settings.buildings = True
settings.highways = settings.water = settings.forests = settings.vegetation = settings.railways = False
settings.terrainObject, settings.singleObject = terrain.name, False
before = set(bpy.data.objects)
bpy.ops.blosm.import_data()
added = set(bpy.data.objects) - before
envelopes = {obj for obj in added if obj.name.endswith("_envelope")}
seq.iter({obj for obj in added - envelopes if obj.parent is None}, partial(reframed, frame))
bpy.data.batch_remove(ids=(terrain, mesh, *envelopes, *(obj.data for obj in envelopes)))
```

- `util.transverse_mercator` resolves once Blosm loads
- With Blosm reading terrain vertices with no modifiers, its terrain is the baked `<terrain>_blosm` mesh
- `settings.terrainObject` drops features outside the terrain, and an empty one builds every feature at z 0
- Roads and water come from BlenderGIS, Blosm projecting them onto its envelope
- Imports raise until Blosm preference `dataDir` names a folder, where `osmSource="server"` downloads the same Overpass `map` file

## [09]-[SURVEY_TIN]

LandXML TINs import with minimum easting and northing subtracted and stored per surface in double precision, and the object matrix places them:

```python
from functools import partial

from BlenderGIS.core.proj import reprojPt
from BlenderGIS.geoscene import GeoScene
import bpy
from expression.collections import seq


def placed(geo: GeoScene, tin: bpy.types.Object, /) -> None:
    unit, east, north, height = (tin[f"landxml_{key}"] for key in ("unit_to_meters", "origin_easting", "origin_northing", "origin_elevation"))
    tin.matrix_world = framed(geo, lambda x, y: reprojPt("<source EPSG>", geo.crs, east + x / unit, north + y / unit), height * unit - <site elevation>)


bpy.ops.import_scene.landxml_tin(filepath="<file>.xml", source_units="<units>")
seq.iter([obj for obj in bpy.context.selected_objects if "landxml_source" in obj], partial(placed, GeoScene(bpy.context.scene)))
```

- `source_units` names file's `<Units>` element on every call (`METERS`, `US_SURVEY_FEET`, `INTERNATIONAL_FEET`), default US survey feet
- Placement comes from stored origin, float32 `pivot_*` properties rounding projected coordinates
- `<source EPSG>` comes from file's `CoordinateSystem` element or the survey's statement
- `point_order` stays `NEZ`, and `ENZ` answers a TIN mirrored about the diagonal
- Locked transforms block interactive moves alone, and `matrix_world` writes apply
- GUI imports draw an `Import completed` popup over the window with no `modal_operators` entry

## [10]-[POINT_CLOUDS]

Point Cloud I/O imports each file as a `POINTCLOUD` object with `color`, `intensity`, `classification`, and `radius` attributes. LAS and LAZ center their points and store the subtracted minimum as `las_origin_offset`:

```python
from BlenderGIS.geoscene import GeoScene
import bpy

geo = GeoScene(bpy.context.scene)
bpy.ops.import_scene.point_cloud_las(filepath="<file>.las", auto_radius=False, point_radius=<half point spacing>)
cloud = bpy.context.view_layer.objects.active
east, north, height = cloud["las_origin_offset"]
cloud.location = (east - geo.crsx, north - geo.crsy, height - <site elevation>)
```

E57 scans import in each scanner's frame, linked in file order without empty scans, and each scan's header pose places it:

```python
import bpy
from expression.collections import seq
from mathutils import Matrix
import pye57


def posed(scan: bpy.types.Object, header: pye57.ScanHeader, /) -> None:
    scan.matrix_world = Matrix.Translation(header.translation) @ Matrix(header.rotation_matrix).to_4x4()


before = set(bpy.data.objects)
bpy.ops.import_scene.point_cloud_e57(filepath="<file>.e57", merge_scans=False)
reader = pye57.E57("<file>.e57")
scans = [obj for obj in bpy.context.collection.objects if obj not in before]
headers = [header for header in map(reader.get_header, range(reader.scan_count)) if header.point_count]
seq.iter(zip(scans, headers, strict=True), lambda pair: posed(*pair))
```

- With `merge_scans` joining scans before any pose applies, posed E57 files import per scan
- Airborne LiDAR takes `auto_radius=False` with half the point spacing
- With `scale_factor` leaving `las_origin_offset` in file units, feet clouds scale offset by the unit
- LAS clouds in another CRS take `framed` with the offset as source origin

XYZ, PTS, PLY, and PCD imports cast coordinates to float32 uncentered, and projected text clouds shift to site-local meters before import:

```python
import numpy

cloud = numpy.loadtxt("<cloud>", skiprows=<header lines>)
numpy.savetxt("<local cloud>", numpy.column_stack((cloud[:, :3] - (<crs x>, <crs y>, <site elevation>), cloud[:, 3:])), fmt="%.4f", header="<PTS point count, empty for XYZ>", comments="")
```

## [11]-[SHAPEFILE]

`importgis.shapefile` reads a shapefile in the CRS `shpCRS` names and reprojects it to scene CRS:

```python
import bpy

bpy.ops.importgis.shapefile(filepath="<file>.shp", shpCRS="EPSG:<epsg>", elevSource="OBJ", objElevName="<terrain>", fieldExtrudeName="<height field>", separateObjects=True, fieldObjName="<name field>")
```

| [INDEX] | [ELEV_SOURCE] | [HEIGHTS]                       | [AFTER_IMPORT]                   |
| :-----: | :------------ | :------------------------------ | :------------------------------- |
|  [01]   | `OBJ`         | Draped on `objElevName` by name | None                             |
|  [02]   | `FIELD`       | Absolute, from `fieldElevName`  | `location.z -= <site elevation>` |
|  [03]   | `GEOM`        | Absolute, from the shape's Z    | `location.z -= <site elevation>` |
|  [04]   | `NONE`        | Zero                            | None                             |

`separateObjects` links one object per feature into a collection named after the file.

## [12]-[SUN]

Sun Position places bound lamp and sky node of the context scene from every field on each field write:

```python
import bpy


def added(scene: bpy.types.Scene, /) -> bpy.types.Object:
    light = bpy.data.objects.new("<Sun>", bpy.data.lights.new("<Sun>", "SUN"))
    scene.collection.objects.link(light)
    return light


scene = bpy.context.scene
scene.world = scene.world or bpy.data.worlds.new("<World>")
nodes, links = scene.world.node_tree.nodes, scene.world.node_tree.links
sky = next((node for node in nodes if isinstance(node, bpy.types.ShaderNodeTexSky)), None) or nodes.new("ShaderNodeTexSky")
background = next(node for node in nodes if isinstance(node, bpy.types.ShaderNodeBackground))
links.new(sky.outputs["Color"], background.inputs["Color"])
light = next((obj for obj in scene.objects if isinstance(obj.data, bpy.types.SunLight)), None) or added(scene)
sun = scene.sun_pos_properties
sun.sun_object, sun.sky_texture = light, sky.name
```

- Day studies key `time` per frame (`sun.time = <hour>`, `sun.keyframe_insert("time", frame=<frame>)`)
- Sun Position's `frame_change_post` handler places the lamp per frame in background runs and GUI sessions
- `world.sunpos_create_analemmas_object` and `world.sunpos_create_surface_object` build sun path diagram at the origin, oriented by `north_offset`
- Writes to another scene's `sun_pos_properties` place its sun inside `bpy.context.temp_override(scene=<scene>)` alone
- `sun_object` takes the scene's `SUN` light, a script assignment accepting any object type
