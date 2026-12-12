#!/usr/bin/env python3
"""Tests for scripts/zim-claude-deepai-proxy.

Run directly:

    python3 tests/test-deepai-proxy.py

The unit tests load the proxy as a module and check the native translation:
Anthropic ``tool_use`` blocks to OpenAI ``tool_calls``, ``tool_result`` blocks
to ``role: "tool"`` messages, images to ``image_url`` parts, ``tool_choice``
mapping, and the model-id prefix rule.

The integration tests start a fake DeepAI endpoint and the real proxy in a
subprocess, then speak Anthropic Messages to it over loopback -- the same path
Claude Code takes. The fake upstream enforces the two rules that are not
standard about the real endpoint: ``stream`` defaults to true, and the model id
is unprefixed on the wire.
"""

from __future__ import annotations

import importlib.util
import json
import os
import subprocess
import sys
import tempfile
import threading
import time
import unittest
import urllib.error
import urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from importlib.machinery import SourceFileLoader

sys.dont_write_bytecode = True

HERE = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.dirname(HERE)
PROXY_PATH = os.path.join(REPO, "scripts", "zim-claude-deepai-proxy")

loader = SourceFileLoader("deepai_proxy", PROXY_PATH)
spec = importlib.util.spec_from_loader("deepai_proxy", loader)
proxy = importlib.util.module_from_spec(spec)
loader.exec_module(proxy)

TOOLS = [
    {
        "name": "read_file",
        "description": "Read a file",
        "input_schema": {
            "type": "object",
            "properties": {"path": {"type": "string"}},
            "required": ["path"],
        },
    },
    {
        "name": "run",
        "description": "Run a command",
        "input_schema": {
            "type": "object",
            "properties": {"cmd": {"type": "string"}},
            "required": ["cmd"],
        },
    },
]


def anthropic_request(stream=False):
    return {
        "model": "deepai/glm-5.3-flash",
        "max_tokens": 1024,
        "system": "You are terse.",
        "messages": [{"role": "user", "content": "Read a.txt"}],
        "tools": TOOLS,
        "stream": stream,
    }


# ---------------------------------------------------------------------------
# unit: request translation
# ---------------------------------------------------------------------------


class RequestTranslationTests(unittest.TestCase):
    def test_system_prompt_is_its_own_message(self):
        messages = proxy.anthropic_messages("Be terse.", [
            {"role": "user", "content": "hi"}])
        self.assertEqual(messages[0], {"role": "system", "content": "Be terse."})
        self.assertEqual(messages[1], {"role": "user", "content": "hi"})

    def test_tool_use_becomes_native_tool_calls(self):
        messages = proxy.anthropic_messages(None, [
            {"role": "user", "content": "read it"},
            {"role": "assistant", "content": [
                {"type": "text", "text": "Reading."},
                {"type": "tool_use", "id": "toolu_1", "name": "read_file",
                 "input": {"path": "a.txt"}},
            ]},
        ])
        assistant = messages[1]
        self.assertEqual(assistant["role"], "assistant")
        self.assertEqual(assistant["content"], "Reading.")
        self.assertEqual(len(assistant["tool_calls"]), 1)
        call = assistant["tool_calls"][0]
        self.assertEqual(call["id"], "toolu_1")
        self.assertEqual(call["type"], "function")
        self.assertEqual(call["function"]["name"], "read_file")
        self.assertEqual(json.loads(call["function"]["arguments"]),
                         {"path": "a.txt"})

    def test_a_tool_only_turn_has_null_content(self):
        messages = proxy.anthropic_messages(None, [
            {"role": "user", "content": "read it"},
            {"role": "assistant", "content": [
                {"type": "tool_use", "id": "toolu_1", "name": "read_file",
                 "input": {"path": "a.txt"}},
            ]},
        ])
        # The endpoint accepts null content for a tool-only turn and rejects an
        # empty string, so null is the honest value.
        self.assertIsNone(messages[1]["content"])
        self.assertEqual(len(messages[1]["tool_calls"]), 1)

    def test_tool_result_becomes_a_tool_role_message(self):
        messages = proxy.anthropic_messages(None, [
            {"role": "user", "content": "read it"},
            {"role": "assistant", "content": [
                {"type": "tool_use", "id": "toolu_1", "name": "read_file",
                 "input": {"path": "a.txt"}},
            ]},
            {"role": "user", "content": [
                {"type": "tool_result", "tool_use_id": "toolu_1",
                 "content": "hello"},
            ]},
        ])
        tool_message = messages[2]
        self.assertEqual(tool_message["role"], "tool")
        self.assertEqual(tool_message["tool_call_id"], "toolu_1")
        self.assertEqual(tool_message["content"], "hello")

    def test_parallel_tool_results_keep_their_ids(self):
        messages = proxy.anthropic_messages(None, [
            {"role": "user", "content": "do both"},
            {"role": "assistant", "content": [
                {"type": "tool_use", "id": "a", "name": "read_file",
                 "input": {"path": "a"}},
                {"type": "tool_use", "id": "b", "name": "run",
                 "input": {"cmd": "ls"}},
            ]},
            {"role": "user", "content": [
                {"type": "tool_result", "tool_use_id": "a", "content": "A"},
                {"type": "tool_result", "tool_use_id": "b", "content": "B"},
            ]},
        ])
        self.assertEqual(len(messages[1]["tool_calls"]), 2)
        self.assertEqual([m["tool_call_id"] for m in messages[2:]],
                         ["a", "b"])

    def test_an_image_becomes_an_image_url_part(self):
        messages = proxy.anthropic_messages(None, [
            {"role": "user", "content": [
                {"type": "text", "text": "what is this"},
                {"type": "image", "source": {
                    "type": "base64", "media_type": "image/png",
                    "data": "AAAA"}},
            ]},
        ])
        content = messages[0]["content"]
        self.assertIsInstance(content, list)
        self.assertEqual(content[0], {"type": "text", "text": "what is this"})
        self.assertEqual(content[1]["type"], "image_url")
        self.assertEqual(content[1]["image_url"]["url"],
                         "data:image/png;base64,AAAA")

    def test_a_url_image_passes_through(self):
        messages = proxy.anthropic_messages(None, [
            {"role": "user", "content": [
                {"type": "image", "source": {
                    "type": "url", "url": "https://x/y.png"}},
            ]},
        ])
        self.assertEqual(messages[0]["content"][0]["image_url"]["url"],
                         "https://x/y.png")

    def test_a_document_becomes_a_note(self):
        messages = proxy.anthropic_messages(None, [
            {"role": "user", "content": [
                {"type": "document", "source": {"type": "base64"}},
            ]},
        ])
        self.assertIn("document omitted", messages[0]["content"])

    def test_a_request_with_no_user_turn_gets_one(self):
        messages = proxy.anthropic_messages("sys", [])
        self.assertEqual(messages[-1]["role"], "user")

    def test_consecutive_user_text_turns_are_merged(self):
        messages = proxy.anthropic_messages(None, [
            {"role": "user", "content": "one"},
            {"role": "user", "content": "two"},
        ])
        self.assertEqual(len(messages), 1)
        self.assertEqual(messages[0]["content"], "one\n\ntwo")

    def test_tools_are_translated_to_function_schemas(self):
        tools = proxy.translate_tools(TOOLS)
        self.assertEqual(len(tools), 2)
        self.assertEqual(tools[0]["type"], "function")
        self.assertEqual(tools[0]["function"]["name"], "read_file")
        self.assertEqual(tools[0]["function"]["parameters"]["type"], "object")

    def test_a_tool_without_an_object_schema_gets_an_empty_one(self):
        tools = proxy.translate_tools([
            {"name": "x", "input_schema": {"type": "string"}}])
        self.assertEqual(tools[0]["function"]["parameters"],
                         {"type": "object", "properties": {}})

    def test_tool_choice_maps_all_three_forms(self):
        self.assertEqual(proxy.translate_tool_choice({"type": "auto"}), "auto")
        self.assertEqual(proxy.translate_tool_choice({"type": "any"}),
                         "required")
        self.assertEqual(proxy.translate_tool_choice({"type": "none"}), "none")
        self.assertEqual(
            proxy.translate_tool_choice({"type": "tool", "name": "run"}),
            {"type": "function", "function": {"name": "run"}})

    def test_the_deepai_prefix_is_stripped(self):
        self.assertEqual(proxy.upstream_model("deepai/glm-5.3-flash",
                                              "deepai/glm-5.3-flash"),
                         "glm-5.3-flash")

    def test_an_anthropic_tier_name_falls_back_to_the_picked_model(self):
        for name in ("claude-sonnet-4-5", "sonnet", "haiku", "opus"):
            self.assertEqual(
                proxy.upstream_model(name, "deepai/glm-5.3-flash"),
                "glm-5.3-flash")

    def test_another_providers_id_falls_back(self):
        self.assertEqual(
            proxy.upstream_model("deepseek/deepseek-v4.1-flash",
                                 "deepai/glm-5.3-flash"),
            "glm-5.3-flash")

    def test_stream_is_always_explicit(self):
        # The endpoint streams by default, so a request that omits the flag
        # would get an SSE body for a non-streaming client.
        payload = proxy.build_payload(anthropic_request(), "deepai/glm-5.3-flash")
        self.assertIs(payload["stream"], False)
        payload = proxy.build_payload(anthropic_request(stream=True),
                                      "deepai/glm-5.3-flash")
        self.assertIs(payload["stream"], True)

    def test_max_tokens_is_capped(self):
        body = anthropic_request()
        body["max_tokens"] = 999999
        payload = proxy.build_payload(body, "deepai/glm-5.3-flash", 8192)
        self.assertEqual(payload["max_tokens"], 8192)

    def test_tools_and_choice_ride_along(self):
        body = anthropic_request()
        body["tool_choice"] = {"type": "any"}
        payload = proxy.build_payload(body, "deepai/glm-5.3-flash")
        self.assertEqual(len(payload["tools"]), 2)
        self.assertEqual(payload["tool_choice"], "required")

    def test_no_tools_means_no_tools_key(self):
        body = anthropic_request()
        body.pop("tools")
        payload = proxy.build_payload(body, "deepai/glm-5.3-flash")
        self.assertNotIn("tools", payload)


# ---------------------------------------------------------------------------
# unit: response translation
# ---------------------------------------------------------------------------


class ResponseTranslationTests(unittest.TestCase):
    def test_a_native_tool_call_becomes_a_tool_use_block(self):
        data = {"choices": [{
            "message": {"content": None, "tool_calls": [{
                "id": "call_1", "type": "function",
                "function": {"name": "read_file",
                             "arguments": '{"path": "a.txt"}'}}]},
            "finish_reason": "tool_calls",
        }], "usage": {"prompt_tokens": 5, "completion_tokens": 2}}
        result = proxy.openai_to_anthropic(data, "glm-5.3-flash")
        self.assertEqual(result["stop_reason"], "tool_use")
        self.assertEqual(result["content"][0]["type"], "tool_use")
        self.assertEqual(result["content"][0]["id"], "call_1")
        self.assertEqual(result["content"][0]["input"], {"path": "a.txt"})

    def test_prose_and_a_call_both_survive(self):
        data = {"choices": [{
            "message": {"content": "Reading it.",
                        "tool_calls": [{
                            "id": "c", "type": "function",
                            "function": {"name": "read_file",
                                         "arguments": '{"path": "a"}'}}]},
            "finish_reason": "tool_calls",
        }]}
        result = proxy.openai_to_anthropic(data, "m")
        self.assertEqual(result["content"][0],
                         {"type": "text", "text": "Reading it."})
        self.assertEqual(result["content"][1]["type"], "tool_use")

    def test_parallel_calls_become_parallel_blocks(self):
        data = {"choices": [{
            "message": {"content": None, "tool_calls": [
                {"id": "a", "type": "function",
                 "function": {"name": "read_file", "arguments": '{"path":"a"}'}},
                {"id": "b", "type": "function",
                 "function": {"name": "run", "arguments": '{"cmd":"ls"}'}},
            ]},
            "finish_reason": "tool_calls",
        }]}
        result = proxy.openai_to_anthropic(data, "m")
        self.assertEqual([b["name"] for b in result["content"]],
                         ["read_file", "run"])

    def test_finish_length_is_max_tokens(self):
        data = {"choices": [{"message": {"content": "x"},
                             "finish_reason": "length"}]}
        self.assertEqual(proxy.openai_to_anthropic(data, "m")["stop_reason"],
                         "max_tokens")

    def test_an_empty_reply_still_has_one_block(self):
        data = {"choices": [{"message": {"content": ""},
                             "finish_reason": "stop"}]}
        result = proxy.openai_to_anthropic(data, "m")
        self.assertEqual(result["content"], [{"type": "text", "text": ""}])

    def test_usage_is_carried(self):
        data = {"choices": [{"message": {"content": "x"},
                             "finish_reason": "stop"}],
                "usage": {"prompt_tokens": 11, "completion_tokens": 7}}
        usage = proxy.openai_to_anthropic(data, "m")["usage"]
        self.assertEqual(usage["input_tokens"], 11)
        self.assertEqual(usage["output_tokens"], 7)

    def test_errors_are_actionable(self):
        self.assertIn("DeepAI rejected the API key",
                      proxy.explain_failure(
                          401, '{"error":{"message":"Sign in to DeepAI to use '
                               'DeepAI Code.","type":"auth_required"}}'))
        self.assertIn("does not serve that model",
                      proxy.explain_failure(
                          400, '{"error":{"message":"Model \'nope\' is not '
                               'available on this endpoint.",'
                               '"type":"model_not_found"}}'))
        self.assertIn("client version",
                      proxy.explain_failure(
                          426, '{"error":{"message":"This version of DeepAI '
                               'Code is no longer supported.",'
                               '"type":"lane_version_unsupported"}}'))
        self.assertIn("rate-limited",
                      proxy.explain_failure(429, '{"error":{"message":"rate limit"}}'))


# ---------------------------------------------------------------------------
# the proxy over loopback, against a fake DeepAI endpoint
# ---------------------------------------------------------------------------


class FakeUpstream(BaseHTTPRequestHandler):
    """A stand-in for DeepAI that enforces the endpoint's real quirks."""

    protocol_version = "HTTP/1.1"

    def log_message(self, *args):
        pass

    def _json(self, status, payload):
        raw = json.dumps(payload).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(raw)))
        self.send_header("Connection", "close")
        self.end_headers()
        self.wfile.write(raw)
        self.close_connection = True

    def do_GET(self):
        if self.path.split("?")[0].endswith("/models"):
            self._json(200, {"models": [
                {"id": "glm-5.3-flash", "name": "GLM 5.3 Flash",
                 "input": ["text", "image"], "contextWindow": 320000,
                 "maxTokens": 131072, "theosPerRequest": "0"},
                {"id": "some-image-model", "name": "Image",
                 "input": ["image"], "contextWindow": 0,
                 "theosPerRequest": "0"},
            ]})
            return
        self._json(404, {"error": {"message": "no route"}})

    def do_POST(self):
        length = int(self.headers.get("Content-Length") or 0)
        body = json.loads(self.rfile.read(length) or b"{}")
        self.server.seen_body = body
        self.server.seen_auth = self.headers.get("Authorization")
        self.server.seen_key = self.headers.get("api-key")

        if getattr(self.server, "fail", False):
            self._json(401, {"error": {
                "message": "Sign in to DeepAI to use DeepAI Code.",
                "type": "auth_required", "code": "auth_required"}})
            return

        # The real endpoint streams by default. A proxy that forgets to set
        # ``stream`` explicitly would get an SSE body for a non-streaming
        # client, so the fake enforces the same rule.
        streaming = body.get("stream", True)

        if streaming:
            self.send_response(200)
            self.send_header("Content-Type", "text/event-stream")
            self.send_header("Connection", "close")
            self.end_headers()
            chunks = [
                {"choices": [{"delta": {"role": "assistant"},
                              "finish_reason": None}]},
                {"choices": [{"delta": {"content": "Reading it.\n"},
                              "finish_reason": None}]},
                {"choices": [{"delta": {"tool_calls": [{
                    "index": 0, "id": "call_1", "type": "function",
                    "function": {"name": "read_file", "arguments": ""}}]},
                    "finish_reason": None}]},
                {"choices": [{"delta": {"tool_calls": [{
                    "index": 0,
                    "function": {"arguments": '{"path": '}}]},
                    "finish_reason": None}]},
                {"choices": [{"delta": {"tool_calls": [{
                    "index": 0,
                    "function": {"arguments": '"a.txt"}'}}]},
                    "finish_reason": None}]},
                {"choices": [{"delta": {}, "finish_reason": "tool_calls"}]},
                {"choices": [], "usage": {"prompt_tokens": 10,
                                          "completion_tokens": 6}},
            ]
            for chunk in chunks:
                self.wfile.write(("data: " + json.dumps(chunk) + "\n\n").encode())
                self.wfile.flush()
            self.wfile.write(b"data: [DONE]\n\n")
            self.wfile.flush()
            self.close_connection = True
            return

        self._json(200, {
            "choices": [{
                "message": {"content": None, "tool_calls": [{
                    "id": "call_1", "type": "function",
                    "function": {"name": "read_file",
                                 "arguments": '{"path": "a.txt"}'}}]},
                "finish_reason": "tool_calls",
            }],
            "usage": {"prompt_tokens": 5, "completion_tokens": 2},
        })


class LiveProxyTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.upstream = ThreadingHTTPServer(("127.0.0.1", 0), FakeUpstream)
        cls.upstream.daemon_threads = True
        cls.upstream.fail = False
        cls.upstream_thread = threading.Thread(
            target=cls.upstream.serve_forever, daemon=True)
        cls.upstream_thread.start()

        cls.tmp = tempfile.mkdtemp(prefix="zim-deepai-test-")
        cls.port_file = os.path.join(cls.tmp, "port")
        cls.proc = subprocess.Popen([
            sys.executable, PROXY_PATH,
            "--port", "0",
            "--port-file", cls.port_file,
            "--upstream", "http://127.0.0.1:%d"
                         % cls.upstream.server_address[1],
            "--model", "deepai/glm-5.3-flash",
            "--max-output", "8192",
        ], stdout=subprocess.DEVNULL, stderr=subprocess.PIPE)
        deadline = time.time() + 10
        while time.time() < deadline:
            if os.path.exists(cls.port_file) and os.path.getsize(cls.port_file):
                break
            if cls.proc.poll() is not None:
                raise RuntimeError("proxy exited: %s"
                                   % cls.proc.stderr.read().decode())
            time.sleep(0.05)
        else:
            raise RuntimeError("proxy did not write a port")
        with open(cls.port_file, encoding="utf-8") as handle:
            cls.port = int(handle.read().strip())
        cls.base = "http://127.0.0.1:%d" % cls.port

    @classmethod
    def tearDownClass(cls):
        cls.proc.terminate()
        try:
            cls.proc.wait(5)
        except subprocess.TimeoutExpired:
            cls.proc.kill()
        cls.upstream.shutdown()
        cls.upstream.server_close()

    def url(self, path):
        return self.base + path

    def post(self, path, body, headers=None):
        request = urllib.request.Request(
            self.url(path), data=json.dumps(body).encode(),
            headers=headers or {"Content-Type": "application/json",
                                "Authorization": "Bearer sk-test"},
            method="POST")
        return urllib.request.urlopen(request, timeout=10)

    def test_health(self):
        with urllib.request.urlopen(self.url("/health"), timeout=5) as response:
            data = json.loads(response.read())
        self.assertTrue(data["ok"])
        self.assertEqual(data["tools"], "native")

    def test_non_streaming_turn_returns_a_tool_use_block(self):
        self.upstream.fail = False
        with self.post("/v1/messages", anthropic_request()) as response:
            data = json.loads(response.read())
        self.assertEqual(data["type"], "message")
        self.assertEqual(data["stop_reason"], "tool_use")
        self.assertEqual(data["content"][0]["type"], "tool_use")
        self.assertEqual(data["content"][0]["name"], "read_file")
        self.assertEqual(data["content"][0]["input"], {"path": "a.txt"})
        # The key travels as the DeepAI ``api-key`` header, not as a bearer
        # token: that is the header the endpoint reads.
        self.assertEqual(self.upstream.seen_key, "sk-test")
        body = self.upstream.seen_body
        # The prefix is stripped on the wire.
        self.assertEqual(body["model"], "glm-5.3-flash")
        self.assertEqual(body["max_tokens"], 1024)
        # Native tools ride along; there is no prompt emulation.
        self.assertEqual(len(body["tools"]), 2)
        self.assertIs(body["stream"], False)

    def test_streaming_turn_emits_anthropic_events(self):
        self.upstream.fail = False
        with self.post("/v1/messages", anthropic_request(stream=True)) as response:
            raw = response.read().decode()
        self.assertIn("event: message_start", raw)
        self.assertIn('"text_delta"', raw)
        self.assertIn('"type": "tool_use"', raw)
        self.assertIn('"partial_json"', raw)
        self.assertIn('"stop_reason": "tool_use"', raw)
        self.assertIn("event: message_stop", raw)
        # Text and the tool block must not share an index.
        self.assertIn('"index": 0', raw)
        self.assertIn('"index": 1', raw)

    def test_upstream_auth_failure_is_an_anthropic_error(self):
        self.upstream.fail = True
        try:
            self.post("/v1/messages", anthropic_request())
        except urllib.error.HTTPError as error:
            self.assertEqual(error.code, 401)
            body = json.loads(error.read())
            error.close()
        else:
            self.fail("expected an HTTP error")
        self.assertEqual(body["type"], "error")
        self.assertEqual(body["error"]["type"], "authentication_error")
        self.assertIn("DeepAI", body["error"]["message"])

    def test_models_route_reshapes_the_catalogue(self):
        with urllib.request.urlopen(urllib.request.Request(
                self.url("/v1/models"),
                headers={"Authorization": "Bearer sk-test"}), timeout=5) as response:
            data = json.loads(response.read())
        ids = [entry["id"] for entry in data["data"]]
        self.assertIn("deepai/glm-5.3-flash", ids)
        # Image-only models are not usable by Claude Code and are filtered out.
        self.assertNotIn("deepai/some-image-model", ids)

    def test_count_tokens(self):
        with self.post("/v1/messages/count_tokens",
                       anthropic_request()) as response:
            data = json.loads(response.read())
        self.assertGreater(data["input_tokens"], 0)


if __name__ == "__main__":
    unittest.main(verbosity=2)
