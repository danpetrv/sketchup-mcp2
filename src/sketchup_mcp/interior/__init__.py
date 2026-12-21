"""Interiors profile for the stock signed extension. One eval call per operation."""
import base64
import hashlib
import json
from collections import OrderedDict
from importlib.resources import files
from typing import Annotated, Literal, Optional

from mcp.server.fastmcp import Context
from mcp.types import CallToolResult, ImageContent, TextContent, ToolAnnotations
from pydantic import BaseModel, ConfigDict, Field

from sketchup_mcp import tools
from sketchup_mcp.app import mcp

Point = tuple[float, float, float]
Path = Annotated[str, Field(pattern=r"^[1-9]\d*(?:\.[1-9]\d*)*$", max_length=1024)]
Doc = Annotated[str, Field(description="Active document key from interior_state")]
Name = Annotated[str, Field(min_length=1, max_length=512)]
Limit = Annotated[int, Field(ge=1, le=500)]
File = Annotated[str, Field(min_length=1, max_length=4096, description="Absolute path on the SketchUp host")]
Angle = Annotated[float, Field(gt=0, lt=120)]
REGISTRY = []
SNAPSHOTS = OrderedDict()


def tool(*, writes=False, external=False):
    def decorate(fn):
        hints = ToolAnnotations(readOnlyHint=not writes, destructiveHint=writes,
                                idempotentHint=not writes, openWorldHint=external)
        REGISTRY.append((fn, hints))
        return fn
    return decorate


def register(server):
    for fn, hints in REGISTRY:
        server.tool(annotations=hints, structured_output=False)(fn)


def main():
    register(mcp)
    mcp.run()


def program(action, payload):
    """No client string is ever spliced into Ruby as source."""
    raw = json.dumps([action, payload], allow_nan=False, separators=(",", ":")).encode()
    encoded = base64.b64encode(raw).decode("ascii")
    source = "\n".join(files(__package__).joinpath(part + ".rb").read_text(encoding="utf-8")
                       for part in ("model", "views", "edits", "measure"))
    return ("require 'json'\nrequire 'tmpdir'\nClass.new do\n" + source +
            "\nend.new.run(*JSON.parse('" + encoded + "'.unpack1('m0'))).to_json")


def snapshot(data, previous):
    rows = {r.pop("path"): r for r in data.pop("rows")}
    key = hashlib.sha256(json.dumps([data["document"], rows], sort_keys=True).encode()).hexdigest()[:20]
    old = SNAPSHOTS.get(previous)
    if previous and (not old or old[0] != data["document"]):
        raise ValueError("Unknown snapshot or different document. Capture a new baseline.")
    SNAPSHOTS[key] = (data["document"], rows)
    SNAPSHOTS.move_to_end(key)
    if len(SNAPSHOTS) > 8:
        SNAPSHOTS.popitem(last=False)
    data.update(snapshot=key, count=len(rows))
    if old:
        before = old[1]
        for field, paths in (("added", rows.keys() - before.keys()),
                             ("removed", before.keys() - rows.keys()),
                             ("changed", {p for p in rows.keys() & before.keys() if rows[p] != before[p]})):
            data[field] = {"total": len(paths), "paths": sorted(paths)[:100]}
    return data


async def call(action, args):
    args = args.copy()
    ctx = args.pop("ctx")
    try:
        # Convert typed batch records to data before serializing.
        for key, value in args.items():
            if isinstance(value, list):
                args[key] = [v.model_dump() if isinstance(v, BaseModel) else v for v in value]
        response = await tools.eval_ruby(ctx, program(action, args))
        if isinstance(response, CallToolResult):
            return response  # Includes the extension's disabled-eval error.
        result = json.loads(response)
        if action == "snapshot":
            result = snapshot(result, args["previous"])
        images = result.pop("images", [])
        text = json.dumps(result, ensure_ascii=False)
        if not images:
            return text
        return CallToolResult(content=[TextContent(type="text", text=text)] + [
            ImageContent(type="image", mimeType="image/png", data=image) for image in images
        ])
    except (ValueError, TypeError, KeyError) as exc:
        return tools._error(str(exc))


@tool()
async def interior_state(ctx: Context):
    """Get document key, active scene, camera in world mm, tag/folder visibility, section cuts and edit path."""
    return await call("state", locals())


@tool()
async def find_instances(ctx: Context, name: str = "", under: Optional[Path] = None,
                         visible: Optional[bool] = None, ancestor: str = "", tag: Optional[str] = None,
                         room_outline: Optional[Path] = None,
                         offset: Annotated[int, Field(ge=0)] = 0, limit: Limit = 40):
    """Search the full Outliner by name, ancestor substring, exact tag or subtree. Return distinct persistent paths, inherited visibility, shared state and world boxes (mm). Visibility excludes occlusion. room_outline filters by box center over a single horizontal room face."""
    return await call("find", locals())


@tool()
async def inspect_instance(ctx: Context, path: Path):
    """Read one placement, local axes, instance count, direct children, materials and dynamic attributes."""
    return await call("inspect", locals())


@tool()
async def model_snapshot(ctx: Context, previous: Optional[str] = None):
    """Capture a baseline or compare placements, names, bounds, materials, tags and visibility to a token. Last 8 in memory. Not a geometry checksum."""
    return await call("snapshot", locals())


@tool()
async def measure_clearance(ctx: Context, first: Path, second: Path,
                            mode: Literal["surfaces", "bounds"] = "surfaces", visible_only: bool = True):
    """Minimum gap in mm and witness points on mesh triangles or world bounding boxes. Zero for surface contact. Does not detect full containment."""
    return await call("gap", locals())


@tool()
async def scan_clashes(ctx: Context, paths: Annotated[list[Path], Field(min_length=2, max_length=80)],
                       clearance_mm: Annotated[float, Field(ge=0)] = 0,
                       mode: Literal["bounds", "surfaces"] = "bounds"):
    """Check selected visible placements pairwise. Bounds yields candidates, surfaces tests triangle separation. No penetration depth or containment test."""
    return await call("clashes", locals())


@tool()
async def probe_space(ctx: Context, origin_mm: Point, directions: Annotated[list[Point], Field(min_length=1, max_length=64)]):
    """Cast world rays from one point to nearest visible faces. Returns hit paths, points and free distances in mm."""
    return await call("probe", locals())


class Strict(BaseModel):
    model_config = ConfigDict(extra="forbid", allow_inf_nan=False)


class View(Strict):
    scene: Optional[Name] = None
    eye_mm: Optional[Point] = None
    target_mm: Optional[Point] = None
    up: Point = (0, 0, 1)
    fov: Optional[Angle] = None
    focus: Optional[Path] = None
    side: Literal["front", "right", "left", "back", "top", "iso"] = "iso"


@tool()
async def scene_visibility(ctx: Context, name: Name):
    """Read the saved tag and folder states of a scene without activating it."""
    return await call("scene_visibility", locals())


@tool()
async def capture_views(ctx: Context, views: Annotated[list[View], Field(min_length=1, max_length=6)],
                        size: Annotated[int, Field(ge=128, le=1600)] = 960):
    """Return ordered PNGs. Preview saved camera and tags only, leaving style and cuts alone. Each view takes scene and optional eye_mm+target_mm+up+fov, or focus path and side. Empty view uses current camera. Restores scene, camera and tags."""
    return await call("capture", locals())


@tool(writes=True)
async def set_camera(ctx: Context, document: Doc, eye_mm: Point, target_mm: Point,
                     up: Point = (0, 0, 1), fov: Angle = 55):
    """Leave a perspective camera in the viewport. World mm, field of view in degrees."""
    return await call("camera", locals())


@tool(writes=True)
async def switch_scene(ctx: Context, document: Doc, name: Name):
    """Select a saved scene immediately and leave it active."""
    return await call("switch", locals())


@tool(writes=True)
async def save_view_scene(ctx: Context, document: Doc, name: Name, update: bool = False):
    """Create a scene with camera and tag visibility only, or explicitly update those fields on an existing scene."""
    return await call("scene", locals())


@tool(writes=True)
async def set_visibility(ctx: Context, document: Doc, tags: dict[str, bool],
                         folders: Optional[dict[str, bool]] = None, scene: Optional[Name] = None):
    """Change current tag/folder visibility, or saved overrides on a named scene. Use full slash-separated folder names."""
    return await call("visibility", locals())


@tool(writes=True, external=True)
async def import_asset(ctx: Context, document: Doc, file: File, position_mm: Point = (0, 0, 0)):
    """Insert SKP at its origin point in mm or import a GLB at native origin into an untitled staging document only. Root context."""
    return await call("import_asset", locals())


@tool(writes=True, external=True)
async def export_asset(ctx: Context, document: Doc, file: File, path: Optional[Path] = None):
    """Save a component definition in local coordinates to a new SKP, or export the model to GLB if the host supports it. No overwrite."""
    return await call("export_asset", locals())


@tool(writes=True)
async def set_dynamic_value(ctx: Context, document: Doc, path: Path, attribute: Name,
                            value: float):
    """Set an existing numeric instance parameter in its native DC units and redraw via Dynamic Components. No formulas."""
    return await call("dynamic", locals())


@tool(writes=True, external=True)
async def create_texture(ctx: Context, document: Doc, name: Name, file: File,
                         width_mm: Annotated[float, Field(gt=0)], height_mm: Annotated[float, Field(gt=0)]):
    """Create a named material from a local PNG/JPEG and set physical texture size in mm."""
    return await call("texture", locals())


@tool(writes=True)
async def map_face_texture(ctx: Context, document: Doc, face_path: Path, material: Name,
                           points_mm: tuple[Point, Point, Point], uv: tuple[Point, Point, Point]):
    """Set front UV mapping on an unshared face by three world points and three normalized (u,v,1) coordinates."""
    return await call("map_texture", locals())


@tool(writes=True)
async def section_cut(ctx: Context, document: Doc, origin_mm: Optional[Point] = None,
                      normal: Optional[Point] = None, name: Name = "Section"):
    """Create and activate a section plane at model root. Omit origin and normal to deactivate the root cut."""
    return await call("section", locals())


class Dimension(Strict):
    start_mm: Point
    end_mm: Point
    offset_mm: Point
    tag: Name


class Edit(Strict):
    path: Path
    name: Optional[Name] = None
    tag: Optional[Name] = None
    translate_mm: Optional[Point] = None
    material: Optional[Name] = None


@tool(writes=True)
async def edit_batch(ctx: Context, document: Doc, edits: Optional[list[Edit]] = None,
                     dimensions: Optional[list[Dimension]] = None):
    """Atomically rename, tag, translate instances in world mm, paint instances, add tagged linear dimensions. One undo. Reject shared parent definitions."""
    return await call("batch", locals())


@tool(writes=True)
async def extrude_profile(ctx: Context, document: Doc, name: Name,
                          points_mm: Annotated[list[Point], Field(min_length=3, max_length=512)],
                          height_mm: float, parent: Optional[Path] = None,
                          corner_radii_mm: Optional[list[Annotated[float, Field(ge=0)]]] = None,
                          segments: Annotated[int, Field(ge=2, le=48)] = 8):
    """Extrude a planar polygon along its winding normal. Set corner_radii_mm per vertex (zero for a sharp corner). World mm, unshared parent."""
    return await call("profile", locals())


@tool(writes=True)
async def sweep_profile(ctx: Context, document: Doc, name: Name,
                        rail_mm: Annotated[list[Point], Field(min_length=2, max_length=256)],
                        radius_mm: Annotated[float, Field(gt=0)], segments: Annotated[int, Field(ge=6, le=96)] = 24):
    """Sweep a circular profile along a 3D polyline (pipes, rails and curved handles). Root group, world mm."""
    return await call("sweep", locals())
