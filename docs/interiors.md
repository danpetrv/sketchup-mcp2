# Interiors profile

Start with `interior_state` to identify the document. Use its `document` string for
writes. New write tools reject a changed document or an open editing context.
A persistent path identifies a placement in that model. Re-query after an
explode, replacement or change to a shared definition. Coordinates are world mm.
SketchUp's own entity IDs remain available for the base tools.

## Inspect and compare

- `find_instances` searches the entire Outliner. Filter by name, ancestor, subtree
  (`under`), tag and effective tag/hidden visibility. The optional `room_outline`
  is the path of a group containing one horizontal face. A placement qualifies
  if its world box center projects onto that face. Neither test checks line of sight.
- `inspect_instance` reports axes, child paths, material, dynamic values and a sample
  of face paths. `model_snapshot` compares placement metadata, transforms, visibility
  and boxes. It keeps eight baselines in process memory, reports up to 100 paths
  per category and cannot detect arbitrary mesh edits that preserve those fields.
- `scene_visibility` reads stored overrides. `capture_views` returns one to six PNGs
  in order. It previews saved cameras and tag/folder visibility without applying
  page-specific style, hidden objects, sections or environment. Fixed eye and target
  override the saved camera. Framing a `focus` path does not hide obstructions.
  Two-point and photo cameras are refused to avoid losing the original view.

Example arguments for `capture_views` comparing kitchen variants:

```json
{"views":[
  {"scene":"Layout A","eye_mm":[1000,2800,1600],"target_mm":[2200,800,1200],"fov":60},
  {"scene":"Layout B","eye_mm":[1000,2800,1600],"target_mm":[2200,800,1200],"fov":60}
],"size":960}
```

## Measure and edit

- `measure_clearance` returns the gap and two witness points. `scan_clashes` screens
  a list of disjoint visible paths. Bounding boxes are conservative candidates.
  Use `mode="surfaces"` for triangle distances. Contact and crossing both give zero.
  Fully enclosed objects can have a positive surface gap. These are geometric
  measurements of the current pose, not motion or solid-volume tests. The search
  stops after 12 seconds or 50,000 triangles per path. Narrow the selection to retry.
  `probe_space` raycasts from a point along world directions.
- `set_camera`, `switch_scene`, `save_view_scene` and `set_visibility` change the
  view or saved scene. Creating a scene captures only camera and tags. Updating
  requires `update=true`. Current and stored visibility can differ.
- `edit_batch` groups translations, renaming, instance paint, tags and free-standing
  linear dimensions into one undo. Each dimension needs start, end, offset in mm and
  an existing tag. Shared parents are refused. Changes elsewhere in the batch
  roll back on error. Keep scene changes separate.
- `extrude_profile` accepts per-vertex corner radii. For a worktop use a winding
  such as `[[0,0,0],[900,0,0],[900,600,0],[0,600,0]]` and
  `corner_radii_mm=[20,20,0,0]`. `sweep_profile` follows a polyline with a circular
  section. `section_cut` sets or deactivates the root cut.
- `create_texture` reads a local PNG/JPEG. `map_face_texture` maps three points to
  coordinates on an unshared face. `set_dynamic_value` needs Dynamic Components
  and an existing numeric parameter in native units. A redraw can resize or
  rebuild nested geometry. Inspect the result before any retry after a timeout.
- `import_asset` places a SKP or stages a GLB at native origin in a new untitled
  document. `export_asset` writes a component definition in local coordinates to
  SKP or uses the host's whole-model GLB exporter. Use a fresh destination.
  Check scale, normals, material mapping and solid status after an exchange.

## Development and privacy

The profile calls the signed extension's existing Ruby evaluation endpoint.
The package includes the Ruby sources and encodes arguments as JSON data. It
inherits the extension gate, token and transport rules. No third-party service
is needed. The MCP client receives requested model metadata, paths and images.
Keep credentials, documents, screenshots and personal paths out of public commits.

Keep the upstream MIT license and NOTICE. Use a separate feature branch, keep
`origin` pointing to your fork, and fetch the original project as `upstream`.

```sh
git fetch upstream master --tags
git log --oneline HEAD..upstream/master
git merge upstream/master
uv sync --locked --extra dev
SKETCHUP_MCP_CONTRACT=1 uv run --locked pytest -q
ruby test/run_all.rb
uv build --wheel
```

Run the wire contract with a supported Ruby and install minitest and rubyzip for
the extension suite. Verify the signed plugin compatibility and the packaged
Ruby files after each merge. Use an empty disposable document to run
`uv run examples/interiors_smoke.py --scratch DOCUMENT_KEY` with the document key
from `interior_state`. This **adds test geometry**. Never run it on a working model.
No tool in this profile automatically saves the current document.
