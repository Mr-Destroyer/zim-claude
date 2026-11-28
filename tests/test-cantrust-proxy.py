#!/usr/bin/env python3
"""Tests for scripts/zim-claude-cantrust-proxy.

Run directly:

    python3 tests/test-cantrust-proxy.py

The unit tests load the proxy as a module and check the emulated tool protocol:
the system-prompt contract, the two call syntaxes it parses, and the streaming
splitter that must never leak a fence to the client.

The integration tests start a fake CanTrust endpoint and the real proxy in a
subprocess, then speak Anthropic Messages to it over loopback -- the same path
Claude Code takes. The fake upstream is deliberately hostile: it strips
``tool_calls`` from responses and rejects ``role: tool``, ``content: null`` and
content arrays, exactly as the real gateway does.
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
PROXY_PATH = os.path.join(REPO, "scripts", "zim-claude-cantrust-proxy")

loader = SourceFileLoader("cantrust_proxy", PROXY_PATH)
spec = importlib.util.spec_from_loader("cantrust_proxy", loader)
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
            "properties": {"command": {"type": "string"}},
            "required": ["command"],
        },
    },
]


def anthropic_request(stream=False):
    return {
        "model": "claude-sonnet-4-5",  # a tier name, not a CanTrust id
        "max_tokens": 99999,
        "system": [{"type": "text", "text": "You are a test."}],
        "messages": [
            {"role": "user", "content": "read a.txt"},
            {
                "role": "assistant",
                "content": [
                    {"type": "text", "text": "Reading it."},
                    {
                        "type": "tool_use",
                        "id": "call_0",
                        "name": "read_file",
                        "input": {"path": "a.txt"},
                    },
                ],
            },
            {
                "role": "user",
                "content": [
                    {
                        "type": "tool_result",
                        "tool_use_id": "call_0",
                        "content": "hello",
                    }
                ],
            },
        ],
        "tools": TOOLS,
        "tool_choice": {"type": "auto"},
        "temperature": 0.2,
        "stop_sequences": ["STOP"],
        "stream": stream,
    }


# ---------------------------------------------------------------------------
# the protocol contract
# ---------------------------------------------------------------------------


class ProtocolTests(unittest.TestCase):
    def test_protocol_names_every_tool_and_its_schema(self):
        text = proxy.tool_protocol(TOOLS)
        self.assertIn("```tool_call", text)
        self.assertIn("## read_file", text)
        self.assertIn("## run", text)
        self.assertIn('"required": ["path"]', text)
        # The model is told not to use the XML form, because the gateway has
        # no native tool support and the XML form is what it drifts to.
        self.assertIn("<tool_calls>", text)

    def test_protocol_is_empty_without_tools(self):
        self.assertEqual(proxy.tool_protocol([]), "")

    def test_tool_choice_becomes_an_instruction(self):
        self.assertIn("MUST call at least one tool",
                      proxy.tool_protocol(TOOLS, {"type": "any"}))
        self.assertIn("MUST call the tool `run`",
                      proxy.tool_protocol(TOOLS, {"type": "tool", "name": "run"}))
        self.assertIn("Do NOT call any tool",
                      proxy.tool_protocol(TOOLS, {"type": "none"}))


class ParseTests(unittest.TestCase):
    def test_parses_the_fenced_form(self):
        text = ('```tool_call\n{"name": "read_file", '
                '"arguments": {"path": "a.txt"}}\n```')
        self.assertEqual(proxy.parse_calls(text),
                         [("read_file", {"path": "a.txt"}, None)])

    def test_parses_several_fences_as_parallel_calls(self):
        text = ('```tool_call\n{"name": "read_file", "arguments": {"path": "a"}}\n```\n'
                '```tool_call\n{"name": "run", "arguments": {"command": "ls"}}\n```')
        self.assertEqual(proxy.parse_calls(text), [
            ("read_file", {"path": "a"}, None),
            ("run", {"command": "ls"}, None),
        ])

    def test_parses_arguments_given_as_a_json_string(self):
        text = ('```tool_call\n{"name": "run", '
                '"arguments": "{\\"command\\": \\"ls\\"}"}\n```')
        self.assertEqual(proxy.parse_calls(text),
                         [("run", {"command": "ls"}, None)])

    def test_parses_the_native_xml_form(self):
        text = ('<tool_calls>\n<invoke name="read_file">\n'
                '<parameter name="path">a.txt</parameter>\n'
                '</invoke>\n</tool_calls>')
        self.assertEqual(proxy.parse_calls(text),
                         [("read_file", {"path": "a.txt"}, None)])

    def test_xml_parameter_that_is_json_keeps_its_type(self):
        text = ('<tool_calls><invoke name="run">'
                '<parameter name="args">["a", "b"]</parameter>'
                '</invoke></tool_calls>')
        self.assertEqual(proxy.parse_calls(text),
                         [("run", {"args": ["a", "b"]}, None)])

    def test_parses_a_call_wrapped_in_prose(self):
        text = ('Sure, let me look.\n```tool_call\n{"name": "run", '
                '"arguments": {"command": "ls"}}\n```')
        self.assertEqual(proxy.parse_calls(text),
                         [("run", {"command": "ls"}, None)])

    def test_ignores_a_fence_that_is_not_a_call(self):
        self.assertEqual(proxy.parse_calls("```tool_call\nnot json\n```"), [])
        self.assertEqual(proxy.parse_calls("```python\nprint(1)\n```"), [])

    def test_strip_calls_leaves_the_prose(self):
        text = ('Let me look.\n```tool_call\n{"name": "run", '
                '"arguments": {"command": "ls"}}\n```')
        self.assertEqual(proxy.strip_calls(text), "Let me look.")


# ---------------------------------------------------------------------------
# the streaming splitter
# ---------------------------------------------------------------------------


class SplitterTests(unittest.TestCase):
    def run_splitter(self, chunks):
        splitter = proxy.ToolCallSplitter()
        prose = "".join(splitter.feed(c) for c in chunks)
        prose += splitter.flush()
        return prose, splitter.calls

    def test_plain_prose_passes_through(self):
        prose, calls = self.run_splitter(["Hello", " there", "!"])
        self.assertEqual(prose, "Hello there!")
        self.assertEqual(calls, [])

    def test_a_fence_split_across_chunks_is_never_leaked(self):
        chunks = ["Let me look.\n", "``", "`tool", "_call\n",
                  '{"name": "run", ', '"arguments": {"command": "ls"}}\n',
                  "``", "`"]
        prose, calls = self.run_splitter(chunks)
        self.assertEqual(prose, "Let me look.\n")
        self.assertNotIn("tool_call", prose)
        self.assertNotIn("```", prose)
        self.assertEqual(calls, [("run", {"command": "ls"}, None)])

    def test_a_fence_split_one_character_at_a_time(self):
        text = ('Reading.\n```tool_call\n{"name": "read_file", '
                '"arguments": {"path": "a.txt"}}\n```\nDone.')
        prose, calls = self.run_splitter(list(text))
        self.assertEqual(prose, "Reading.\n\nDone.")
        self.assertEqual(calls, [("read_file", {"path": "a.txt"}, None)])

    def test_two_fences_in_one_stream(self):
        text = ('```tool_call\n{"name": "read_file", "arguments": {"path": "a"}}\n```'
                '```tool_call\n{"name": "run", "arguments": {"command": "ls"}}\n```')
        prose, calls = self.run_splitter([text])
        self.assertEqual(prose, "")
        self.assertEqual(len(calls), 2)

    def test_xml_form_is_split_out_too(self):
        text = ('Looking.\n<tool_calls><invoke name="run">'
                '<parameter name="command">ls</parameter></invoke></tool_calls>')
        prose, calls = self.run_splitter([text])
        self.assertEqual(prose, "Looking.\n")
        self.assertEqual(calls, [("run", {"command": "ls"}, None)])

    def test_a_backtick_that_never_becomes_a_fence_is_emitted(self):
        prose, calls = self.run_splitter(["a `b` c"])
        self.assertEqual(prose, "a `b` c")
        self.assertEqual(calls, [])

    def test_a_truncated_fence_falls_back_to_text(self):
        prose, calls = self.run_splitter(["```tool_call\n{\"name\": \"run\""])
        self.assertEqual(calls, [])
        self.assertIn("tool_call", prose)

    def test_a_truncated_fence_with_complete_json_still_calls(self):
        prose, calls = self.run_splitter(
            ['```tool_call\n{"name": "run", "arguments": {"command": "ls"}}'])
        self.assertEqual(calls, [("run", {"command": "ls"}, None)])
        self.assertEqual(prose, "")

    def test_an_unterminated_fence_does_not_buffer_forever(self):
        splitter = proxy.ToolCallSplitter()
        emitted = splitter.feed("```tool_call\n" + ("x" * (proxy.MAX_FENCE + 10)))
        self.assertGreater(len(emitted), 0)
        self.assertEqual(splitter.calls, [])


# ---------------------------------------------------------------------------
# request translation
# ---------------------------------------------------------------------------


class PayloadTests(unittest.TestCase):
    def test_payload_is_text_only_and_carries_the_protocol(self):
        payload = proxy.build_payload(anthropic_request(), "deepseek/x", 8192)
        self.assertEqual(payload["model"], "deepseek/x")
        self.assertEqual(payload["max_tokens"], 8192)
        # The gateway has no tools field; the contract lives in the system
        # prompt instead.
        self.assertNotIn("tools", payload)
        self.assertNotIn("tool_choice", payload)
        system = payload["messages"][0]
        self.assertEqual(system["role"], "system")
        self.assertIn("You are a test.", system["content"])
        self.assertIn("```tool_call", system["content"])

    def test_every_message_is_a_non_empty_string(self):
        payload = proxy.build_payload(anthropic_request(), "deepseek/x")
        for message in payload["messages"]:
            self.assertIn(message["role"], ("system", "user", "assistant"))
            self.assertIsInstance(message["content"], str)
            self.assertTrue(message["content"].strip())

    def test_tool_use_and_result_are_rendered_as_text(self):
        payload = proxy.build_payload(anthropic_request(), "deepseek/x")
        assistant = [m for m in payload["messages"] if m["role"] == "assistant"][0]
        self.assertIn("Reading it.", assistant["content"])
        self.assertIn("```tool_call", assistant["content"])
        self.assertIn('"path": "a.txt"', assistant["content"])
        user = payload["messages"][-1]
        self.assertEqual(user["role"], "user")
        self.assertIn("```tool_result", user["content"])
        self.assertIn("hello", user["content"])

    def test_a_reasoning_only_turn_is_dropped_not_sent_blank(self):
        body = {
            "model": "deepseek/x",
            "messages": [
                {"role": "user", "content": "hi"},
                {"role": "assistant", "content": [
                    {"type": "thinking", "thinking": "hmm"}]},
                {"role": "user", "content": "again"},
            ],
        }
        payload = proxy.build_payload(body, "deepseek/x")
        for message in payload["messages"]:
            self.assertTrue(message["content"].strip())
        self.assertEqual([m["role"] for m in payload["messages"]],
                         ["user"])

    def test_images_become_a_note_not_a_400(self):
        body = {
            "model": "deepseek/x",
            "messages": [{"role": "user", "content": [
                {"type": "text", "text": "what is this"},
                {"type": "image", "source": {"type": "base64", "data": "AAA"}},
            ]}],
        }
        payload = proxy.build_payload(body, "deepseek/x")
        self.assertIn("image omitted", payload["messages"][0]["content"])

    def test_a_request_with_no_user_turn_gets_one(self):
        body = {"model": "deepseek/x", "system": "be nice", "messages": []}
        payload = proxy.build_payload(body, "deepseek/x")
        self.assertTrue(any(m["role"] == "user" for m in payload["messages"]))

    def test_a_real_cantrust_id_is_preserved(self):
        body = anthropic_request()
        body["model"] = "z-ai/glm-5.3-flash"
        payload = proxy.build_payload(body, "deepseek/x")
        self.assertEqual(payload["model"], "z-ai/glm-5.3-flash")

    def test_max_tokens_is_capped(self):
        body = anthropic_request()
        body["max_tokens"] = 10 ** 9
        payload = proxy.build_payload(body, "deepseek/x", 0)
        self.assertEqual(payload["max_tokens"], proxy.MAX_OUTPUT_HARD_CAP)


class ResponseTests(unittest.TestCase):
    def test_a_fenced_reply_becomes_a_tool_use_block(self):
        data = {
            "choices": [{
                "message": {"content": '```tool_call\n{"name": "run", '
                                       '"arguments": {"command": "ls"}}\n```'},
                "finish_reason": "stop",
            }],
            "usage": {"prompt_tokens": 12, "completion_tokens": 4},
        }
        result = proxy.openai_to_anthropic(data, "deepseek/x")
        self.assertEqual(result["stop_reason"], "tool_use")
        self.assertEqual(result["usage"]["input_tokens"], 12)
        self.assertEqual(result["content"], [{
            "type": "tool_use", "id": result["content"][0]["id"],
            "name": "run", "input": {"command": "ls"},
        }])

    def test_prose_and_a_call_both_survive(self):
        data = {"choices": [{
            "message": {"content": 'Let me look.\n```tool_call\n'
                                   '{"name": "run", "arguments": {"command": "ls"}}\n```'},
            "finish_reason": "stop"}]}
        result = proxy.openai_to_anthropic(data, "deepseek/x")
        self.assertEqual(result["content"][0],
                         {"type": "text", "text": "Let me look."})
        self.assertEqual(result["content"][1]["type"], "tool_use")

    def test_a_stripped_tool_calls_finish_reason_is_not_trusted(self):
        # The real gateway reports finish_reason "tool_calls" with no calls in
        # the message. That must not become an empty tool_use turn.
        data = {"choices": [{"message": {"content": "plain answer"},
                             "finish_reason": "tool_calls"}]}
        result = proxy.openai_to_anthropic(data, "deepseek/x")
        self.assertEqual(result["stop_reason"], "end_turn")
        self.assertEqual(result["content"][0]["type"], "text")

    def test_finish_length_is_max_tokens(self):
        data = {"choices": [{"message": {"content": "cut"},
                             "finish_reason": "length"}]}
        self.assertEqual(
            proxy.openai_to_anthropic(data, "m/x")["stop_reason"], "max_tokens")

    def test_an_empty_reply_still_has_one_block(self):
        data = {"choices": [{"message": {"content": ""}, "finish_reason": "stop"}]}
        result = proxy.openai_to_anthropic(data, "m/x")
        self.assertEqual(result["content"], [{"type": "text", "text": ""}])

    def test_errors_are_actionable(self):
        self.assertIn("cantrustai.xyz/dashboard",
                      proxy.explain_failure(401, '{"error":{"message":"bad"}}'))
        self.assertIn("does not serve that model",
                      proxy.explain_failure(
                          500, '{"error":{"message":"queries[0].model not in '
                               'allowlist: nope/nope"}}'))
        self.assertIn("60 per minute",
                      proxy.explain_failure(429, '{"error":{"message":"rate limit"}}'))
        self.assertIn("does not accept images",
                      proxy.explain_failure(
                          400, '{"error":{"message":"multimodal content is not '
                               'supported"}}'))


# ---------------------------------------------------------------------------
# the proxy over loopback, against a hostile fake gateway
# ---------------------------------------------------------------------------


class FakeUpstream(BaseHTTPRequestHandler):
    """A stand-in for CanTrust that enforces the same text-only rules."""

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
                {"id": "deepseek/deepseek-v4.1-flash", "name": "DeepSeek",
                 "kind": "text", "listed": True, "contextLength": 1048576},
                {"id": "some/image-model", "name": "Image", "kind": "image",
                 "listed": True},
            ]})
            return
        self._json(404, {"error": {"message": "no route"}})

    def do_POST(self):
        length = int(self.headers.get("Content-Length") or 0)
        body = json.loads(self.rfile.read(length) or b"{}")
        self.server.seen_body = body
        self.server.seen_auth = self.headers.get("Authorization")

        if getattr(self.server, "fail", False):
            self._json(401, {"error": {"message": "Invalid or revoked API key",
                                       "type": "invalid_api_key", "code": 401}})
            return

        # Enforce the real gateway's rules, so a proxy that regresses fails
        # here instead of in front of a user.
        for index, message in enumerate(body.get("messages") or []):
            if message.get("role") not in ("system", "user", "assistant"):
                self._json(400, {"error": {
                    "message": "messages[%d].role must be one of system, user, "
                               "assistant (tool calling is not supported)" % index,
                    "type": "invalid_request", "code": 400}})
                return
            content = message.get("content")
            if not isinstance(content, str):
                self._json(400, {"error": {
                    "message": "messages[%d].content must be a string "
                               "(multimodal content is not supported)" % index,
                    "type": "invalid_request", "code": 400}})
                return
            if not content.strip():
                self._json(400, {"error": {
                    "message": "messages[%d].content must not be empty" % index,
                    "type": "invalid_request", "code": 400}})
                return

        if body.get("stream"):
            self.send_response(200)
            self.send_header("Content-Type", "text/event-stream")
            self.send_header("Connection", "close")
            self.end_headers()
            chunks = [
                {"choices": [{"delta": {"content": "Let me read it.\n"},
                              "finish_reason": None}]},
                {"choices": [{"delta": {"content": "``"}, "finish_reason": None}]},
                {"choices": [{"delta": {"content": "`tool_call\n{\"name\": "},
                              "finish_reason": None}]},
                {"choices": [{"delta": {"content": '"read_file", "arguments": '
                                                 '{"path": "a.txt"}}\n``'},
                              "finish_reason": None}]},
                {"choices": [{"delta": {"content": "`"}, "finish_reason": None}]},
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
                "message": {"content": '```tool_call\n{"name": "read_file", '
                                       '"arguments": {"path": "a.txt"}}\n```'},
                "finish_reason": "stop",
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

        cls.tmp = tempfile.mkdtemp(prefix="zim-cantrust-test-")
        cls.port_file = os.path.join(cls.tmp, "port")
        cls.proc = subprocess.Popen([
            sys.executable, PROXY_PATH,
            "--port", "0",
            "--port-file", cls.port_file,
            "--upstream", "http://127.0.0.1:%d/v1"
                         % cls.upstream.server_address[1],
            "--catalog", "http://127.0.0.1:%d/api/models"
                         % cls.upstream.server_address[1],
            "--model", "deepseek/deepseek-v4.1-flash",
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
        self.assertEqual(data["tools"], "emulated")

    def test_non_streaming_turn_returns_a_tool_use_block(self):
        self.upstream.fail = False
        with self.post("/v1/messages", anthropic_request()) as response:
            data = json.loads(response.read())
        self.assertEqual(data["type"], "message")
        self.assertEqual(data["stop_reason"], "tool_use")
        self.assertEqual(data["content"][0]["type"], "tool_use")
        self.assertEqual(data["content"][0]["name"], "read_file")
        self.assertEqual(data["content"][0]["input"], {"path": "a.txt"})
        self.assertEqual(self.upstream.seen_auth, "Bearer sk-test")
        body = self.upstream.seen_body
        self.assertEqual(body["model"], "deepseek/deepseek-v4.1-flash")
        self.assertEqual(body["max_tokens"], 8192)
        self.assertNotIn("tools", body)

    def test_streaming_turn_emits_anthropic_events_without_the_fence(self):
        self.upstream.fail = False
        with self.post("/v1/messages", anthropic_request(stream=True)) as response:
            raw = response.read().decode()
        self.assertIn("event: message_start", raw)
        self.assertIn('"text_delta"', raw)
        self.assertIn('"type": "tool_use"', raw)
        self.assertIn('"partial_json"', raw)
        self.assertIn('"stop_reason": "tool_use"', raw)
        self.assertIn("event: message_stop", raw)
        # The fence must never reach the client as text.
        self.assertNotIn("tool_call", raw)
        self.assertNotIn("```", raw)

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
        self.assertIn("cantrustai.xyz", body["error"]["message"])

    def test_models_route_reshapes_the_catalogue(self):
        with urllib.request.urlopen(urllib.request.Request(
                self.url("/v1/models"),
                headers={"Authorization": "Bearer sk-test"}), timeout=5) as response:
            data = json.loads(response.read())
        ids = [entry["id"] for entry in data["data"]]
        self.assertIn("deepseek/deepseek-v4.1-flash", ids)
        # Image models are not usable by Claude Code and are filtered out.
        self.assertNotIn("some/image-model", ids)

    def test_count_tokens(self):
        with self.post("/v1/messages/count_tokens",
                       anthropic_request()) as response:
            data = json.loads(response.read())
        self.assertGreater(data["input_tokens"], 0)


if __name__ == "__main__":
    unittest.main(verbosity=2)
