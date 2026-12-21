import json

import httpx
import pytest

from amia.config import Settings
from amia.db import DB
from amia.llm import LLM, SCORE_SCHEMA, VIEW_SCHEMA

SCORE = {"novelty": 3, "sentiment": 2, "relevance": 4, "rationale": "r", "citation": "c"}


def _llm(tmp_path, monkeypatch, content, done="stop", status=200):
    sent = []

    def post(url, json=None, timeout=None):
        sent.append((url, json))
        return httpx.Response(status, json={"message": {"content": content}, "done_reason": done, "prompt_eval_count": 10, "eval_count": 5})

    monkeypatch.setattr("amia.llm.httpx.post", post)
    url = f"sqlite:///{tmp_path / 'o.db'}"
    db = DB(url)
    db.init_schema()
    s = Settings(database_url=url, mock=False, openrouter_api_key="", scoring_model="ollama/qwen3:8b", decision_model="ollama/gpt-oss:20b")
    return LLM(s, db), db, sent


def test_ollama_scores_and_views_without_an_openrouter_key(tmp_path, monkeypatch):
    llm, db, sent = _llm(tmp_path, monkeypatch, json.dumps(SCORE))
    assert not llm.fake
    batch = llm.submit_scoring_batch([{"custom_id": "a", "item_type": "news", "body": "x"}])
    assert llm.collect_batch(batch)["a"]["relevance"] == 4
    llm.view({"ticker": "AAA"})
    (url, score), (_, view) = sent
    assert url == "http://127.0.0.1:11434/api/chat"
    assert (score["model"], score["think"], score["format"]) == ("qwen3:8b", False, SCORE_SCHEMA)
    assert (view["model"], view["think"], view["format"]) == ("gpt-oss:20b", "medium", VIEW_SCHEMA)
    assert score["options"]["num_ctx"] == view["options"]["num_ctx"] >= 16384
    assert db.scalar("SELECT COUNT(*) FROM llm_spend") == 2
    assert db.scalar("SELECT SUM(usd) FROM llm_spend") == 0


def test_ollama_errors_and_cut_off_answers_raise(tmp_path, monkeypatch):
    llm, _, _ = _llm(tmp_path, monkeypatch, "{", done="length")
    with pytest.raises(RuntimeError, match="max_tokens"):
        llm.view({"ticker": "AAA"})
    llm, _, _ = _llm(tmp_path, monkeypatch, "", status=404)
    with pytest.raises(RuntimeError, match="Ollama 404"):
        llm.view({"ticker": "AAA"})


def test_local_scoring_saves_in_chunks_and_requeues_when_the_server_is_down(tmp_path, monkeypatch):
    import gzip

    from amia import pipeline
    from amia.data.mock import MockProviders

    url = f"sqlite:///{tmp_path / 'p.db'}"
    s = Settings(database_url=url, mock=False, scoring_model="ollama/m", decision_model="ollama/m")
    pipe = pipeline.Pipeline(s, providers=MockProviders())
    pipe.notes = []
    monkeypatch.setattr(pipeline, "LOCAL_SCORING_CHUNK", 2)
    pipe.db.upsert(
        "text_items",
        [{"item_id": f"i{n}", "item_type": "news", "symbols": "AAA", "published_at": f"2026-12-0{n}T00:00:00Z", "body": gzip.compress(b"x"), "status": "pending", "created_at": ""} for n in range(1, 6)],
        ["item_id"],
    )

    def down(*a, **k):
        raise httpx.ConnectError("refused")

    monkeypatch.setattr("amia.llm.httpx.post", down)
    pipe.score_text(0)
    assert pipe.db.scalar("SELECT COUNT(*) FROM text_items WHERE status = 'pending'") == 5

    ok = httpx.Response(200, json={"message": {"content": json.dumps(SCORE)}, "done_reason": "stop"})
    monkeypatch.setattr("amia.llm.httpx.post", lambda *a, **k: ok)
    pipe.score_text(0)
    assert pipe.db.scalar("SELECT COUNT(*) FROM text_items WHERE status = 'scored'") == 5
    assert pipe.db.scalar("SELECT COUNT(*) FROM llm_batches") == 4  # one refused, then 2 + 2 + 1


def test_a_thinking_loop_is_retried_once_with_some_randomness(tmp_path, monkeypatch):
    answers = iter([("", "length"), (json.dumps({"ok": 1}), "stop")])
    sent = []

    def post(url, json=None, timeout=None):
        sent.append(json)
        content, done = next(answers)
        return httpx.Response(200, json={"message": {"content": content}, "done_reason": done, "eval_count": 10000})

    llm, db, _ = _llm(tmp_path, monkeypatch, "")
    monkeypatch.setattr("amia.llm.httpx.post", post)
    assert llm.view({"ticker": "AAA"}) == {"ok": 1}
    assert [r["options"]["temperature"] for r in sent] == [0.0, 0.6]
    assert db.scalar("SELECT COUNT(*) FROM llm_spend") == 2


def test_a_database_hiccup_in_a_model_call_is_retried(tmp_path, monkeypatch):
    from sqlalchemy.exc import ProgrammingError

    from amia import pipeline
    from amia.data.mock import MockProviders

    url = f"sqlite:///{tmp_path / 'r.db'}"
    pipe = pipeline.Pipeline(Settings(database_url=url, mock=True), providers=MockProviders())
    calls = []

    def fn(k):
        calls.append(k)
        if len(calls) == 1:
            raise ProgrammingError("x", {}, Exception("can't change 'autocommit' now"))
        if k == "BAD":
            raise RuntimeError("view hit max_tokens")
        return k

    monkeypatch.setattr(pipeline.time, "sleep", lambda s: None)
    out, _ = pipe._parallel(["A"], fn, "view")
    assert out == {"A": "A"} and calls == ["A", "A"]
    out, _ = pipe._parallel(["BAD"], fn, "view")
    assert out == {} and calls.count("BAD") == 1
