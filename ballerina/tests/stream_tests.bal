// Copyright (c) 2026 WSO2 LLC (http://www.wso2.com).
//
// WSO2 LLC. licenses this file to you under the Apache License,
// Version 2.0 (the "License"); you may not use this file except
// in compliance with the License.
// You may obtain a copy of the License at
//
// http://www.apache.org/licenses/LICENSE-2.0
//
// Unless required by applicable law or agreed to in writing,
// software distributed under the License is distributed on an
// "AS IS" BASIS, WITHOUT WARRANTIES OR CONDITIONS OF ANY
// KIND, either express or implied.  See the License for the
// specific language governing permissions and limitations
// under the License.

import ballerina/ai;
import ballerina/ai.observe;
import ballerina/test;

// ── Streaming test suite ────────────────────────────────────────────────────
// Exercises chatAsStream() and generateAsStream() against the mock SSE services in
// stream_test_services.bal, covering all four publisher wire formats this
// module supports: Gemini (native), Anthropic (Messages API events), Mistral
// (OpenAI-compatible chunks via rawPredict), and the shared open-models
// endpoint (OpenAI-compatible chunks, DeepSeek used as the representative
// publisher). Each publisher is checked for: incremental text streaming,
// `role` present on every chunk, finish-reason mapping, tool-call
// id/name/argument-fragment streaming (accumulated by index, matching how a
// real agent loop would consume it), reasoning/thinking streaming where the
// wire format supports it, and the generateAsStream text projection.

const GEMINI_STREAM_TEXT_URL = "http://localhost:8090/llm/vertexai";
const GEMINI_STREAM_TOOL_URL = "http://localhost:8094/llm/vertexai";
const ANTHROPIC_STREAM_TEXT_URL = "http://localhost:8091/llm/vertexai";
const ANTHROPIC_STREAM_TOOL_URL = "http://localhost:8095/llm/vertexai";
const MISTRAL_STREAM_TEXT_URL = "http://localhost:8092/llm/vertexai";
const MISTRAL_STREAM_TOOL_URL = "http://localhost:8105/llm/vertexai";
const OPEN_MODEL_STREAM_TEXT_URL = "http://localhost:8093/llm/vertexai";
const ANTHROPIC_STREAM_REASONING_URL = "http://localhost:8103/llm/vertexai";
const OPEN_MODEL_STREAM_REASONING_URL = "http://localhost:8104/llm/vertexai";

ModelProvider? geminiStreamTextProvider = ();
ModelProvider? geminiStreamToolProvider = ();
ModelProvider? anthropicStreamTextProvider = ();
ModelProvider? anthropicStreamToolProvider = ();
ModelProvider? anthropicStreamReasoningProvider = ();
ModelProvider? mistralStreamTextProvider = ();
ModelProvider? mistralStreamToolProvider = ();
ModelProvider? openModelStreamTextProvider = ();
ModelProvider? openModelStreamReasoningProvider = ();

@test:BeforeSuite
function initStreamProviders() returns error? {
    geminiStreamTextProvider = check new (TEST_AUTH, PROJECT_ID, GEMINI_2_0_FLASH, LOCATION, GEMINI_STREAM_TEXT_URL);
    geminiStreamToolProvider = check new (TEST_AUTH, PROJECT_ID, GEMINI_2_0_FLASH, LOCATION, GEMINI_STREAM_TOOL_URL);
    anthropicStreamTextProvider =
        check new (TEST_AUTH, PROJECT_ID, "anthropic/claude-test-model", LOCATION, ANTHROPIC_STREAM_TEXT_URL);
    anthropicStreamToolProvider =
        check new (TEST_AUTH, PROJECT_ID, "anthropic/claude-test-model", LOCATION, ANTHROPIC_STREAM_TOOL_URL);
    anthropicStreamReasoningProvider =
        check new (TEST_AUTH, PROJECT_ID, "anthropic/claude-test-model", LOCATION, ANTHROPIC_STREAM_REASONING_URL);
    mistralStreamTextProvider =
        check new (TEST_AUTH, PROJECT_ID, "mistralai/mistral-test-model", LOCATION, MISTRAL_STREAM_TEXT_URL);
    mistralStreamToolProvider =
        check new (TEST_AUTH, PROJECT_ID, "mistralai/mistral-test-model", LOCATION, MISTRAL_STREAM_TOOL_URL);
    openModelStreamTextProvider =
        check new (TEST_AUTH, PROJECT_ID, "deepseek-ai/deepseek-test-model", LOCATION, OPEN_MODEL_STREAM_TEXT_URL);
    openModelStreamReasoningProvider = check new (TEST_AUTH, PROJECT_ID, "deepseek-ai/deepseek-test-model", LOCATION,
        OPEN_MODEL_STREAM_REASONING_URL);
}

// ── Shared stream-collection helpers ────────────────────────────────────────

type AccumulatedToolCall record {|
    string id = "";
    string name = "";
    string args = "";
|};

type StreamResult record {|
    string text = "";
    string reasoning = "";
    int chunkCount = 0;
    boolean everyChunkHasAssistantRole = true;
    ai:FinishReason? finishReason = ();
    map<AccumulatedToolCall> toolCalls = {};
|};

final ai:ChatCompletionFunctions WEATHER_TOOL = {
    name: "get_weather",
    description: "Get the current weather for a given city.",
    parameters: {
        "type": "object",
        "properties": {"city": {"type": "string", "description": "The city name, e.g. Colombo"}},
        "required": ["city"]
    }
};

// Drains the stream with explicit `next()` calls rather than a query expression: a
// `check from ... in chunks` pipeline surfaces the *cause* of a stream error instead of
// the error itself, so the `ai:` error type the connector reports would be lost here and
// the failure-path assertions below could not tell one failure from another.
isolated function collectStream(stream<ai:ChatMessageChunk, ai:Error?> chunks) returns StreamResult|ai:Error {
    StreamResult result = {};
    while true {
        record {|ai:ChatMessageChunk value;|}|ai:Error? next = chunks.next();
        if next is () {
            break;
        }
        if next is ai:Error {
            return next;
        }
        ai:ChatMessageChunk chunk = next.value;
        result.chunkCount += 1;
        if chunk.role != ai:ASSISTANT {
            result.everyChunkHasAssistantRole = false;
        }
        string? contentFragment = chunk.content;
        if contentFragment is string {
            result.text += contentFragment;
        }
        string? reasoningFragment = chunk.reasoning;
        if reasoningFragment is string {
            result.reasoning += reasoningFragment;
        }
        ai:FinishReason? reason = chunk.finishReason;
        if reason is ai:FinishReason {
            result.finishReason = reason;
        }
        ai:ToolCallChunk[]? toolCallChunks = chunk.toolCalls;
        if toolCallChunks is ai:ToolCallChunk[] {
            foreach ai:ToolCallChunk tc in toolCallChunks {
                string key = tc.index.toString();
                AccumulatedToolCall acc = result.toolCalls[key] ?: {};
                string? id = tc?.id;
                if id is string {
                    acc.id = id;
                }
                string? name = tc?.name;
                if name is string {
                    acc.name = name;
                }
                string? args = tc?.arguments;
                if args is string {
                    acc.args += args;
                }
                result.toolCalls[key] = acc;
            }
        }
    }
    return result;
}

// Drains the text stream with explicit `next()` calls, for the same reason as
// `collectStream` above: a query expression would replace the reported error with its cause.
isolated function collectText(stream<string, ai:Error?> fragments) returns string|ai:Error {
    string text = "";
    while true {
        record {|string value;|}|ai:Error? next = fragments.next();
        if next is () {
            break;
        }
        if next is ai:Error {
            return next;
        }
        text += next.value;
    }
    return text;
}

// ── Gemini ───────────────────────────────────────────────────────────────────

@test:Config
function testGeminiChatStreamText() returns error? {
    ModelProvider p = <ModelProvider>geminiStreamTextProvider;
    stream<ai:ChatMessageChunk, ai:Error?> chunks = check p->chatAsStream([{role: ai:USER, content: "Say hello"}]);
    StreamResult result = check collectStream(chunks);

    test:assertEquals(result.text, "Hello, world!");
    test:assertEquals(result.finishReason, ai:STOP);
    test:assertTrue(result.everyChunkHasAssistantRole, "role must be ASSISTANT on every chunk");
    test:assertTrue(result.chunkCount >= 3, "expected multiple incremental chunks");
}

@test:Config
function testGeminiChatStreamToolCall() returns error? {
    ModelProvider p = <ModelProvider>geminiStreamToolProvider;
    stream<ai:ChatMessageChunk, ai:Error?> chunks = check p->chatAsStream(
        [{role: ai:USER, content: "What is the weather in Colombo?"}], [WEATHER_TOOL]);
    StreamResult result = check collectStream(chunks);

    test:assertEquals(result.finishReason, ai:TOOL_CALLS);
    test:assertTrue(result.everyChunkHasAssistantRole, "role must be ASSISTANT on every chunk");
    AccumulatedToolCall acc = check getToolCall(result, "0");
    test:assertEquals(acc.name, "get_weather");
    test:assertEquals(check parseArgs(acc.args), {"city": "Colombo"});
}

@test:Config
function testGeminiGenerateStream() returns error? {
    ModelProvider p = <ModelProvider>geminiStreamTextProvider;
    stream<string, ai:Error?> fragments = check p->generateAsStream(`Say hello`);
    test:assertEquals(check collectText(fragments), "Hello, world!");
}

// ── Anthropic ────────────────────────────────────────────────────────────────

@test:Config
function testAnthropicChatStreamText() returns error? {
    ModelProvider p = <ModelProvider>anthropicStreamTextProvider;
    stream<ai:ChatMessageChunk, ai:Error?> chunks = check p->chatAsStream([{role: ai:USER, content: "Say hello"}]);
    StreamResult result = check collectStream(chunks);

    test:assertEquals(result.text, "Hello, world!");
    test:assertEquals(result.finishReason, ai:STOP);
    test:assertTrue(result.everyChunkHasAssistantRole, "role must be ASSISTANT on every chunk");
}

@test:Config
function testAnthropicChatStreamToolCall() returns error? {
    ModelProvider p = <ModelProvider>anthropicStreamToolProvider;
    stream<ai:ChatMessageChunk, ai:Error?> chunks = check p->chatAsStream(
        [{role: ai:USER, content: "What is the weather in Colombo?"}], [WEATHER_TOOL]);
    StreamResult result = check collectStream(chunks);

    test:assertEquals(result.finishReason, ai:TOOL_CALLS);
    test:assertTrue(result.everyChunkHasAssistantRole, "role must be ASSISTANT on every chunk");
    AccumulatedToolCall acc = check getToolCall(result, "0");
    test:assertEquals(acc.id, "toolu_1");
    test:assertEquals(acc.name, "get_weather");
    test:assertEquals(check parseArgs(acc.args), {"city": "Colombo"});
}

@test:Config
function testAnthropicChatStreamReasoning() returns error? {
    ModelProvider p = <ModelProvider>anthropicStreamReasoningProvider;
    stream<ai:ChatMessageChunk, ai:Error?> chunks = check p->chatAsStream([{role: ai:USER, content: "Say hello"}]);
    StreamResult result = check collectStream(chunks);

    test:assertEquals(result.reasoning, "The user wants a greeting.");
    test:assertEquals(result.text, "Hello!");
    test:assertEquals(result.finishReason, ai:STOP);
    test:assertTrue(result.everyChunkHasAssistantRole, "role must be ASSISTANT on every chunk");
}

@test:Config
function testAnthropicGenerateStream() returns error? {
    ModelProvider p = <ModelProvider>anthropicStreamTextProvider;
    stream<string, ai:Error?> fragments = check p->generateAsStream(`Say hello`);
    test:assertEquals(check collectText(fragments), "Hello, world!");
}

// ── Mistral ──────────────────────────────────────────────────────────────────

@test:Config
function testMistralChatStreamText() returns error? {
    ModelProvider p = <ModelProvider>mistralStreamTextProvider;
    stream<ai:ChatMessageChunk, ai:Error?> chunks = check p->chatAsStream([{role: ai:USER, content: "Say hello"}]);
    StreamResult result = check collectStream(chunks);

    test:assertEquals(result.text, "Hello, world!");
    test:assertEquals(result.finishReason, ai:STOP);
    test:assertTrue(result.everyChunkHasAssistantRole, "role must be ASSISTANT on every chunk");
}

@test:Config
function testMistralChatStreamToolCall() returns error? {
    ModelProvider p = <ModelProvider>mistralStreamToolProvider;
    stream<ai:ChatMessageChunk, ai:Error?> chunks = check p->chatAsStream(
        [{role: ai:USER, content: "What is the weather in Colombo?"}], [WEATHER_TOOL]);
    StreamResult result = check collectStream(chunks);

    test:assertEquals(result.finishReason, ai:TOOL_CALLS);
    test:assertTrue(result.everyChunkHasAssistantRole, "role must be ASSISTANT on every chunk");
    AccumulatedToolCall acc = check getToolCall(result, "0");
    test:assertEquals(acc.id, "call_1");
    test:assertEquals(acc.name, "get_weather");
    test:assertEquals(check parseArgs(acc.args), {"city": "Colombo"});
}

@test:Config
function testMistralGenerateStream() returns error? {
    ModelProvider p = <ModelProvider>mistralStreamTextProvider;
    stream<string, ai:Error?> fragments = check p->generateAsStream(`Say hello`);
    test:assertEquals(check collectText(fragments), "Hello, world!");
}

// ── Open-model publishers (Meta/DeepSeek/Qwen/Kimi/MiniMax) ────────────────
// These share both the request path and toAiChunkOpenAiCompat mapping with
// Mistral (see stream_test_services.bal), so only the text and reasoning scenarios
// are covered separately here; tool-call argument streaming through that shared
// mapping is already verified by testMistralChatStreamToolCall above.

@test:Config
function testOpenModelChatStreamText() returns error? {
    ModelProvider p = <ModelProvider>openModelStreamTextProvider;
    stream<ai:ChatMessageChunk, ai:Error?> chunks = check p->chatAsStream([{role: ai:USER, content: "Say hi"}]);
    StreamResult result = check collectStream(chunks);

    test:assertEquals(result.text, "Hi there!");
    test:assertEquals(result.finishReason, ai:STOP);
    test:assertTrue(result.everyChunkHasAssistantRole, "role must be ASSISTANT on every chunk");
}

@test:Config
function testOpenModelChatStreamReasoning() returns error? {
    ModelProvider p = <ModelProvider>openModelStreamReasoningProvider;
    stream<ai:ChatMessageChunk, ai:Error?> chunks = check p->chatAsStream([{role: ai:USER, content: "Say hi"}]);
    StreamResult result = check collectStream(chunks);

    test:assertEquals(result.reasoning, "Thinking it over.");
    test:assertEquals(result.text, "Hi there!");
    test:assertEquals(result.finishReason, ai:STOP);
    test:assertTrue(result.everyChunkHasAssistantRole, "role must be ASSISTANT on every chunk");
}

@test:Config
function testOpenModelGenerateStream() returns error? {
    ModelProvider p = <ModelProvider>openModelStreamTextProvider;
    stream<string, ai:Error?> fragments = check p->generateAsStream(`Say hi`);
    test:assertEquals(check collectText(fragments), "Hi there!");
}

// ── Assertion helpers ────────────────────────────────────────────────────────

isolated function getToolCall(StreamResult result, string index) returns AccumulatedToolCall|error {
    AccumulatedToolCall? acc = result.toolCalls[index];
    if acc is () {
        test:assertFail(string `expected a streamed tool call at index ${index}`);
    }
    return acc;
}

isolated function parseArgs(string args) returns map<json>|error {
    return args.fromJsonStringWithType();
}

// ── Failure paths and edge cases ────────────────────────────────────────────
// The scenarios above all describe a well-behaved endpoint. These cover what the
// happy-path suite cannot see: a rejected request, a generation cut short mid-stream,
// a garbled frame, tool-call indexing across events, and stream closing.

const GEMINI_STREAM_HTTP_ERROR_URL = "http://localhost:8097/llm/vertexai";
const GEMINI_STREAM_MIDSTREAM_ERROR_URL = "http://localhost:8098/llm/vertexai";
const GEMINI_STREAM_MALFORMED_URL = "http://localhost:8106/llm/vertexai";
const GEMINI_STREAM_PARALLEL_TOOL_URL = "http://localhost:8100/llm/vertexai";
const ANTHROPIC_STREAM_ERROR_EVENT_URL = "http://localhost:8101/llm/vertexai";
const OPEN_MODEL_STREAM_USAGE_URL = "http://localhost:8102/llm/vertexai";

// A non-2xx must surface as an error carrying the status and the API's own message.
// The streaming POST binds to `http:Response`, which turns off the client's status-code
// error mapping, so without an explicit check a 429 reads as an empty successful stream.
@test:Config
function testChatStreamSurfacesHttpErrorStatus() returns error? {
    ModelProvider p = check new (TEST_AUTH, PROJECT_ID, GEMINI_2_0_FLASH, LOCATION, GEMINI_STREAM_HTTP_ERROR_URL);
    stream<ai:ChatMessageChunk, ai:Error?>|ai:Error result = p->chatAsStream([{role: ai:USER, content: "Say hello"}]);

    test:assertTrue(result is ai:Error, "a 429 from the model must fail chatAsStream, not open an empty stream");
    if result is ai:Error {
        string message = result.message();
        test:assertTrue(message.includes("429"), "the status code must reach the caller: " + message);
        test:assertTrue(message.includes("Quota exceeded"),
                "the model's own message must reach the caller: " + message);
        test:assertTrue(result is ai:LlmConnectionError, "a rejected streaming request is a connection error");
    }
}

// The same check must guard generateAsStream, which opens the stream through chatAsStream.
@test:Config
function testGenerateStreamSurfacesHttpErrorStatus() returns error? {
    ModelProvider p = check new (TEST_AUTH, PROJECT_ID, GEMINI_2_0_FLASH, LOCATION, GEMINI_STREAM_HTTP_ERROR_URL);
    stream<string, ai:Error?>|ai:Error result = p->generateAsStream(`Say hello`);
    test:assertTrue(result is ai:Error, "a 429 from the model must fail generateAsStream");
}

// An `{"error": ...}` frame arriving mid-generation must fail the stream. Skipping it
// would end iteration normally and hand back "Hello" as if it were the whole answer.
@test:Config
function testGeminiChatStreamFailsOnMidStreamErrorFrame() returns error? {
    ModelProvider p = check new (TEST_AUTH, PROJECT_ID, GEMINI_2_0_FLASH, LOCATION,
        GEMINI_STREAM_MIDSTREAM_ERROR_URL);
    stream<ai:ChatMessageChunk, ai:Error?> chunks = check p->chatAsStream([{role: ai:USER, content: "Say hello"}]);
    StreamResult|ai:Error result = collectStream(chunks);

    test:assertTrue(result is ai:Error, "a mid-stream error frame must not end the stream cleanly");
    if result is ai:Error {
        test:assertTrue(result.message().includes("Resource exhausted mid-generation"),
                "the mid-stream failure detail must reach the caller: " + result.message());
    }
}

// A frame that is not JSON at all is a broken stream, not something to skip past.
@test:Config
function testGeminiChatStreamFailsOnMalformedFrame() returns error? {
    ModelProvider p = check new (TEST_AUTH, PROJECT_ID, GEMINI_2_0_FLASH, LOCATION, GEMINI_STREAM_MALFORMED_URL);
    stream<ai:ChatMessageChunk, ai:Error?> chunks = check p->chatAsStream([{role: ai:USER, content: "Say hello"}]);
    StreamResult|ai:Error result = collectStream(chunks);

    test:assertTrue(result is ai:Error, "a malformed frame must fail the stream");
    if result is ai:Error {
        test:assertTrue(result is ai:LlmInvalidResponseError,
                "a malformed frame is an invalid response: " + result.message());
    }
}

// Anthropic reports mid-stream failures as an `error` event; its `type` is what tells a
// retryable overload apart from a terminal bad request, so both parts must survive.
@test:Config
function testAnthropicChatStreamSurfacesErrorEvent() returns error? {
    ModelProvider p = check new (TEST_AUTH, PROJECT_ID, "anthropic/claude-test-model", LOCATION,
        ANTHROPIC_STREAM_ERROR_EVENT_URL);
    stream<ai:ChatMessageChunk, ai:Error?> chunks = check p->chatAsStream([{role: ai:USER, content: "Say hello"}]);
    StreamResult|ai:Error result = collectStream(chunks);

    test:assertTrue(result is ai:Error, "an Anthropic error event must fail the stream");
    if result is ai:Error {
        string message = result.message();
        test:assertTrue(message.includes("overloaded_error"), "the error type must reach the caller: " + message);
        test:assertTrue(message.includes("Overloaded"), "the error message must reach the caller: " + message);
    }
}

// Two function calls arriving in separate events must get distinct tool-call indices:
// a consumer accumulating by index would otherwise splice their arguments together.
@test:Config
function testGeminiChatStreamIndexesToolCallsAcrossChunks() returns error? {
    ModelProvider p = check new (TEST_AUTH, PROJECT_ID, GEMINI_2_0_FLASH, LOCATION,
        GEMINI_STREAM_PARALLEL_TOOL_URL);
    stream<ai:ChatMessageChunk, ai:Error?> chunks = check p->chatAsStream(
        [{role: ai:USER, content: "Weather in Colombo and Kandy?"}], [WEATHER_TOOL]);
    StreamResult result = check collectStream(chunks);

    test:assertEquals(result.toolCalls.length(), 2, "each function call needs its own index");
    AccumulatedToolCall first = check getToolCall(result, "0");
    AccumulatedToolCall second = check getToolCall(result, "1");
    test:assertEquals(check parseArgs(first.args), {"city": "Colombo"});
    test:assertEquals(check parseArgs(second.args), {"city": "Kandy"});
}

// A usage-only final chunk carries no choices; it must be skipped (not mapped to an empty
// chunk), while the text that arrived before it still comes through untouched.
@test:Config
function testOpenModelChatStreamSkipsUsageOnlyChunk() returns error? {
    ModelProvider p = check new (TEST_AUTH, PROJECT_ID, "deepseek-ai/deepseek-test-model", LOCATION,
        OPEN_MODEL_STREAM_USAGE_URL);
    stream<ai:ChatMessageChunk, ai:Error?> chunks = check p->chatAsStream([{role: ai:USER, content: "Say hi"}]);
    StreamResult result = check collectStream(chunks);

    test:assertEquals(result.text, "Hi there!");
    test:assertEquals(result.finishReason, ai:STOP);
    test:assertTrue(result.everyChunkHasAssistantRole, "role must be ASSISTANT on every chunk");
}

// Closing the chunk stream must close the underlying SSE stream and release its
// connection, and must stay safe to call after the stream has already ended.
@test:Config
function testChatStreamCloseReleasesTheStream() returns error? {
    ModelProvider p = <ModelProvider>geminiStreamTextProvider;
    stream<ai:ChatMessageChunk, ai:Error?> chunks = check p->chatAsStream([{role: ai:USER, content: "Say hello"}]);
    record {|ai:ChatMessageChunk value;|}|ai:Error? first = chunks.next();
    test:assertTrue(first is record {|ai:ChatMessageChunk value;|}, "expected a first chunk");

    check chunks.close();
    check chunks.close();
}

// generateAsStream's text projection wraps the chunk stream, so closing it has to reach
// through to the chat stream underneath rather than stopping at the wrapper.
@test:Config
function testGenerateStreamCloseReleasesTheStream() returns error? {
    ModelProvider p = <ModelProvider>geminiStreamTextProvider;
    stream<string, ai:Error?> fragments = check p->generateAsStream(`Say hello`);
    record {|string value;|}|ai:Error? first = fragments.next();
    test:assertTrue(first is record {|string value;|}, "expected a first text fragment");

    check fragments.close();
}

const GEMINI_STREAM_TRUNCATED_URL = "http://localhost:8107/llm/vertexai";
const ANTHROPIC_STREAM_TRUNCATED_URL = "http://localhost:8108/llm/vertexai";
const MISTRAL_STREAM_TRUNCATED_URL = "http://localhost:8109/llm/vertexai";
const MISTRAL_STREAM_NO_DONE_URL = "http://localhost:8110/llm/vertexai";

// Reads a chunk stream to its end, keeping the text that arrived before an error so the
// tests can show the caller got the partial answer and then the failure.
function readUntilEnd(stream<ai:ChatMessageChunk, ai:Error?> chunks) returns [string, ai:Error?] {
    string text = "";
    while true {
        record {|ai:ChatMessageChunk value;|}|ai:Error? next = chunks.next();
        if next is () || next is ai:Error {
            return [text, next];
        }
        text += next.value.content ?: "";
    }
}

function assertTruncatedStreamFails(string modelType, string url) returns error? {
    ModelProvider p = check new (TEST_AUTH, PROJECT_ID, modelType, LOCATION, url);
    stream<ai:ChatMessageChunk, ai:Error?> chunks = check p->chatAsStream([{role: ai:USER, content: "Say hello"}]);
    var [text, end] = readUntilEnd(chunks);

    test:assertEquals(text, "Hello", "the chunks that arrived before the cut must still reach the caller");
    test:assertTrue(end is ai:LlmConnectionError,
            "a stream that ends before the model's end signal must fail with LlmConnectionError");
    if end is ai:Error {
        test:assertTrue(end.message().includes("ended before the response was complete"), end.message());
    }
    record {|ai:ChatMessageChunk value;|}|ai:Error? afterEnd = chunks.next();
    test:assertTrue(afterEnd is (), "the stream must stay ended after the failure");
}

// A connection that drops mid-answer must not look like a complete, shorter answer.
@test:Config
function testGeminiChatStreamFailsWhenCutOffBeforeFinish() returns error? {
    check assertTruncatedStreamFails(GEMINI_2_0_FLASH, GEMINI_STREAM_TRUNCATED_URL);
}

@test:Config
function testAnthropicChatStreamFailsWhenCutOffBeforeFinish() returns error? {
    check assertTruncatedStreamFails("anthropic/claude-test-model", ANTHROPIC_STREAM_TRUNCATED_URL);
}

@test:Config
function testOpenAiCompatChatStreamFailsWhenCutOffBeforeFinish() returns error? {
    check assertTruncatedStreamFails("mistralai/mistral-test-model", MISTRAL_STREAM_TRUNCATED_URL);
}

// generateAsStream sits on top of chatAsStream, so the cut must surface there too.
@test:Config
function testGenerateStreamFailsWhenCutOffBeforeFinish() returns error? {
    ModelProvider p = check new (TEST_AUTH, PROJECT_ID, GEMINI_2_0_FLASH, LOCATION, GEMINI_STREAM_TRUNCATED_URL);
    stream<string, ai:Error?> fragments = check p->generateAsStream(`Say hello`);
    string text = "";
    ai:Error? end = ();
    while true {
        record {|string value;|}|ai:Error? next = fragments.next();
        if next is () {
            break;
        }
        if next is ai:Error {
            end = next;
            break;
        }
        text += next.value;
    }
    test:assertEquals(text, "Hello");
    test:assertTrue(end is ai:LlmConnectionError, "generateAsStream must fail on a cut-off stream");
}

// The finish reason is the completion signal; a missing `[DONE]` after it is not an error.
@test:Config
function testOpenAiCompatChatStreamCompletesWithoutDoneSentinel() returns error? {
    ModelProvider p = check new (TEST_AUTH, PROJECT_ID, "mistralai/mistral-test-model", LOCATION,
        MISTRAL_STREAM_NO_DONE_URL);
    stream<ai:ChatMessageChunk, ai:Error?> chunks = check p->chatAsStream([{role: ai:USER, content: "Say hello"}]);
    StreamResult result = check collectStream(chunks);

    test:assertEquals(result.text, "Hello, world!");
    test:assertEquals(result.finishReason, ai:STOP);
}

const GEMINI_STREAM_SPLIT_TOOL_URL = "http://localhost:8111/llm/vertexai";

// The finish reason reports a tool call even when it arrives in a later chunk than the call.
@test:Config
function testGeminiChatStreamReportsToolCallsWhenFinishArrivesLater() returns error? {
    ModelProvider p = check new (TEST_AUTH, PROJECT_ID, GEMINI_2_0_FLASH, LOCATION, GEMINI_STREAM_SPLIT_TOOL_URL);
    stream<ai:ChatMessageChunk, ai:Error?> chunks = check p->chatAsStream(
        [{role: ai:USER, content: "Weather in Colombo?"}], [WEATHER_TOOL]);
    StreamResult result = check collectStream(chunks);

    test:assertEquals(result.toolCalls.length(), 1);
    test:assertEquals(result.finishReason, ai:TOOL_CALLS);
}

// Gemini rejects a request unless all results of one function-call turn come in a single
// message with one functionResponse part per call.
@test:Config
function testParallelFunctionResultsShareOneGeminiMessage() returns error? {
    ai:ChatMessage[] messages = [
        {role: ai:USER, content: "Weather in London and Paris?"},
        {role: ai:ASSISTANT, toolCalls: [
            {name: "get_weather", arguments: {"city": "London"}},
            {name: "get_weather", arguments: {"city": "Paris"}}
        ]},
        {role: "function", name: "get_weather", content: "11 degrees"},
        {role: "function", name: "get_weather", content: "19 degrees"},
        {role: ai:ASSISTANT, content: "London is 11, Paris is 19."},
        {role: ai:USER, content: "And Rome?"},
        {role: ai:ASSISTANT, toolCalls: [{name: "get_weather", arguments: {"city": "Rome"}}]},
        {role: "function", name: "get_weather", content: "24 degrees"}
    ];
    var [contents, _] = check convertMessagesToVertexAiContents(messages);

    test:assertEquals(contents.length(), 7, "the two London/Paris results must be merged into one message");
    VertexAiPart[] parallel = contents[2].parts ?: [];
    test:assertEquals(contents[2].role, "user");
    test:assertEquals(parallel.length(), 2);
    test:assertEquals(parallel[0].functionResponse?.response, {"output": "11 degrees"});
    test:assertEquals(parallel[1].functionResponse?.response, {"output": "19 degrees"});
    test:assertEquals((contents[6].parts ?: []).length(), 1, "a later single result stays on its own");
}

const GEMINI_STREAM_SIGNED_TOOL_URL = "http://localhost:8112/llm/vertexai";
const SIGNATURE = "c2lnbmF0dXJlLW9uZQ==";

// Checks the request contents rebuilt from a signed parallel turn: one model message holding
// both calls, the signature on the first call's part only, no markers left in any id, and
// one user message holding both results.
function assertSignedTurnRebuilt(VertexAiContent[] contents) {
    test:assertEquals(contents.length(), 3, "user, one model turn, one results message");
    VertexAiPart[] modelParts = contents[1].parts ?: [];
    test:assertEquals(contents[1].role, "model");
    test:assertEquals(modelParts.length(), 2, "both calls belong to one model turn");
    test:assertEquals(modelParts[0].thoughtSignature, SIGNATURE, "the signature goes back on the first call");
    test:assertEquals(modelParts[1].thoughtSignature, (), "the second call carries no signature");
    test:assertEquals(modelParts[0].functionCall?.id, (), "no marker may leak into the call id");
    test:assertEquals(modelParts[1].functionCall?.id, ());
    VertexAiPart[] resultParts = contents[2].parts ?: [];
    test:assertEquals(contents[2].role, "user");
    test:assertEquals(resultParts.length(), 2);
    test:assertEquals(resultParts[0].functionResponse?.id, ());
}

// chat() carries Gemini 3's thought signature out on the call id and the next request sends
// it back on the same part, even when the agent replays the turn one call per message.
@test:Config
function testGeminiThoughtSignatureRoundTripsThroughChat() returns error? {
    VertexAiResponse response = {
        candidates: [{
            content: {role: "model", parts: [
                {functionCall: {name: "get_weather", args: {"city": "London"}}, thoughtSignature: SIGNATURE},
                {functionCall: {name: "get_weather", args: {"city": "Paris"}}}
            ]},
            finishReason: "STOP"
        }]
    };
    ai:ChatAssistantMessage message = check buildChatAssistantMessage(response);
    ai:FunctionCall[] calls = message.toolCalls ?: [];
    test:assertEquals(calls.length(), 2);
    test:assertTrue((calls[0].id ?: "").includes(SIGNATURE), "the signature must ride on the first call's id");

    // As one assistant message, the way chat() returned it.
    ai:ChatMessage[] asReturned = [
        {role: ai:USER, content: "Weather in London and Paris?"},
        message,
        {role: "function", name: "get_weather", id: calls[0].id, content: "11 degrees"},
        {role: "function", name: "get_weather", id: calls[1].id, content: "19 degrees"}
    ];
    var [contents, _] = check convertMessagesToVertexAiContents(asReturned);
    assertSignedTurnRebuilt(contents);

    // As the agent replays it: one assistant message per call, each followed by its result.
    ai:ChatMessage[] asReplayed = [
        {role: ai:USER, content: "Weather in London and Paris?"},
        {role: ai:ASSISTANT, toolCalls: [calls[0]]},
        {role: "function", name: "get_weather", id: calls[0].id, content: "11 degrees"},
        {role: ai:ASSISTANT, toolCalls: [calls[1]]},
        {role: "function", name: "get_weather", id: calls[1].id, content: "19 degrees"}
    ];
    var [replayed, _] = check convertMessagesToVertexAiContents(asReplayed);
    assertSignedTurnRebuilt(replayed);

    // Traces get the plain call, without the multi-kilobyte signature.
    ai:FunctionCall[] traced = stripThoughtSignatures(message).toolCalls ?: [];
    test:assertEquals(traced[0].id, ());
}

// chatAsStream carries the signature on the streamed tool-call id the same way.
@test:Config
function testGeminiThoughtSignatureRoundTripsThroughStream() returns error? {
    ModelProvider p = check new (TEST_AUTH, PROJECT_ID, GEMINI_2_0_FLASH, LOCATION, GEMINI_STREAM_SIGNED_TOOL_URL);
    stream<ai:ChatMessageChunk, ai:Error?> chunks = check p->chatAsStream(
        [{role: ai:USER, content: "Weather in London and Paris?"}], [WEATHER_TOOL]);
    ai:FunctionCall[] calls = [];
    check from ai:ChatMessageChunk chunk in chunks
        do {
            foreach ai:ToolCallChunk toolCall in chunk.toolCalls ?: [] {
                map<json> arguments = check (toolCall.arguments ?: "{}").fromJsonStringWithType();
                calls.push({name: toolCall.name ?: "", arguments, id: toolCall.id});
            }
        };
    test:assertEquals(calls.length(), 2);

    ai:ChatMessage[] conversation = [
        {role: ai:USER, content: "Weather in London and Paris?"},
        {role: ai:ASSISTANT, toolCalls: calls},
        {role: "function", name: "get_weather", id: calls[0].id, content: "11 degrees"},
        {role: "function", name: "get_weather", id: calls[1].id, content: "19 degrees"}
    ];
    var [contents, _] = check convertMessagesToVertexAiContents(conversation);
    assertSignedTurnRebuilt(contents);
}

const GEMINI_STREAM_MALFORMED_CALL_URL = "http://localhost:8113/llm/vertexai";
const GEMINI_STREAM_MAX_TOKENS_URL = "http://localhost:8114/llm/vertexai";
const GEMINI_STREAM_OTHER_FINISH_URL = "http://localhost:8115/llm/vertexai";
const ANTHROPIC_STREAM_REFUSAL_URL = "http://localhost:8116/llm/vertexai";

// An answer that ends on an unrecognised reason before any output fails, as it does in chat(),
// instead of ending cleanly as an empty answer.
@test:Config
function testGeminiStreamFailsOnUnrecognisedFinishWithoutOutput() returns error? {
    ModelProvider p = check new (TEST_AUTH, PROJECT_ID, GEMINI_2_0_FLASH, LOCATION, GEMINI_STREAM_MALFORMED_CALL_URL);
    stream<ai:ChatMessageChunk, ai:Error?> chunks = check p->chatAsStream(
        [{role: ai:USER, content: "Weather in London?"}], [WEATHER_TOOL]);
    var [text, end] = readUntilEnd(chunks);
    test:assertEquals(text, "");
    test:assertTrue(end is ai:LlmInvalidResponseError, "expected LlmInvalidResponseError");
    if end is ai:Error {
        test:assertTrue(end.message().includes("MALFORMED_FUNCTION_CALL"), end.message());
    }
}

// After output has reached the caller, an unrecognised reason is reported as `other`.
@test:Config
function testGeminiStreamReportsUnrecognisedFinishAsOther() returns error? {
    ModelProvider p = check new (TEST_AUTH, PROJECT_ID, GEMINI_2_0_FLASH, LOCATION, GEMINI_STREAM_OTHER_FINISH_URL);
    stream<ai:ChatMessageChunk, ai:Error?> chunks = check p->chatAsStream([{role: ai:USER, content: "Say hello"}]);
    ai:FinishReason? finishReason = ();
    check from ai:ChatMessageChunk chunk in chunks
        do {
            finishReason = chunk.finishReason ?: finishReason;
        };
    test:assertEquals(finishReason, ai:OTHER);
}

@test:Config
function testAnthropicStreamReportsRefusalAsContentFilter() returns error? {
    ModelProvider p = check new (TEST_AUTH, PROJECT_ID, "anthropic/claude-test-model", LOCATION,
            ANTHROPIC_STREAM_REFUSAL_URL);
    stream<ai:ChatMessageChunk, ai:Error?> chunks = check p->chatAsStream([{role: ai:USER, content: "Say hello"}]);
    ai:FinishReason? finishReason = ();
    check from ai:ChatMessageChunk chunk in chunks
        do {
            finishReason = chunk.finishReason ?: finishReason;
        };
    test:assertEquals(finishReason, ai:CONTENT_FILTER);
}

// generateAsStream has no finish reason to show, so an answer cut at the token limit ends with
// an error after the text that arrived.
@test:Config
function testGenerateAsStreamFailsWhenStoppedAtTokenLimit() returns error? {
    ModelProvider p = check new (TEST_AUTH, PROJECT_ID, GEMINI_2_0_FLASH, LOCATION, GEMINI_STREAM_MAX_TOKENS_URL);
    stream<string, ai:Error?> text = check p->generateAsStream(`Say hello`);
    string received = "";
    ai:Error? end = ();
    while true {
        record {|string value;|}|ai:Error? next = text.next();
        if next is () || next is ai:Error {
            end = next;
            break;
        }
        received += next.value;
    }
    test:assertEquals(received, "Hello");
    test:assertTrue(end is ai:LlmInvalidGenerationError, "expected LlmInvalidGenerationError");
}

// When tracing is on, the stream assembles what the caller received into the span's output.
@test:Config
function testStreamAssemblesOutputMessage() returns error? {
    ModelStream modelStream = new (toSseStream([
            GEMINI_TEXT_CHUNK_1.toJsonString(),
            GEMINI_SIGNED_TOOL_CHUNK_1.toJsonString(),
            GEMINI_SIGNED_TOOL_CHUNK_2.toJsonString()
        ]), observe:createChatSpan("test-model"), true);
    stream<ai:ChatMessageChunk, ai:Error?> chunks = new (new GeminiChunkIterator(modelStream));
    check from ai:ChatMessageChunk _ in chunks
        do {
        };

    ai:ChatAssistantMessage? output = modelStream.outputMessage();
    if output is () {
        test:assertFail("expected an assembled output message");
    }
    test:assertEquals(output.content, "Hello");
    ai:FunctionCall[] calls = output.toolCalls ?: [];
    test:assertEquals(calls.length(), 2);
    test:assertEquals(calls[0].name, "get_weather");
    test:assertEquals(calls[0].arguments, {"city": "London"});
    test:assertEquals(calls[1].arguments, {"city": "Paris"});
    // The span records the calls without their thought signatures.
    ai:FunctionCall[] traced = stripThoughtSignatures(output).toolCalls ?: [];
    test:assertFalse((traced[0].id ?: "").includes(THOUGHT_SIGNATURE_MARKER));
}

// With tracing off, a stream keeps nothing of the answer.
@test:Config
function testStreamKeepsNoOutputWhenNotRecording() returns error? {
    ModelStream modelStream = new (toSseStream([GEMINI_TEXT_CHUNK_1.toJsonString(), GEMINI_TEXT_CHUNK_FINAL.toJsonString()]),
            observe:createChatSpan("test-model"), false);
    stream<ai:ChatMessageChunk, ai:Error?> chunks = new (new GeminiChunkIterator(modelStream));
    check from ai:ChatMessageChunk _ in chunks
        do {
        };
    test:assertEquals(modelStream.outputMessage(), ());
}

// The messages recorded as a span's input carry no thought signatures either.
@test:Config
function testInputMessagesForSpanCarryNoThoughtSignatures() returns error? {
    string packed = "call-1" + THOUGHT_SIGNATURE_MARKER + "c2lnbmF0dXJlLW9uZQ==";
    ai:ChatMessage[] conversation = [
        {role: ai:USER, content: "Weather in London?"},
        {role: ai:ASSISTANT, toolCalls: [{name: "get_weather", arguments: {"city": "London"}, id: packed}]},
        {role: "function", name: "get_weather", id: packed, content: "11 degrees"}
    ];
    json recorded = check convertMessageToJson(conversation);
    string text = recorded.toJsonString();
    test:assertFalse(text.includes("c2lnbmF0dXJlLW9uZQ=="), text);
    test:assertTrue(text.includes("\"call-1\""), text);
}
