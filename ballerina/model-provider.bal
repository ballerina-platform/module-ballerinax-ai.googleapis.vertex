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
import ballerina/http;
import ballerina/log;
import ballerina/jballerina.java;

const DEFAULT_MAX_TOKEN_COUNT = 4096;

# ModelProvider is a client class that provides an interface for interacting with
# models hosted on Google Vertex AI, including Google Gemini models and partner
# models (Anthropic Claude, Mistral) available through Vertex AI Model Garden.
#
# The `model` parameter uses `"publisher/model-name"` format, which determines both
# the endpoint path and the wire format used for requests:
# - `"google/gemini-2.0-flash"` — Vertex AI `generateContent` API
# - `"anthropic/claude-sonnet-4-6"` — Anthropic Messages API via `rawPredict`
# - `"mistralai/mistral-medium-3"` — OpenAI-compatible format via `rawPredict`
# - `"meta/llama-4-maverick-17b-128e-instruct-maas"` — OpenAI-compatible open-models endpoint
# - `"deepseek-ai/deepseek-v3-0324"` — OpenAI-compatible open-models endpoint
# - `"qwen/qwen3-235b-a22b"` — OpenAI-compatible open-models endpoint
# - `"kimi/kimi-k2"` — OpenAI-compatible open-models endpoint
# - `"minimax/minimax-m2"` — OpenAI-compatible open-models endpoint
@display {label: "Google Vertex Model Provider"}
public isolated distinct client class ModelProvider {
    *ai:ModelProvider;
    private final http:Client vertexAiClient;
    private final AuthProvider authProvider;
    private final string modelType;
    private final string projectId;
    private final string location;
    private final string publisher;
    private final int maxTokens;
    private final decimal? temperature;

    # Initializes the Vertex AI model provider with the given configuration.
    #
    # + auth - Authentication config: `OAuth2RefreshConfig` for OAuth2 refresh token flow,
    #          `ServiceAccountConfig` or `ServiceAccountJsonFilePath` for automatic token refresh via a
    #          service account key, or `WorkloadIdentityConfig` for Workload Identity Federation
    # + projectId - The Google Cloud project ID
    # + location - The Google Cloud region (e.g., `"global","us-central1"`)
    # + model - The model in `"publisher/model-name"` format, e.g.:
    #           `"google/gemini-2.0-flash"`.
    # + serviceUrl - The base URL of the Vertex AI API endpoint. Defaults to the
    #                regional URL `https://{location}-aiplatform.googleapis.com`
    # + maxTokens - The upper limit for the number of tokens in the model's response
    # + temperature - Controls randomness in the model's output. Pass `()` to omit
    #                 the field entirely (required for models that do not accept it)
    # + connectionConfig - Additional HTTP connection configuration
    # + return - `()` on successful initialization; otherwise, returns an `ai:Error`
    public isolated function init(
            @display {label: "Auth"} VertexAiAuth auth,
            @display {label: "Project ID"} string projectId,
            @display {label: "Model"} string model,
            @display {label: "Location"} string location = "global",
            @display {label: "Service URL"} string serviceUrl = "",
            @display {label: "Maximum Tokens"} int maxTokens = DEFAULT_MAX_TOKEN_COUNT,
            @display {label: "Temperature"} decimal? temperature = (),
            @display {label: "Connection Configuration"} *ConnectionConfig connectionConfig)
            returns ai:Error? {

        // Parse "publisher/model-name" — bare model name defaults to google
        int? slashIdx = model.indexOf("/");
        string publisher;
        string modelType;
        if slashIdx is () {
            publisher = GOOGLE;
            modelType = model;
        } else {
            publisher = model.substring(0, slashIdx);
            modelType = model.substring(slashIdx + 1);
        }

        if modelType.length() == 0 {
            return error ai:Error("Model name must not be empty in 'publisher/model-name' format");
        }

        if publisher != GOOGLE && publisher != ANTHROPIC && publisher != MISTRAL
                && !isOpenModelPublisher(publisher) {
            return error ai:Error(string `Unsupported publisher '${publisher}'. ` +
                "Supported values: google, anthropic, mistralai, meta, deepseek-ai, qwen, kimi, minimax, openai");
        }

        string resolvedServiceUrl = serviceUrl == "" ?
            (location == "global"
                ? "https://aiplatform.googleapis.com"
                : string `https://${location}-aiplatform.googleapis.com`)
            : serviceUrl;

        http:ClientConfiguration clientConfig = {
            httpVersion: connectionConfig.httpVersion,
            http1Settings: connectionConfig.http1Settings ?: {},
            http2Settings: connectionConfig.http2Settings ?: {},
            timeout: connectionConfig.timeout,
            forwarded: connectionConfig.forwarded,
            poolConfig: connectionConfig.poolConfig,
            cache: connectionConfig.cache ?: {},
            compression: connectionConfig.compression,
            circuitBreaker: connectionConfig.circuitBreaker,
            retryConfig: connectionConfig.retryConfig,
            responseLimits: connectionConfig.responseLimits ?: {},
            secureSocket: connectionConfig.secureSocket,
            proxy: connectionConfig.proxy,
            validation: connectionConfig.validation
        };

        // Created before the OAuth2 refresh configuration is added, so the Workload Identity Federation
        // token clients do not use it.
        self.authProvider = check createAuthProvider(auth, clientConfig);
        if auth is OAuth2RefreshConfig {
            clientConfig.auth = {
                refreshUrl: auth.refreshUrl,
                refreshToken: auth.refreshToken,
                clientId: auth.clientId,
                clientSecret: auth.clientSecret
            };
        }

        http:Client|error httpClient = new http:Client(resolvedServiceUrl, clientConfig);
        if httpClient is error {
            return error ai:Error("Failed to initialize Vertex AI Model", httpClient);
        }

        self.vertexAiClient = httpClient;
        self.modelType = modelType;
        self.projectId = projectId;
        self.location = location;
        self.publisher = publisher;
        self.maxTokens = maxTokens;
        self.temperature = temperature;
    }

    # Sends a chat request to the model. The request is routed to the correct
    # publisher-specific endpoint and serialised using the appropriate wire format.
    #
    # + messages - List of chat messages or a single user message
    # + tools - Tool definitions to be used for tool calling
    # + stop - Stop sequence to stop the completion
    # + return - The assistant's response, or an error if the request fails
    isolated remote function chat(ai:ChatMessage[]|ai:ChatUserMessage messages,
            ai:ChatCompletionFunctions[] tools = [], string? stop = ())
            returns ai:ChatAssistantMessage|ai:Error {
        observe:ChatSpan span = observe:createChatSpan(self.modelType);
        span.addProvider(self.publisher);
        decimal? temp = self.temperature;
        if temp is decimal {
            span.addTemperature(temp);
        }

        json|ai:Error inputMessage = convertMessageToJson(messages);
        if inputMessage is json {
            span.addInputMessages(inputMessage);
        }
        if stop is string {
            span.addStopSequence(stop);
        }
        if tools.length() > 0 {
            span.addTools(tools);
        }

        map<string> & readonly|ai:Error authHeaders = self.authProvider.getHeaders();
        if authHeaders is ai:Error {
            span.close(authHeaders);
            return authHeaders;
        }
        map<string> headers = buildRequestHeaders(authHeaders);

        ChatResult|ai:Error result;
        if self.publisher == ANTHROPIC {
            string path = buildGenerateContentPath(self.projectId, self.location,
                self.modelType, self.publisher);
            result = self.executeAnthropicChat(messages, tools, stop, path, headers);
        } else if self.publisher == MISTRAL {
            string path = buildGenerateContentPath(self.projectId, self.location,
                self.modelType, self.publisher);
            result = self.executeMistralChat(messages, tools, stop, path, headers);
        } else if isOpenModelPublisher(self.publisher) {
            string path = buildOpenModelsPath(self.projectId, self.location);
            result = self.executeMistralChat(messages, tools, stop, path, headers);
        } else {
            string path = buildGenerateContentPath(self.projectId, self.location,
                self.modelType, self.publisher);
            result = self.executeGeminiChat(messages, tools, stop, path, headers);
        }

        if result is ai:Error {
            span.close(result);
            return result;
        }

        span.addResponseId(result.responseId);
        span.addInputTokenCount(result.inputTokens ?: 0);
        span.addOutputTokenCount(result.outputTokens ?: 0);
        span.addOutputMessages(stripThoughtSignatures(result.message));
        span.addOutputType(observe:TEXT);
        span.close();
        return result.message;
    }

    # Sends a prompt to the model and generates a value of the type specified by
    # the `td` type descriptor. Supports all publishers (Gemini, Anthropic, Mistral).
    #
    # + prompt - The prompt to use
    # + td - Type descriptor specifying the expected return type format
    # + return - Generates a value that belongs to the type, or an error if generation fails
    isolated remote function generate(ai:Prompt prompt,
            @display {label: "Expected type"} typedesc<anydata> td = <>) returns td|ai:Error = @java:Method {
        'class: "io.ballerina.lib.ai.googleapis.vertex.Generator"
    } external;

    # Sends a streaming chat request to the model. The request is routed to the correct
    # publisher-specific streaming endpoint and wire format.
    #
    # + messages - List of chat messages or a single user message
    # + tools - Tool definitions to be used for tool calling
    # + stop - Stop sequence to stop the completion
    # + return - A stream of chat message chunks, or an error if the request fails
    isolated remote function chatAsStream(ai:ChatMessage[]|ai:ChatUserMessage messages,
            ai:ChatCompletionFunctions[] tools = [], string? stop = ())
            returns stream<ai:ChatMessageChunk, ai:Error?>|ai:Error {
        observe:ChatSpan span = observe:createChatSpan(self.modelType);
        span.addProvider(self.publisher);
        decimal? temp = self.temperature;
        if temp is decimal {
            span.addTemperature(temp);
        }
        json|ai:Error inputMessage = convertMessageToJson(messages);
        if inputMessage is json {
            span.addInputMessages(inputMessage);
        }
        if stop is string {
            span.addStopSequence(stop);
        }
        if tools.length() > 0 {
            span.addTools(tools);
        }

        map<string> & readonly|ai:Error authHeaders = self.authProvider.getHeaders();
        if authHeaders is ai:Error {
            span.close(authHeaders);
            return authHeaders;
        }
        map<string> headers = buildRequestHeaders(authHeaders);

        stream<ai:ChatMessageChunk, ai:Error?>|ai:Error result;
        if self.publisher == ANTHROPIC {
            string path = buildStreamPath(self.projectId, self.location, self.modelType, self.publisher);
            result = self.chatStreamAnthropic(messages, tools, stop, path, headers, span);
        } else if self.publisher == MISTRAL {
            string path = buildStreamPath(self.projectId, self.location, self.modelType, self.publisher);
            result = self.chatStreamOpenAiCompat(messages, tools, stop, path, headers, span);
        } else if isOpenModelPublisher(self.publisher) {
            string path = buildOpenModelsPath(self.projectId, self.location);
            result = self.chatStreamOpenAiCompat(messages, tools, stop, path, headers, span);
        } else {
            string path = buildStreamPath(self.projectId, self.location, self.modelType, self.publisher) + "?alt=sse";
            result = self.chatStreamGemini(messages, tools, stop, path, headers, span);
        }

        if result is ai:Error {
            span.close(result);
        }
        return result;
    }

    # Sends a streaming prompt to the model and streams back the generated answer as text
    # fragments. Streaming produces text only: structured types have no valid intermediate
    # state, so use `generate` for structured output.
    #
    # + prompt - The prompt to use in the request
    # + return - A stream of text fragments, or an error if the request fails
    isolated remote function generateAsStream(ai:Prompt prompt) returns stream<string, ai:Error?>|ai:Error {
        stream<ai:ChatMessageChunk, ai:Error?>|ai:Error chunks = self->chatAsStream({role: ai:USER, content: prompt});
        if chunks is ai:Error {
            return chunks;
        }
        return new stream<string, ai:Error?>(new ChunkTextIterator(chunks));
    }

    // ── Private publisher-specific chat implementations ───────────────────────

    private isolated function executeGeminiChat(ai:ChatMessage[]|ai:ChatUserMessage messages,
            ai:ChatCompletionFunctions[] tools, string? stop,
            string path, map<string> headers) returns ChatResult|ai:Error {
        var [contents, systemInstruction] = check convertMessagesToVertexAiContents(messages);

        VertexAiGenerationConfig generationConfig = {maxOutputTokens: self.maxTokens};
        decimal? temp = self.temperature;
        if temp is decimal {
            generationConfig.temperature = temp;
        }
        if stop is string {
            generationConfig.stopSequences = [stop];
        }

        map<json> requestPayload = {
            "contents": contents.toJson(),
            "generationConfig": generationConfig.toJson()
        };
        if systemInstruction is VertexAiSystemInstruction {
            requestPayload["systemInstruction"] = systemInstruction.toJson();
        }
        if tools.length() > 0 {
            requestPayload["tools"] = mapToVertexAiTools(tools).toJson();
        }

        VertexAiResponse|error response = self.vertexAiClient->post(path, requestPayload, headers);
        if response is error {
            return buildHttpError(response);
        }

        ai:ChatAssistantMessage|ai:Error assistantMessage = buildChatAssistantMessage(response);
        if assistantMessage is ai:Error {
            return assistantMessage;
        }
        return {
            message: assistantMessage,
            responseId: response.responseId ?: "",
            inputTokens: response.usageMetadata?.promptTokenCount,
            outputTokens: response.usageMetadata?.candidatesTokenCount
        };
    }

    private isolated function executeAnthropicChat(ai:ChatMessage[]|ai:ChatUserMessage messages,
            ai:ChatCompletionFunctions[] tools, string? stop,
            string path, map<string> headers) returns ChatResult|ai:Error {
        var [anthropicMessages, systemPrompt] = check convertMessagesToAnthropicMessages(messages);

        AnthropicTool[] anthropicTools = mapToAnthropicTools(tools);
        map<json> requestPayload = buildAnthropicPayload(
            anthropicMessages, systemPrompt, anthropicTools, (),
            self.maxTokens, self.temperature, stop);

        AnthropicResponse|error response =
            self.vertexAiClient->post(path, requestPayload, headers);
        if response is error {
            return buildHttpError(response);
        }

        ai:ChatAssistantMessage|ai:Error assistantMessage =
            buildChatAssistantMessageFromAnthropicResponse(response);
        if assistantMessage is ai:Error {
            return assistantMessage;
        }
        return {
            message: assistantMessage,
            responseId: response.id ?: "",
            inputTokens: response.usage?.input_tokens,
            outputTokens: response.usage?.output_tokens
        };
    }

    private isolated function executeMistralChat(ai:ChatMessage[]|ai:ChatUserMessage messages,
            ai:ChatCompletionFunctions[] tools, string? stop,
            string path, map<string> headers) returns ChatResult|ai:Error {
        MistralMessage[]|ai:Error mistralMessages = convertMessagesToMistralMessages(messages);
        if mistralMessages is ai:Error {
            return mistralMessages;
        }

        MistralTool[] mistralTools = mapToMistralTools(tools);
        string modelId = string `${self.publisher}/${self.modelType}`;
        map<json> requestPayload = buildMistralPayload(
            modelId, mistralMessages, mistralTools, (),
            self.maxTokens, self.temperature, stop);

        MistralResponse|error response =
            self.vertexAiClient->post(path, requestPayload, headers);
        if response is error {
            return buildHttpError(response);
        }

        ai:ChatAssistantMessage|ai:Error assistantMessage =
            buildChatAssistantMessageFromMistralResponse(response);
        if assistantMessage is ai:Error {
            return assistantMessage;
        }
        return {
            message: assistantMessage,
            responseId: response.id ?: "",
            inputTokens: response.usage?.prompt_tokens,
            outputTokens: response.usage?.completion_tokens
        };
    }

    // ── Private publisher-specific streaming implementations ──────────────────

    private isolated function chatStreamGemini(ai:ChatMessage[]|ai:ChatUserMessage messages,
            ai:ChatCompletionFunctions[] tools, string? stop, string path, map<string> headers,
            observe:ChatSpan span) returns stream<ai:ChatMessageChunk, ai:Error?>|ai:Error {
        var [contents, systemInstruction] = check convertMessagesToVertexAiContents(messages);

        VertexAiGenerationConfig generationConfig = {maxOutputTokens: self.maxTokens};
        decimal? temp = self.temperature;
        if temp is decimal {
            generationConfig.temperature = temp;
        }
        if stop is string {
            generationConfig.stopSequences = [stop];
        }
        // Ask thinking models to return thought summaries so they stream as `reasoning`
        if supportsGeminiThinking(self.modelType) {
            generationConfig.thinkingConfig = {includeThoughts: true};
        }

        map<json> requestPayload = {
            "contents": contents.toJson(),
            "generationConfig": generationConfig.toJson()
        };
        if systemInstruction is VertexAiSystemInstruction {
            requestPayload["systemInstruction"] = systemInstruction.toJson();
        }
        if tools.length() > 0 {
            requestPayload["tools"] = mapToVertexAiTools(tools).toJson();
        }

        stream<http:SseEvent, error?>|ai:Error sseStream =
            openSseStream(self.vertexAiClient, path, requestPayload, headers);
        if sseStream is ai:Error {
            return sseStream;
        }
        stream<ai:ChatMessageChunk, ai:Error?> chunkStream = new (new GeminiChunkIterator(sseStream, span));
        return chunkStream;
    }

    private isolated function chatStreamAnthropic(ai:ChatMessage[]|ai:ChatUserMessage messages,
            ai:ChatCompletionFunctions[] tools, string? stop, string path, map<string> headers,
            observe:ChatSpan span) returns stream<ai:ChatMessageChunk, ai:Error?>|ai:Error {
        var [anthropicMessages, systemPrompt] = check convertMessagesToAnthropicMessages(messages);

        AnthropicTool[] anthropicTools = mapToAnthropicTools(tools);
        map<json> requestPayload = buildAnthropicPayload(
            anthropicMessages, systemPrompt, anthropicTools, (),
            self.maxTokens, self.temperature, stop);
        requestPayload["stream"] = true;

        stream<http:SseEvent, error?>|ai:Error sseStream =
            openSseStream(self.vertexAiClient, path, requestPayload, headers);
        if sseStream is ai:Error {
            return sseStream;
        }
        stream<ai:ChatMessageChunk, ai:Error?> chunkStream = new (new AnthropicChunkIterator(sseStream, span));
        return chunkStream;
    }

    private isolated function chatStreamOpenAiCompat(ai:ChatMessage[]|ai:ChatUserMessage messages,
            ai:ChatCompletionFunctions[] tools, string? stop, string path, map<string> headers,
            observe:ChatSpan span) returns stream<ai:ChatMessageChunk, ai:Error?>|ai:Error {
        MistralMessage[]|ai:Error mistralMessages = convertMessagesToMistralMessages(messages);
        if mistralMessages is ai:Error {
            return mistralMessages;
        }

        MistralTool[] mistralTools = mapToMistralTools(tools);
        string modelId = string `${self.publisher}/${self.modelType}`;
        map<json> requestPayload = buildMistralPayload(
            modelId, mistralMessages, mistralTools, (),
            self.maxTokens, self.temperature, stop);
        requestPayload["stream"] = true;
        // Both the open-models `openapi/chat/completions` endpoint and Mistral's
        // `:streamRawPredict` follow the OpenAI streaming spec, which omits `usage`
        // from a streamed response unless usage reporting is explicitly requested.
        requestPayload["stream_options"] = {"include_usage": true};

        stream<http:SseEvent, error?>|ai:Error sseStream =
            openSseStream(self.vertexAiClient, path, requestPayload, headers);
        if sseStream is ai:Error {
            return sseStream;
        }
        stream<ai:ChatMessageChunk, ai:Error?> chunkStream = new (new OpenAiCompatChunkIterator(sseStream, span));
        return chunkStream;
    }
}

# Iterator that converts Vertex AI Gemini's Server-Sent Event stream into a stream of
# normalized `ai:ChatMessageChunk` values. Each `data:` line is parsed as a partial
# `VertexAiResponse` and mapped via `toAiChunkGemini`, which returns `()` for an event
# that carries nothing for the caller (e.g. a candidate with no text, tool call, or finish
# reason); blank lines are skipped and the chat span is closed once the stream is done.
# Gemini has no `[DONE]` sentinel - the stream simply closes when generation finishes. The
# chunk carrying a `finishReason` marks the answer complete; if the stream closes before
# one arrives, the connection dropped mid-answer and it ends with an `ai:LlmConnectionError`.
#
# A frame that cannot be parsed is reported as an error rather than skipped: Vertex emits
# `{"error": {...}}` mid-stream when a generation is cut short, and skipping it would end
# the stream silently, handing the caller a truncated answer that looks complete. That
# frame also parses cleanly into the open `VertexAiResponse` record, so it is detected
# explicitly before the chunk is bound.
#
# The running tool-call index is held here rather than in the mapping function: the
# `ai:ToolCallChunk.index` contract identifies a call across the whole stream, so a
# per-chunk counter would give two function calls arriving in separate events the same
# index and a consumer accumulating by index would concatenate their arguments.
class GeminiChunkIterator {
    private stream<http:SseEvent, error?> sseStream;
    private observe:ChatSpan span;
    private boolean done = false;
    private boolean completed = false;
    private int nextToolCallIndex = 0;

    isolated function init(stream<http:SseEvent, error?> sseStream, observe:ChatSpan span) {
        self.sseStream = sseStream;
        self.span = span;
    }

    public isolated function next() returns record {|ai:ChatMessageChunk value;|}|ai:Error? {
        if self.isDone() {
            return ();
        }
        while true {
            record {|http:SseEvent value;|}|error? event = self.sseStream.next();
            if event is () {
                return self.endOfTransport();
            }
            if event is error {
                return self.readFailure(event);
            }
            string? data = event.value.data;
            if data is () {
                continue;
            }
            string trimmedData = data.trim();
            if trimmedData == "" {
                continue;
            }
            json|error payload = trimmedData.fromJsonString();
            if payload is error {
                return self.failStream(error ai:LlmInvalidResponseError(
                        "Invalid or malformed chunk received from the model", payload));
            }
            string? errorMessage = extractStreamErrorFrame(payload);
            if errorMessage is string {
                return self.failStream(
                        error ai:LlmError(string `Error received mid-stream from the model: ${errorMessage}`));
            }
            VertexAiResponse|error wireChunk = payload.cloneWithType();
            if wireChunk is error {
                return self.failStream(error ai:LlmInvalidResponseError(
                        "Unexpected chunk shape received from the model", wireChunk));
            }
            self.recordUsage(wireChunk);
            if hasGeminiFinishReason(wireChunk) {
                self.markCompleted();
            }
            var [chunk, nextIndex] = toAiChunkGemini(wireChunk, self.getNextToolCallIndex());
            self.setNextToolCallIndex(nextIndex);
            if chunk is () {
                continue;
            }
            self.recordChunk(chunk);
            return {value: chunk};
        }
    }

    public isolated function close() returns ai:Error? {
        if !self.markDone() {
            self.span.close();
        }
        error? result = self.sseStream.close();
        if result is error {
            return error ai:LlmConnectionError("Error while closing the model stream", result);
        }
        return ();
    }

    private isolated function recordChunk(ai:ChatMessageChunk chunk) {
        recordChunkOnSpan(self.span, chunk);
    }

    // Vertex reports token usage on the raw wire chunk, not on `ai:ChatMessageChunk`, so it
    // is pushed onto the span directly from `w` rather than through the mapped chunk.
    private isolated function recordUsage(VertexAiResponse w) {
        VertexAiUsageMetadata? usage = w.usageMetadata;
        if usage is VertexAiUsageMetadata {
            int? promptTokens = usage.promptTokenCount;
            if promptTokens is int {
                self.span.addInputTokenCount(promptTokens);
            }
            int? completionTokens = usage.candidatesTokenCount;
            if completionTokens is int {
                self.span.addOutputTokenCount(completionTokens);
            }
        }
    }

    // The transport ended. That is a clean finish only once the model has signalled the end of
    // its answer; otherwise the connection dropped mid-answer and what arrived is truncated.
    private isolated function endOfTransport() returns ai:Error? {
        if self.isCompleted() {
            return self.finish();
        }
        return self.failStream(error ai:LlmConnectionError("Model stream ended before the response was complete"));
    }

    // A read failure after the model signalled completion loses nothing the caller needs, so it
    // is logged and the stream ends normally; before that point it fails the stream.
    private isolated function readFailure(error cause) returns ai:Error? {
        ai:Error err = error ai:LlmConnectionError("Error while reading the model stream", cause);
        if self.isCompleted() {
            log:printWarn("Failed to read the end of a completed model stream", err);
            return self.finish();
        }
        return self.failStream(err);
    }

    private isolated function markCompleted() {
        lock {
            self.completed = true;
        }
    }

    private isolated function isCompleted() returns boolean {
        lock {
            return self.completed;
        }
    }

    private isolated function finish() returns () {
        if !self.markDone() {
            self.span.close();
        }
        return ();
    }

    // Ends the stream with an error, closing the span exactly once.
    private isolated function failStream(ai:Error err) returns ai:Error {
        if !self.markDone() {
            self.span.close(err);
        }
        return err;
    }

    private isolated function getNextToolCallIndex() returns int {
        lock {
            return self.nextToolCallIndex;
        }
    }

    private isolated function setNextToolCallIndex(int index) {
        lock {
            self.nextToolCallIndex = index;
        }
    }

    private isolated function isDone() returns boolean {
        lock {
            return self.done;
        }
    }

    // Marks the stream as done, returning whether it was already marked before this call.
    private isolated function markDone() returns boolean {
        lock {
            boolean wasDone = self.done;
            self.done = true;
            return wasDone;
        }
    }
}

# Iterator that converts the Anthropic (on Vertex `:streamRawPredict`) Server-Sent Event
# stream into a stream of normalized `ai:ChatMessageChunk` values. Each event is parsed
# into an `AnthropicStreamEvent` and mapped via `toAiChunkAnthropicEvent`. `message_start`
# and `message_delta` carry the message id and token usage respectively; since neither
# field exists on `ai:ChatMessageChunk`, they are read off the raw event here and pushed
# onto the span directly, and the captured id is stamped onto every subsequent chunk. The
# stream ends on `message_stop`, or when the underlying SSE stream closes after the
# `message_delta` carrying the stop reason; a stream that closes before that ends with an
# `ai:LlmConnectionError`. The chat span is closed once the stream ends.
#
# An `error` event carries the failure Anthropic reports mid-stream (an overload, an
# aborted generation); its `type` and `message` are surfaced so an overload is
# distinguishable from an invalid request. Unparseable frames are likewise reported
# rather than skipped, so a cut-short generation never looks like a clean finish.
class AnthropicChunkIterator {
    private stream<http:SseEvent, error?> sseStream;
    private observe:ChatSpan span;
    private boolean done = false;
    private boolean completed = false;
    private string? responseId = ();

    isolated function init(stream<http:SseEvent, error?> sseStream, observe:ChatSpan span) {
        self.sseStream = sseStream;
        self.span = span;
    }

    public isolated function next() returns record {|ai:ChatMessageChunk value;|}|ai:Error? {
        if self.isDone() {
            return ();
        }
        while true {
            record {|http:SseEvent value;|}|error? event = self.sseStream.next();
            if event is () {
                return self.endOfTransport();
            }
            if event is error {
                return self.readFailure(event);
            }
            string? data = event.value.data;
            if data is () {
                continue;
            }
            string trimmedData = data.trim();
            if trimmedData == "" {
                continue;
            }
            json|error payload = trimmedData.fromJsonString();
            if payload is error {
                return self.failStream(error ai:LlmInvalidResponseError(
                        "Invalid or malformed chunk received from the model", payload));
            }
            AnthropicStreamEvent|error wireEvent = payload.cloneWithType();
            if wireEvent is error {
                return self.failStream(error ai:LlmInvalidResponseError(
                        "Unexpected chunk shape received from the model", wireEvent));
            }
            if wireEvent.'type == "error" {
                return self.failStream(error ai:LlmError(
                        string `Error received mid-stream from the model: ${describeAnthropicStreamError(wireEvent)}`));
            }
            if wireEvent.'type == "message_start" {
                self.recordMessageStart(wireEvent);
                continue;
            }
            if wireEvent.'type == "message_delta" {
                self.recordOutputTokens(wireEvent);
                if wireEvent.delta?.stop_reason is string {
                    self.markCompleted();
                }
            }
            ai:ChatMessageChunk? chunk = toAiChunkAnthropicEvent(wireEvent);
            if chunk is ai:ChatMessageChunk {
                string? id = self.getResponseId();
                if id is string {
                    chunk.id = id;
                }
                self.recordChunk(chunk);
                return {value: chunk};
            }
            if wireEvent.'type == "message_stop" {
                return self.finish();
            }
        }
    }

    public isolated function close() returns ai:Error? {
        if !self.markDone() {
            self.span.close();
        }
        error? result = self.sseStream.close();
        if result is error {
            return error ai:LlmConnectionError("Error while closing the model stream", result);
        }
        return ();
    }

    private isolated function recordChunk(ai:ChatMessageChunk chunk) {
        recordChunkOnSpan(self.span, chunk);
    }

    // Captures the message id and prompt token count carried by `message_start`, pushing
    // the prompt tokens straight onto the span since `message_start` maps to no chunk.
    private isolated function recordMessageStart(AnthropicStreamEvent event) {
        string? id = event.message?.id;
        if id is string {
            self.setResponseId(id);
        }
        int? promptTokens = event.message?.usage?.input_tokens;
        if promptTokens is int {
            self.span.addInputTokenCount(promptTokens);
        }
    }

    private isolated function recordOutputTokens(AnthropicStreamEvent event) {
        int? completionTokens = event.usage?.output_tokens;
        if completionTokens is int {
            self.span.addOutputTokenCount(completionTokens);
        }
    }

    // The transport ended. That is a clean finish only once the model has signalled the end of
    // its answer; otherwise the connection dropped mid-answer and what arrived is truncated.
    private isolated function endOfTransport() returns ai:Error? {
        if self.isCompleted() {
            return self.finish();
        }
        return self.failStream(error ai:LlmConnectionError("Model stream ended before the response was complete"));
    }

    // A read failure after the model signalled completion loses nothing the caller needs, so it
    // is logged and the stream ends normally; before that point it fails the stream.
    private isolated function readFailure(error cause) returns ai:Error? {
        ai:Error err = error ai:LlmConnectionError("Error while reading the model stream", cause);
        if self.isCompleted() {
            log:printWarn("Failed to read the end of a completed model stream", err);
            return self.finish();
        }
        return self.failStream(err);
    }

    private isolated function markCompleted() {
        lock {
            self.completed = true;
        }
    }

    private isolated function isCompleted() returns boolean {
        lock {
            return self.completed;
        }
    }

    private isolated function finish() returns () {
        if !self.markDone() {
            self.span.close();
        }
        return ();
    }

    // Ends the stream with an error, closing the span exactly once.
    private isolated function failStream(ai:Error err) returns ai:Error {
        if !self.markDone() {
            self.span.close(err);
        }
        return err;
    }

    private isolated function getResponseId() returns string? {
        lock {
            return self.responseId;
        }
    }

    private isolated function setResponseId(string responseId) {
        lock {
            self.responseId = responseId;
        }
        self.span.addResponseId(responseId);
    }

    private isolated function isDone() returns boolean {
        lock {
            return self.done;
        }
    }

    // Marks the stream as done, returning whether it was already marked before this call.
    private isolated function markDone() returns boolean {
        lock {
            boolean wasDone = self.done;
            self.done = true;
            return wasDone;
        }
    }
}

# Iterator that converts a streamed OpenAI-compatible Server-Sent Event stream (used by the
# Mistral `:streamRawPredict` endpoint and the open-models `openapi/chat/completions`
# endpoint) into a stream of normalized `ai:ChatMessageChunk` values. Each `data:` line is
# parsed into the wire chunk and mapped via `toAiChunkOpenAiCompat`, which returns `()` for
# a chunk that carries nothing for the caller; the terminating `[DONE]` sentinel ends the
# stream, blank lines are skipped, and the chat span is closed once done. A stream that
# closes before any choice carries a finish reason ends with an `ai:LlmConnectionError`.
#
# A frame that cannot be parsed is reported as an error rather than skipped, so a
# generation cut short mid-stream never reaches the caller as a clean, truncated answer.
class OpenAiCompatChunkIterator {
    private stream<http:SseEvent, error?> sseStream;
    private observe:ChatSpan span;
    private boolean done = false;
    private boolean completed = false;

    isolated function init(stream<http:SseEvent, error?> sseStream, observe:ChatSpan span) {
        self.sseStream = sseStream;
        self.span = span;
    }

    public isolated function next() returns record {|ai:ChatMessageChunk value;|}|ai:Error? {
        if self.isDone() {
            return ();
        }
        while true {
            record {|http:SseEvent value;|}|error? event = self.sseStream.next();
            if event is () {
                return self.endOfTransport();
            }
            if event is error {
                return self.readFailure(event);
            }
            string? data = event.value.data;
            if data is () {
                continue;
            }
            string trimmedData = data.trim();
            if trimmedData == "" {
                continue;
            }
            if trimmedData == "[DONE]" {
                return self.finish();
            }
            json|error payload = trimmedData.fromJsonString();
            if payload is error {
                return self.failStream(error ai:LlmInvalidResponseError(
                        "Invalid or malformed chunk received from the model", payload));
            }
            string? errorMessage = extractStreamErrorFrame(payload);
            if errorMessage is string {
                return self.failStream(
                        error ai:LlmError(string `Error received mid-stream from the model: ${errorMessage}`));
            }
            MistralStreamChunk|error wireChunk = payload.cloneWithType();
            if wireChunk is error {
                return self.failStream(error ai:LlmInvalidResponseError(
                        "Unexpected chunk shape received from the model", wireChunk));
            }
            self.recordUsage(wireChunk);
            if hasOpenAiCompatFinishReason(wireChunk) {
                self.markCompleted();
            }
            ai:ChatMessageChunk? chunk = toAiChunkOpenAiCompat(wireChunk);
            if chunk is () {
                continue;
            }
            self.recordChunk(chunk);
            return {value: chunk};
        }
    }

    public isolated function close() returns ai:Error? {
        if !self.markDone() {
            self.span.close();
        }
        error? result = self.sseStream.close();
        if result is error {
            return error ai:LlmConnectionError("Error while closing the model stream", result);
        }
        return ();
    }

    private isolated function recordChunk(ai:ChatMessageChunk chunk) {
        recordChunkOnSpan(self.span, chunk);
    }

    // The OpenAI-compatible wire format reports token usage on the raw chunk, not on
    // `ai:ChatMessageChunk`, so it is pushed onto the span directly from `w`. A chunk may
    // carry usage alongside a finish reason, or alone (the final chunk sent when
    // `stream_options: { include_usage: true }` is set), so this runs for every chunk.
    private isolated function recordUsage(MistralStreamChunk w) {
        MistralUsage? usage = w.usage;
        if usage is MistralUsage {
            int? promptTokens = usage.prompt_tokens;
            if promptTokens is int {
                self.span.addInputTokenCount(promptTokens);
            }
            int? completionTokens = usage.completion_tokens;
            if completionTokens is int {
                self.span.addOutputTokenCount(completionTokens);
            }
        }
    }

    // The transport ended. That is a clean finish only once the model has signalled the end of
    // its answer; otherwise the connection dropped mid-answer and what arrived is truncated.
    private isolated function endOfTransport() returns ai:Error? {
        if self.isCompleted() {
            return self.finish();
        }
        return self.failStream(error ai:LlmConnectionError("Model stream ended before the response was complete"));
    }

    // A read failure after the model signalled completion loses nothing the caller needs, so it
    // is logged and the stream ends normally; before that point it fails the stream.
    private isolated function readFailure(error cause) returns ai:Error? {
        ai:Error err = error ai:LlmConnectionError("Error while reading the model stream", cause);
        if self.isCompleted() {
            log:printWarn("Failed to read the end of a completed model stream", err);
            return self.finish();
        }
        return self.failStream(err);
    }

    private isolated function markCompleted() {
        lock {
            self.completed = true;
        }
    }

    private isolated function isCompleted() returns boolean {
        lock {
            return self.completed;
        }
    }

    private isolated function finish() returns () {
        if !self.markDone() {
            self.span.close();
        }
        return ();
    }

    // Ends the stream with an error, closing the span exactly once.
    private isolated function failStream(ai:Error err) returns ai:Error {
        if !self.markDone() {
            self.span.close(err);
        }
        return err;
    }

    private isolated function isDone() returns boolean {
        lock {
            return self.done;
        }
    }

    // Marks the stream as done, returning whether it was already marked before this call.
    private isolated function markDone() returns boolean {
        lock {
            boolean wasDone = self.done;
            self.done = true;
            return wasDone;
        }
    }
}

# Records the response id and finish reason a completed streaming chunk carries onto the
# chat span, so streamed generations report the same trace attributes as `chat()` does.
# Token usage is reported separately by each iterator, straight from the provider's raw
# wire format, since `ai:ChatMessageChunk` carries no usage field.
#
# + span - The chat span for the streaming request
# + chunk - The normalized chunk just yielded to the caller
isolated function recordChunkOnSpan(observe:ChatSpan span, ai:ChatMessageChunk chunk) {
    string? id = chunk.id;
    if id is string {
        span.addResponseId(id);
    }
    ai:FinishReason? finishReason = chunk.finishReason;
    if finishReason is ai:FinishReason {
        span.addFinishReason(finishReason);
        span.addOutputType(observe:TEXT);
    }
}

# Returns whether a Gemini stream chunk carries a finish reason, which is the model's signal
# that the answer is complete.
#
# + chunk - The wire chunk
# + return - `true` if any candidate in the chunk has a finish reason
isolated function hasGeminiFinishReason(VertexAiResponse chunk) returns boolean {
    foreach VertexAiCandidate candidate in chunk.candidates ?: [] {
        if candidate.finishReason is string {
            return true;
        }
    }
    return false;
}

# Returns whether an OpenAI-compatible stream chunk carries a finish reason, which is the
# model's signal that the answer is complete (the `[DONE]` sentinel may still follow).
#
# + chunk - The wire chunk
# + return - `true` if any choice in the chunk has a finish reason
isolated function hasOpenAiCompatFinishReason(MistralStreamChunk chunk) returns boolean {
    foreach MistralStreamChoice choice in chunk.choices ?: [] {
        if choice?.finish_reason is string {
            return true;
        }
    }
    return false;
}
