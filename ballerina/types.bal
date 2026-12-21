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
import ballerina/http;

# Configurations for controlling the behaviours when communicating with a remote HTTP endpoint.
@display {label: "Connection Configuration"}
public type ConnectionConfig record {|

    # The HTTP version understood by the client
    @display {label: "HTTP Version"}
    http:HttpVersion httpVersion = http:HTTP_2_0;

    # Configurations related to HTTP/1.x protocol
    @display {label: "HTTP1 Settings"}
    http:ClientHttp1Settings http1Settings?;

    # Configurations related to HTTP/2 protocol
    @display {label: "HTTP2 Settings"}
    http:ClientHttp2Settings http2Settings?;

    # The maximum time to wait (in seconds) for a response before closing the connection
    @display {label: "Timeout"}
    decimal timeout = 60;

    # The choice of setting `forwarded`/`x-forwarded` header
    @display {label: "Forwarded"}
    string forwarded = "disable";

    # Configurations associated with request pooling
    @display {label: "Pool Configuration"}
    http:PoolConfiguration poolConfig?;

    # HTTP caching related configurations
    @display {label: "Cache Configuration"}
    http:CacheConfig cache?;

    # Specifies the way of handling compression (`accept-encoding`) header
    @display {label: "Compression"}
    http:Compression compression = http:COMPRESSION_AUTO;

    # Configurations associated with the behaviour of the Circuit Breaker
    @display {label: "Circuit Breaker Configuration"}
    http:CircuitBreakerConfig circuitBreaker?;

    # Configurations associated with retrying
    @display {label: "Retry Configuration"}
    http:RetryConfig retryConfig?;

    # Configurations associated with inbound response size limits
    @display {label: "Response Limit Configuration"}
    http:ResponseLimitConfigs responseLimits?;

    # SSL/TLS-related options
    @display {label: "Secure Socket Configuration"}
    http:ClientSecureSocket secureSocket?;

    # Proxy server related options
    @display {label: "Proxy Configuration"}
    http:ProxyConfig proxy?;

    # Enables the inbound payload validation functionality which provided by the constraint package. Enabled by default
    @display {label: "Payload Validation"}
    boolean validation = true;
|};

# Authentication configuration for Vertex AI.
# - `OAuth2RefreshConfig` — OAuth2 refresh token flow. HTTP client auto-refreshes forever.
# - `ServiceAccountConfig` — Service account JWT Bearer with inline credentials. Tokens
#                            re-signed and exchanged automatically before expiry.
# - `ServiceAccountJsonFilePath` — Path to a Google Cloud service account JSON key file.
#                                Use `ServiceAccountConfig` instead if you need to override scopes.
# - `WorkloadIdentityConfig` — Workload Identity Federation. An identity token from your identity
#                              provider is exchanged for a short-lived access token, so no key is needed.
public type VertexAiAuth OAuth2RefreshConfig|ServiceAccountConfig|ServiceAccountJsonFilePath|WorkloadIdentityConfig;

# Path to a Google Cloud service account JSON key file.
# The connector reads `client_email` and `private_key` from the file and refreshes
# the token automatically. Use `ServiceAccountConfig` if you need to override scopes.
public type ServiceAccountJsonFilePath string;

# Google OAuth2 refresh token credentials. The HTTP client exchanges the refresh
# token for a short-lived access token and renews it transparently before expiry.
# Get credentials via: `gcloud auth application-default login`
# then read `~/.config/gcloud/application_default_credentials.json`.
public type OAuth2RefreshConfig readonly & record {|
    # OAuth2 client ID
    string clientId;
    # OAuth2 client secret
    string clientSecret;
    # Long-lived refresh token (does not expire unless revoked)
    string refreshToken;
    # Token endpoint URL
    string refreshUrl = "https://oauth2.googleapis.com/token";
|};

# Google Cloud Service Account credentials for Vertex AI authentication.
# A new signed JWT is built and exchanged for a fresh access token automatically,
# 5 minutes before the current token expires. Works for long-running services.
public type ServiceAccountConfig readonly & record {|
    # Service account email (`client_email` field in the JSON key file)
    string clientEmail;
    # RSA private key in PEM format (`private_key` field in the JSON key file)
    string privateKey;
    # OAuth2 scopes to request
    string[] scopes = ["https://www.googleapis.com/auth/cloud-platform"];
|};

// Publisher string constants used internally for routing logic.
const string GOOGLE = "google";
const string ANTHROPIC = "anthropic";
const string MISTRAL = "mistralai";
const string META = "meta";
const string DEEPSEEK_AI = "deepseek-ai";
const string QWEN = "qwen";
const string KIMI = "kimi";
const string MINIMAX = "minimax";
const string OPENAI = "openai";

# Embedding model names supported by the Vertex AI embedding provider.
public enum VertexAiEmbeddingModelNames {
    TEXT_EMBEDDING_005 = "text-embedding-005",
    TEXT_MULTILINGUAL_EMBEDDING_002 = "text-multilingual-embedding-002",
    TEXT_EMBEDDING_004 = "text-embedding-004"
}

// ── Internal Vertex AI API types ──────────────────────────────────────────────

# Represents a single part of a Vertex AI content block.
type VertexAiPart record {
    string text?;
    // Marks `text` as a thinking/reasoning fragment rather than answer content,
    // emitted by thinking-capable Gemini models when thinking is enabled.
    boolean thought?;
    VertexAiBlob inlineData?;
    VertexAiFunctionCall functionCall?;
    VertexAiFunctionResponse functionResponse?;
    // Opaque record of the reasoning behind this part. Gemini 3 returns one on the
    // `functionCall` part that opens a model turn and rejects a later request that replays
    // the call without it ("Function call is missing a thought_signature"), so it has to be
    // sent back on the same part.
    string thoughtSignature?;
};

# Represents inline binary data (e.g., an image encoded in base64).
type VertexAiBlob record {
    string mimeType;
    string data; // base64-encoded
};

# Represents a function call returned by the model.
type VertexAiFunctionCall record {
    # Correlation id Gemini may send with a call; the matching response must echo it back
    string id?;
    string name;
    map<json> args?;
};

# Represents a function response provided to the model.
type VertexAiFunctionResponse record {
    # The id of the call this result answers, when Gemini sent one
    string id?;
    string name;
    map<json> response;
};

# Represents a content object containing a role and one or more parts.
# `role` and `parts` are optional because some Vertex AI Gemini responses
# (observed on gemini-2.5-flash-lite's non-streaming generateContent, likely
# for an empty/filtered candidate) omit one or both on the returned candidate
# content; the connector always supplies both when building a request.
type VertexAiContent record {
    string role?;
    VertexAiPart[] parts?;
};

# Represents the systemInstruction field in a Vertex AI request.
# Vertex AI expects role "user" on the systemInstruction object.
type VertexAiSystemInstruction record {
    string role = "user";
    VertexAiPart[] parts;
};

# Represents a single function declaration for tool use.
type VertexAiFunctionDeclaration record {
    string name;
    string description;
    map<json> parameters?;
};

# Represents a tool with one or more function declarations.
type VertexAiTool record {
    VertexAiFunctionDeclaration[] functionDeclarations;
};

# Configures the function calling behaviour.
type VertexAiFunctionCallingConfig record {
    string mode; // AUTO, ANY, NONE
    string[] allowedFunctionNames?;
};

# Top-level tool configuration.
type VertexAiToolConfig record {
    VertexAiFunctionCallingConfig functionCallingConfig;
};

# Vertex AI thinking configuration for Gemini thinking models.
type VertexAiThinkingConfig record {
    # Whether the response should include thought summaries (parts flagged `thought: true`)
    boolean includeThoughts?;
};

# Vertex AI generation configuration parameters.
type VertexAiGenerationConfig record {
    decimal temperature?;
    int maxOutputTokens?;
    string[] stopSequences?;
    VertexAiThinkingConfig thinkingConfig?;
};

# The full Vertex AI generateContent request body.
type VertexAiRequest record {
    VertexAiContent[] contents;
    VertexAiSystemInstruction systemInstruction?;
    VertexAiTool[] tools?;
    VertexAiToolConfig toolConfig?;
    VertexAiGenerationConfig generationConfig?;
};

# A single candidate in the Vertex AI response.
type VertexAiCandidate record {
    VertexAiContent content?;
    string finishReason?;
    int index?;
};

# Token usage metadata returned in the Vertex AI response.
type VertexAiUsageMetadata record {
    int promptTokenCount?;
    int candidatesTokenCount?;
    int totalTokenCount?;
};

# The full Vertex AI generateContent response body.
type VertexAiResponse record {
    VertexAiCandidate[] candidates?;
    VertexAiUsageMetadata usageMetadata?;
    string responseId?;
    string modelVersion?;
};

# Vertex AI :predict response for embedding models.
type VertexAiPredictEmbedResponse record {
    VertexAiPredictEmbedPrediction[] predictions;
};

# A single prediction entry in the :predict embedding response.
type VertexAiPredictEmbedPrediction record {
    VertexAiPredictEmbedding embeddings;
};

# The embedding values returned by Vertex AI.
type VertexAiPredictEmbedding record {
    float[] values;
};

// ── Anthropic on Vertex internal types ────────────────────────────────────────
// Anthropic models on Vertex AI use the rawPredict endpoint with the Anthropic
// Messages API wire format. The version is sent as a request body field instead
// of a header (unlike the direct Anthropic API).

# A single message in the Anthropic Messages API format.
type AnthropicMessage record {
    string role;
    string|AnthropicContentBlock[] content;
};

# A content block in an Anthropic message (text, tool_use, or tool_result).
type AnthropicContentBlock record {
    string 'type;
    string text?;
    string id?;
    string name?;
    json input?;
    string tool_use_id?;
    string content?;
};

# An Anthropic tool definition (uses input_schema instead of parameters).
type AnthropicTool record {
    string name;
    string description;
    map<json> input_schema;
};

# Forces the model to call a specific Anthropic tool.
type AnthropicToolChoice record {
    string 'type;
    string name?;
};

# Token usage information from the Anthropic response.
type AnthropicUsage record {
    int input_tokens?;
    int output_tokens?;
};

# The Anthropic rawPredict response body.
type AnthropicResponse record {
    string id?;
    AnthropicContentBlock[] content;
    string stop_reason?;
    AnthropicUsage usage?;
};

// ── Mistral on Vertex internal types ──────────────────────────────────────────
// Mistral models on Vertex AI use the rawPredict endpoint with an
// OpenAI-compatible wire format. The model name is sent in the request body.

# A single message in the Mistral/OpenAI-compatible format.
# `content` is doubly-optional: nilable (string?) because assistant messages with tool calls
# omit content entirely, and record-optional (?) to allow the field to be absent in the JSON.
type MistralMessage record {
    string role;
    string? content?;
    string? tool_call_id?;
    MistralToolCall[]? tool_calls?;
};

# A tool call entry in a Mistral assistant message.
type MistralToolCall record {
    string id?;
    string 'type?;
    MistralFunction 'function;
};

# The function name and JSON-encoded arguments from a Mistral tool call.
type MistralFunction record {
    string name;
    string arguments;
};

# A Mistral tool definition (OpenAI-compatible function format).
type MistralTool record {
    string 'type = "function";
    MistralFunctionDeclaration 'function;
};

# The function declaration inside a Mistral tool.
type MistralFunctionDeclaration record {
    string name;
    string description;
    map<json> parameters?;
};

# A single candidate choice in the Mistral response.
type MistralChoice record {
    int index?;
    MistralMessage message;
    string? finish_reason?;
};

# Token usage information from the Mistral response.
type MistralUsage record {
    int prompt_tokens?;
    int completion_tokens?;
    int total_tokens?;
};

# The Mistral rawPredict response body.
type MistralResponse record {
    string id?;
    MistralChoice[] choices;
    MistralUsage usage?;
};

// ── Internal result type ───────────────────────────────────────────────────────

# Carries the chat assistant message alongside the token-usage metadata from
# the raw provider response, so that chat() can update the observability span
# after dispatch without requiring each publisher path to hold a span reference.
type ChatResult record {|
    ai:ChatAssistantMessage message;
    string responseId;
    int? inputTokens;
    int? outputTokens;
|};

// ── Anthropic on Vertex streaming event types ─────────────────────────────────
// Anthropic's `:streamRawPredict` endpoint emits its native Messages API SSE
// event stream: message_start, content_block_start, content_block_delta,
// content_block_stop, message_delta, message_stop, ping. Open records tolerate
// the fields that are only present on some event types.

# A single SSE event from the Anthropic Messages API stream, discriminated by `type`.
#
# + type - The event type: `message_start`, `content_block_start`, `content_block_delta`,
#          `content_block_stop`, `message_delta`, `message_stop`, `ping`, or `error`
# + message - The message snapshot; present on `message_start`
# + index - Index of the content block this event applies to
# + content_block - The content block being opened; present on `content_block_start`
# + delta - The incremental content or stop reason; present on the `*_delta` events
# + usage - Output token usage; present on `message_delta`
# + error - The failure detail; present on `error`
type AnthropicStreamEvent record {
    string 'type;
    AnthropicStreamMessage message?;
    int index?;
    AnthropicStreamContentBlock content_block?;
    AnthropicStreamDelta delta?;
    AnthropicUsage usage?;
    AnthropicStreamError 'error?;
};

# The failure carried by an `error` event, which Anthropic emits mid-stream when a
# generation is aborted. `type` distinguishes a retryable `overloaded_error` from a
# terminal `invalid_request_error`, so both fields are surfaced to the caller.
#
# + type - The Anthropic error type, e.g. `overloaded_error` or `invalid_request_error`
# + message - The human-readable failure detail
type AnthropicStreamError record {
    string 'type?;
    string message?;
};

# The message snapshot carried by a `message_start` event.
#
# + id - Unique identifier for the message; stable across all events of one response
# + usage - Prompt token usage, known as soon as the message starts
type AnthropicStreamMessage record {
    string id?;
    AnthropicUsage usage?;
};

# The content block carried by a `content_block_start` event.
#
# + type - The block type, `text` or `tool_use`
# + id - Identifier of the tool call; present on a `tool_use` block
# + name - Name of the function to call; present on a `tool_use` block
type AnthropicStreamContentBlock record {
    string 'type;
    string id?;
    string name?;
};

# The delta carried by `content_block_delta` (text_delta/input_json_delta/thinking_delta) or
# `message_delta` (stop_reason) events.
#
# + type - The delta type: `text_delta`, `input_json_delta`, `thinking_delta`, or `signature_delta`
# + text - The answer text fragment; present on a `text_delta`
# + partial_json - Incremental JSON fragment of the tool arguments; present on an `input_json_delta`
# + thinking - The reasoning text fragment; present on a `thinking_delta`
# + stop_reason - Reason the model stopped generating; present on `message_delta`
type AnthropicStreamDelta record {
    string 'type?;
    string text?;
    string partial_json?;
    string thinking?;
    string stop_reason?;
};

// ── Mistral/OpenAI-compatible streaming chunk types ───────────────────────────
// Shared by Mistral (`:streamRawPredict`) and the open-models endpoint
// (Meta/DeepSeek/Qwen/Kimi/MiniMax/OpenAI), both of which stream OpenAI-style
// `chat.completion.chunk` SSE events.

# A single streamed chunk in the OpenAI-compatible `chat.completion.chunk` shape.
#
# + id - Unique identifier for the completion; stable across all chunks of one response
# + choices - The streamed choices for this chunk; absent or empty on the final usage-only
#             chunk emitted when `stream_options: { include_usage: true }` is set
# + usage - Token usage statistics; present only on the final chunk
type MistralStreamChunk record {
    string id?;
    MistralStreamChoice[] choices?;
    MistralUsage usage?;
};

# A single choice within a streamed OpenAI-compatible chunk.
#
# + index - Index of the choice in the list of choices
# + delta - The incremental message content for this chunk
# + finish_reason - Reason the model stopped generating tokens; absent until the final chunk
type MistralStreamChoice record {
    int index?;
    MistralChunkDelta delta;
    string? finish_reason?;
};

# The incremental message delta for a streamed OpenAI-compatible choice.
#
# + role - Role of the author of this message; only sent on the first delta
# + content - The answer text fragment for this chunk
# + reasoning_content - The reasoning/thinking text fragment for this chunk; emitted by
#                        reasoning-capable open models such as DeepSeek-R1
# + tool_calls - Incremental tool call fragments produced by the model
type MistralChunkDelta record {
    string role?;
    string? content?;
    string? reasoning_content?;
    MistralToolCallChunk[] tool_calls?;
};

# An incremental tool call fragment within a streamed OpenAI-compatible delta.
#
# + index - Index used to accumulate fragments of the same tool call across chunks
# + id - Identifier of the tool call; only sent on the first fragment of the call
# + type - The tool call type; always `"function"` for the endpoints this module targets
# + function - The function name/arguments fragment
type MistralToolCallChunk record {
    int index;
    string id?;
    string 'type?;
    MistralFunctionChunk 'function?;
};

# The function name/arguments fragment of a streamed OpenAI-compatible tool call.
#
# + name - Name of the function to call; only sent on the first fragment of the call
# + arguments - Incremental JSON-string fragment of the function arguments
type MistralFunctionChunk record {
    string name?;
    string arguments?;
};

// ── Wire → normalized mapping ──────────────────────────────────────────────
// Projects each publisher's native streamed chunk/event onto the normalized
// `ai:ChatMessageChunk` that `chatAsStream` must return. Token usage and the raw
// response/message id are reported straight onto the span by each iterator from the
// wire type, since `ai:ChatMessageChunk` carries neither field.

# Maps a Vertex AI Gemini streamed chunk onto the normalized `ai:ChatMessageChunk`.
# Gemini does not fragment function-call arguments across chunks the way OpenAI/Anthropic
# do, so every function-call part carries its complete arguments. Only the first candidate
# is mapped, matching `buildChatAssistantMessage`'s handling of the non-streaming response.
#
# The tool-call index runs across the whole stream rather than restarting per chunk:
# `ai:ToolCallChunk.index` identifies one call for a consumer accumulating fragments, so
# two function calls arriving in separate events must not both be reported as index 0.
#
# + w - The parsed Gemini streaming wire chunk (one SSE event)
# + startToolCallIndex - The tool-call index to assign to the first function call in this chunk
# + return - The normalized chunk (or `()` if this event carries nothing for the caller), and
#            the tool-call index the next chunk should start from
isolated function toAiChunkGemini(VertexAiResponse w, int startToolCallIndex = 0)
        returns [ai:ChatMessageChunk?, int] {
    VertexAiCandidate[]? candidates = w.candidates;
    if candidates is () || candidates.length() == 0 {
        return [(), startToolCallIndex];
    }
    VertexAiCandidate candidate = candidates[0];
    int nextToolCallIndex = startToolCallIndex;
    string contentAccumulator = "";
    string reasoningAccumulator = "";
    ai:ToolCallChunk[] toolCalls = [];
    VertexAiContent? content = candidate.content;
    if content is VertexAiContent {
        foreach VertexAiPart part in content.parts ?: [] {
            string? text = part.text;
            if text is string {
                if part.thought == true {
                    reasoningAccumulator += text;
                } else {
                    contentAccumulator += text;
                }
            }
            VertexAiFunctionCall? fc = part.functionCall;
            if fc is VertexAiFunctionCall {
                ai:ToolCallChunk toolCall = {
                    index: nextToolCallIndex,
                    name: fc.name,
                    arguments: (fc.args ?: {}).toJsonString()
                };
                // The thought signature rides on the id, as in `chat`; every call after the
                // first in the stream continues the same model turn.
                string? id = packToolCallId(fc.id, part.thoughtSignature, nextToolCallIndex > 0);
                if id is string {
                    toolCall.id = id;
                }
                toolCalls.push(toolCall);
                nextToolCallIndex += 1;
            }
        }
    }

    string? contentFragment = contentAccumulator.length() > 0 ? contentAccumulator : ();
    string? reasoningFragment = reasoningAccumulator.length() > 0 ? reasoningAccumulator : ();
    ai:ToolCallChunk[]? toolCallsOut = toolCalls.length() > 0 ? toolCalls : ();
    // Gemini can send a function call in one chunk and the STOP finish reason in a later one,
    // so whether the answer called a tool is judged over the whole stream so far.
    ai:FinishReason? finishReason = mapGeminiFinishReason(candidate.finishReason, nextToolCallIndex > 0);
    if contentFragment is () && reasoningFragment is () && toolCallsOut is () && finishReason is () {
        return [(), nextToolCallIndex];
    }

    ai:ChatMessageChunk chunk = {
        role: ai:ASSISTANT,
        content: contentFragment,
        reasoning: reasoningFragment,
        toolCalls: toolCallsOut,
        finishReason
    };
    string? responseId = w.responseId;
    if responseId is string {
        chunk.id = responseId;
    }
    return [chunk, nextToolCallIndex];
}

# Safely maps a Gemini `finishReason` string onto the `ai:FinishReason` enum.
# Gemini has no explicit "tool calls" finish reason; a plain `STOP` accompanied
# by a function-call part is reported as `ai:TOOL_CALLS` instead.
#
# + finishReason - The finish reason string from the candidate
# + hasToolCalls - Whether this chunk's candidate carried any function-call parts
# + return - The mapped `ai:FinishReason`, or `()` when absent/unrecognized
isolated function mapGeminiFinishReason(string? finishReason, boolean hasToolCalls) returns ai:FinishReason? {
    if finishReason is () {
        return ();
    }
    if finishReason == "STOP" {
        return hasToolCalls ? ai:TOOL_CALLS : ai:STOP;
    }
    if finishReason == "MAX_TOKENS" {
        return ai:LENGTH;
    }
    if finishReason == "SAFETY" || finishReason == "RECITATION" || finishReason == "BLOCKLIST" ||
            finishReason == "PROHIBITED_CONTENT" || finishReason == "SPII" {
        return ai:CONTENT_FILTER;
    }
    // Any other reason (`MALFORMED_FUNCTION_CALL`, `OTHER`, `LANGUAGE`, `IMAGE_SAFETY`, ...) ended
    // the answer for a reason the normalized set doesn't name.
    return ai:OTHER;
}

# Maps a single Anthropic Messages API stream event onto a normalized
# `ai:ChatMessageChunk`. Several event types (block-stop, ping, lifecycle bookkeeping,
# and `message_start` itself) carry no data for the normalized shape and yield `()`; the
# iterator reads `message_start`/`message_delta` directly off the raw event for the
# response id and token usage it reports to the span, since neither field exists on
# `ai:ChatMessageChunk`.
#
# + event - The parsed Anthropic stream event
# + return - The normalized chunk, or `()` if this event maps to no chunk
isolated function toAiChunkAnthropicEvent(AnthropicStreamEvent event) returns ai:ChatMessageChunk? {
    if event.'type == "content_block_start" {
        AnthropicStreamContentBlock? block = event.content_block;
        if block is AnthropicStreamContentBlock && block.'type == "tool_use" {
            ai:ToolCallChunk toolCall = {index: event.index ?: 0};
            string? id = block.id;
            if id is string {
                toolCall.id = id;
            }
            string? name = block.name;
            if name is string {
                toolCall.name = name;
            }
            return {role: ai:ASSISTANT, toolCalls: [toolCall]};
        }
        return ();
    }
    if event.'type == "content_block_delta" {
        AnthropicStreamDelta? delta = event.delta;
        if delta is AnthropicStreamDelta {
            if delta.'type == "text_delta" {
                return {role: ai:ASSISTANT, content: delta.text};
            }
            if delta.'type == "thinking_delta" {
                return {role: ai:ASSISTANT, reasoning: delta.thinking};
            }
            if delta.'type == "input_json_delta" {
                ai:ToolCallChunk toolCall = {index: event.index ?: 0, arguments: delta.partial_json ?: ""};
                return {role: ai:ASSISTANT, toolCalls: [toolCall]};
            }
        }
        return ();
    }
    if event.'type == "message_delta" {
        AnthropicStreamDelta? delta = event.delta;
        ai:FinishReason? finishReason = delta is AnthropicStreamDelta ? mapAnthropicStopReason(delta.stop_reason) : ();
        if finishReason is () {
            return ();
        }
        return {role: ai:ASSISTANT, finishReason};
    }
    // message_start (handled by the iterator for span bookkeeping only), content_block_stop,
    // message_stop, ping, error (surfaced by the iterator, not reached here), and any other
    // lifecycle event carries no data for the caller.
    return ();
}

# Renders an Anthropic `error` stream event as a human-readable detail, keeping the
# `type` alongside the message so a retryable `overloaded_error` stays distinguishable
# from a terminal `invalid_request_error`.
#
# + event - The parsed `error` stream event
# + return - The failure detail to report to the caller
isolated function describeAnthropicStreamError(AnthropicStreamEvent event) returns string {
    AnthropicStreamError? failure = event?.'error;
    if failure is () {
        return "unknown error";
    }
    string? errorType = failure?.'type;
    string? message = failure?.message;
    if errorType is string && message is string {
        return string `${errorType}: ${message}`;
    }
    if message is string {
        return message;
    }
    if errorType is string {
        return errorType;
    }
    return "unknown error";
}

# Safely maps an Anthropic `stop_reason` onto the `ai:FinishReason` enum.
#
# + stopReason - The stop reason string from the `message_delta` event
# + return - The mapped `ai:FinishReason`, or `()` when absent/unrecognized
isolated function mapAnthropicStopReason(string? stopReason) returns ai:FinishReason? {
    if stopReason is () {
        return ();
    }
    if stopReason == "end_turn" || stopReason == "stop_sequence" {
        return ai:STOP;
    }
    if stopReason == "max_tokens" {
        return ai:LENGTH;
    }
    if stopReason == "tool_use" {
        return ai:TOOL_CALLS;
    }
    if stopReason == "refusal" {
        return ai:CONTENT_FILTER;
    }
    // Any other reason (such as `pause_turn`) ended the answer for a reason the normalized set
    // doesn't name.
    return ai:OTHER;
}

# Maps a streamed OpenAI-compatible chunk (Mistral or an open-models publisher, including
# DeepSeek's `reasoning_content`) onto the normalized `ai:ChatMessageChunk`. Only the first
# choice is mapped, since none of the endpoints this module targets are asked for more than
# one. A chunk with no choices (the final usage-only chunk sent when usage reporting is
# opted into) or only the role-only opening delta carries nothing for the caller and maps
# to `()`; the iterator reads `usage` directly off the raw wire chunk for the span, since
# `ai:ChatMessageChunk` carries no usage field.
#
# + w - The parsed OpenAI-compatible streaming wire chunk
# + return - The normalized chunk, or `()` if this chunk carries nothing for the caller
isolated function toAiChunkOpenAiCompat(MistralStreamChunk w) returns ai:ChatMessageChunk? {
    MistralStreamChoice[]? choices = w.choices;
    if choices is () || choices.length() == 0 {
        return ();
    }
    MistralChunkDelta delta = choices[0].delta;
    string? content = delta?.content == "" ? () : delta?.content;
    string? reasoning = delta?.reasoning_content == "" ? () : delta?.reasoning_content;

    ai:ToolCallChunk[]? toolCalls = ();
    MistralToolCallChunk[]? wireToolCalls = delta?.tool_calls;
    if wireToolCalls is MistralToolCallChunk[] && wireToolCalls.length() > 0 {
        ai:ToolCallChunk[] mappedToolCalls = [];
        foreach MistralToolCallChunk t in wireToolCalls {
            ai:ToolCallChunk toolCall = {index: t.index};
            string? id = t?.id;
            if id is string {
                toolCall.id = id;
            }
            MistralFunctionChunk? fn = t?.'function;
            if fn is MistralFunctionChunk {
                string? name = fn?.name;
                if name is string {
                    toolCall.name = name;
                }
                string? args = fn?.arguments;
                if args is string {
                    toolCall.arguments = args;
                }
            }
            mappedToolCalls.push(toolCall);
        }
        toolCalls = mappedToolCalls;
    }

    ai:FinishReason? finishReason = mapOpenAiCompatFinishReason(choices[0]?.finish_reason);
    if content is () && reasoning is () && toolCalls is () && finishReason is () {
        return ();
    }

    ai:ChatMessageChunk chunk = {role: ai:ASSISTANT, content, reasoning, toolCalls, finishReason};
    string? id = w.id;
    if id is string {
        chunk.id = id;
    }
    return chunk;
}

# Safely maps an OpenAI-compatible `finish_reason` onto the `ai:FinishReason` enum.
#
# + finishReason - The finish reason string from the wire chunk
# + return - The mapped `ai:FinishReason`, or `()` when absent/unrecognized
isolated function mapOpenAiCompatFinishReason(string? finishReason) returns ai:FinishReason? {
    if finishReason is () {
        return ();
    }
    if finishReason == "stop" {
        return ai:STOP;
    }
    if finishReason == "length" {
        return ai:LENGTH;
    }
    if finishReason == "tool_calls" {
        return ai:TOOL_CALLS;
    }
    if finishReason == "content_filter" {
        return ai:CONTENT_FILTER;
    }
    return ai:OTHER;
}
