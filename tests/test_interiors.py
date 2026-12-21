"""Protocol tests do not need a running SketchUp or credentials."""
import base64
import json
import re
import shutil
import subprocess

import pytest
from mcp.server.fastmcp import FastMCP

from sketchup_mcp import interior as api


@pytest.fixture
def server(monkeypatch):
    app = FastMCP("test")
    api.register(app)
    monkeypatch.setattr(api, "SNAPSHOTS", api.OrderedDict())
    return app


async def test_profile(server):
    names = {t.name: t for t in await server.list_tools()}
    assert len(names) == 22
    assert names["measure_clearance"].annotations.readOnlyHint
    for name in ("set_camera", "edit_batch", "save_view_scene", "set_dynamic_value", "section_cut"):
        assert not names[name].annotations.readOnlyHint
        assert "document" in names[name].inputSchema["required"]
    assert names["import_asset"].annotations.openWorldHint


def test_payload_is_data():
    name = """Ручка ' " #{model} / 🪑"""
    source = api.program("find", dict(name=name))
    assert name not in source
    encoded = re.search(r"JSON.parse\('([^']+)'", source).group(1)
    assert json.loads(base64.b64decode(encoded)) == ["find", {"name": name}]


def test_finite():
    with pytest.raises(ValueError):
        api.program("camera", {"x": float("inf")})


@pytest.mark.skipif(not shutil.which("ruby"), reason="no Ruby on PATH")
def test_ruby_syntax():
    subprocess.run(["ruby", "-c"], input=api.program("state", {}), check=True, text=True)


async def test_gate_error_passthrough(server, monkeypatch):
    async def closed(ctx, code):
        return api.tools._error("disabled")
    monkeypatch.setattr(api.tools, "eval_ruby", closed)
    result = await server.call_tool("interior_state", {})
    assert result.isError and result.content[0].text == "disabled"


async def test_view_and_nested_arguments(server, monkeypatch):
    async def capture(ctx, code):
        data = json.loads(base64.b64decode(re.search(r"JSON.parse\('([^']+)'", code).group(1)))
        assert data[0] == "capture"
        assert data[1]["views"][0]["focus"] == "22.51"
        return json.dumps({"images": ["YQ==", "Yg=="], "count": 2})
    monkeypatch.setattr(api.tools, "eval_ruby", capture)
    result = await server.call_tool("capture_views", {"views": [{"focus": "22.51"}, {}]})
    assert [c.type for c in result.content] == ["text", "image", "image"]
    assert [c.data for c in result.content[1:]] == ["YQ==", "Yg=="]


@pytest.mark.parametrize("view", [{"focus":"1..2"}, {"typo":1}, {"eye_mm":[0,1]}])
def test_bad_view(view):
    with pytest.raises(ValueError):
        api.View.model_validate(view)


def test_changes_and_isolation(server):
    def snap(doc, rows, prev=None):
        return api.snapshot({"document": doc, "rows": [dict(path=p, tag=t) for p,t in rows]}, prev)
    a = snap("a", [("1.2","a"),("2.2","b")])
    b = snap("a", [("1.2","c"),("3.2","b")], a["snapshot"])
    assert b["changed"]["paths"] == ["1.2"]
    assert b["added"]["paths"] == ["3.2"]
    assert b["removed"]["paths"] == ["2.2"]
    with pytest.raises(ValueError):
        snap("b", [], a["snapshot"])
    for i in range(10):
        snap("a", [(str(i),"c")])
    assert len(api.SNAPSHOTS) == 8
    with pytest.raises(ValueError):
        snap("a", [], a["snapshot"])
