"""Run with --scratch DOCUMENT_KEY on a disposable untitled model. Adds geometry."""
import argparse
import asyncio
import json

from sketchup_mcp import interior


async def check(document):
    interior.register(interior.mcp)

    async def call(name, /, **args):
        result = await interior.mcp.call_tool(name, args)
        if hasattr(result, "isError") and result.isError:
            raise RuntimeError(result.content[0].text)
        return json.loads(result[0].text)

    state = await call("interior_state")
    if state["document"] != document or state["file"] or state["editing"]:
        raise RuntimeError("Only a new untitled document in root context is supported")

    async def block(x, name):
        return await call("extrude_profile", document=document, name=name,
                          points_mm=[[x, 0, 0], [x+100, 0, 0], [x+100, 100, 0], [x, 100, 0]],
                          corner_radii_mm=[20, 20, 0, 0], height_mm=30)

    a = (await block(0, "Worktop"))["path"]
    b = (await block(130, "Adjacent"))["path"]
    c = (await block(80, "Crossing"))["path"]
    for mode in ["bounds", "surfaces"]:
        gap = await call("measure_clearance", first=a, second=b, mode=mode)
        assert abs(gap["distance_mm"] - 30) < 0.001, gap
        pairs = await call("scan_clashes", paths=[a,b,c], mode=mode)
        assert pairs["count"] == 2, pairs
    baseline = await call("model_snapshot")
    await call("edit_batch", document=document, edits=[{"path":b, "translate_mm":[10,0,0]}])
    diff = await call("model_snapshot", previous=baseline["snapshot"])
    assert b in diff["changed"]["paths"]
    try:
        await call("edit_batch", document=document,
                   edits=[{"path":a, "name":"Rollback"}, {"path":b, "tag":"__missing_test_tag__"}])
    except RuntimeError as err:
        assert "Missing tag" in str(err), err
    else:
        raise AssertionError("Invalid batch unexpectedly committed")
    assert (await call("inspect_instance", path=a))["names"] == ["Worktop"]
    print("Geometry, gap, contacts, snapshot and rollback OK")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--scratch", required=True)
    asyncio.run(check(parser.parse_args().scratch))
