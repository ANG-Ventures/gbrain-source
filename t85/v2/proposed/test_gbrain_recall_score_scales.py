"""t85/v2/proposed/test_gbrain_recall_score_scales.py: proof for the proposed hermes-agent gbrain_recall.py change
(t85/v2/proposed/hermes-agent-gbrain_recall.patch). Loads the module by path (stdlib only), so it runs anywhere:
  GBRAIN_RECALL=<path to gbrain_recall.py> python3 -m pytest -q t85/v2/proposed/test_gbrain_recall_score_scales.py
Wire fixtures: v0.48 rows carry the fused score in `score`; v0.60 rows (score-contract.ts #7156) carry the rerank
logit in `score` and the replaced fused value in `fused_score`; a v0.60 row the contract left alone has no fused_score.
The v0.60 values are the outside read's fixture (-7.4, .49, .51, 1.22, 18.5)."""
import importlib.util
import json
import os

spec = importlib.util.spec_from_file_location("gbrain_recall", os.environ["GBRAIN_RECALL"])
gr = importlib.util.module_from_spec(spec)
spec.loader.exec_module(gr)


def payload(rows):
    return {"result": {"content": [{"type": "text", "text": json.dumps(rows)}]}}


V048 = [{"slug": "a", "page_id": 1, "title": "A", "score": 1.22},
        {"slug": "b", "page_id": 2, "title": "B", "score": 0.51},
        {"slug": "c", "page_id": 3, "title": "C", "score": 0.49}]
V060 = [{"slug": "a", "page_id": 1, "title": "A", "score": 18.5, "fused_score": 1.22},
        {"slug": "b", "page_id": 2, "title": "B", "score": 1.22, "fused_score": 0.51},
        {"slug": "c", "page_id": 3, "title": "C", "score": 0.51, "fused_score": 0.49},
        {"slug": "d", "page_id": 4, "title": "D", "score": -7.4, "fused_score": 0.8},
        {"slug": "e", "page_id": 5, "title": "E", "score": 0.49}]


def test_v048_unchanged():
    out = gr.parse_gbrain_results(payload(V048), 0.5)
    assert [h["file"] for h in out] == ["a", "b"]
    assert [h["score"] for h in out] == [1.22, 0.51]


def test_v060_gates_on_fused_score_not_the_logit():
    out = gr.parse_gbrain_results(payload(V060), 0.5)
    # d: logit -7.4 but fused 0.8 -> kept; c: logit .51 but fused .49 -> dropped; e: no fused, score .49 -> dropped
    assert [h["file"] for h in out] == ["a", "b", "d"]
    assert [h["score"] for h in out] == [1.22, 0.51, 0.8]


def test_v060_render_has_no_logit_percent():
    block = gr.render_gbrain_block(gr.parse_gbrain_results(payload(V060), 0.5))
    assert "1850%" not in block and "-740%" not in block
    assert "(122%)" in block and "(80%)" in block


def test_same_kept_set_on_both_scales_for_the_same_fused_values():
    a = {h["file"] for h in gr.parse_gbrain_results(payload(V048), 0.5)}
    b = {h["file"] for h in gr.parse_gbrain_results(payload(V060[:3]), 0.5)}
    assert a == b
