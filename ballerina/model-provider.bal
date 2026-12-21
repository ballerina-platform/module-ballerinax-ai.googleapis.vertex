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
import ballerina/observe as tracing;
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
    # The returned stream holds the HTTP connection to the model and the observability span open
    # until it is read to the end or closed. Call `close()` on the stream when you stop reading it
    # early, or the connection and the span stay open.
    #
    # + messages - List of chat messages or a single user message
    # + tools - Tool definitions to be used for tool calling
    # + stop - Stop sequence to stop the completion
    # + return - A stream of chat message chunks, or an error if the request fails
    isolated remote function chatAsStream(ai:ChatMessage[]|ai:ChatUserMessage messages,
            ai:ChatCompletionFunctions[] tools = [], string? stop = ())
            returns stream<ai:ChatMessageChunk, ai:Error?>|ai:Error {
        StreamRequest|ai:Error request = self.buildStreamRequest(messages, tools, stop);
        json|ai:Error inputMessages = convertMessageToJson(messages);
        // The span stays open while the stream is read, so it's started on a separate strand.
        // Started on the caller's strand, it would still be the strand's current span when this
        // method returns, and the caller's later spans would be nested under it.
        future<stream<ai:ChatMessageChunk, ai:Error?>|ai:Error> opened = start self.openChatStream(
                request is ai:Error ? request : request.cloneReadOnly(),
                inputMessages is ai:Error ? () : inputMessages.cloneReadOnly(), tools.cloneReadOnly(), stop);
        return wait opened;
    }

    # Sends a streaming prompt to the model and streams back the generated answer as text
    # fragments. Streaming produces text only: structured types have no valid intermediate
    # state, so use `generate` for structured output. When the model stops at its token limit
    # or its content filter, the stream ends with an `ai:LlmInvalidGenerationError` after the
    # text received so far.
    #
    # The returned stream holds the HTTP connection to the model and the observability span open
    # until it is read to the end or closed. Call `close()` on the stream when you stop reading it
    # early, or the connection and the span stay open.
    #
    # + prompt - The prompt to use in the request
    # + return - A stream of text fragments, or an error if the request fails
    isolated remote function generateAsStream(ai:Prompt prompt) returns stream<string, ai:Error?>|ai:Error {
        ai:ChatUserMessage message = {role: ai:USER, content: prompt};
        StreamRequest|ai:Error request = self.buildStreamRequest(message, [], ());
        json|ai:Error inputMessages = convertMessageToJson(message);
        // Started on a separate strand for the same reason as `chatAsStream`.
        future<stream<string, ai:Error?>|ai:Error> opened = start self.openGenerateStream(
                request is ai:Error ? request : request.cloneReadOnly(),
                inputMessages is ai:Error ? () : inputMessages.cloneReadOnly());
        return wait opened;
    }

    // Starts the chat span and opens the chat stream; `chatAsStream` runs it on a separate strand.
    private isolated function openChatStream(StreamRequest & readonly|ai:Error request,
            json & readonly inputMessages, ai:ChatCompletionFunctions[] & readonly tools, string? stop)
            returns stream<ai:ChatMessageChunk, ai:Error?>|ai:Error {
        observe:ChatSpan span = observe:createChatSpan(self.modelType);
        self.addStreamSpanAttributes(span, inputMessages);
        if stop is string {
            span.addStopSequence(stop);
        }
        if tools.length() > 0 {
            span.addTools(tools);
        }
        if request is ai:Error {
            span.close(request);
            return request;
        }
        return openChunkStream(self.vertexAiClient, request, span);
    }

    // Starts the generate-content span and opens the text stream; `generateAsStream` runs it on a
    // separate strand.
    private isolated function openGenerateStream(StreamRequest & readonly|ai:Error request,
            json & readonly inputMessages) returns stream<string, ai:Error?>|ai:Error {
        observe:GenerateContentSpan span = observe:createGenerateContentSpan(self.modelType);
        self.addStreamSpanAttributes(span, inputMessages);
        if request is ai:Error {
            span.close(request);
            return request;
        }
        stream<ai:ChatMessageChunk, ai:Error?> chunks = check openChunkStream(self.vertexAiClient, request, span);
        // `toTextStream` ends the text with an `ai:LlmInvalidGenerationError` when the model stops
        // at its token limit or content filter, so an incomplete answer is never taken as complete.
        return ai:toTextStream(chunks);
    }

    private isolated function addStreamSpanAttributes(observe:LlmSpan span, json inputMessages) {
        span.addProvider(self.publisher);
        decimal? temp = self.temperature;
        if temp is decimal {
            span.addTemperature(temp);
        }
        if inputMessages !is () {
            span.addInputMessages(inputMessages);
        }
    }

    // Builds the streaming request for this model's publisher: the endpoint, the wire-format
    // payload and the auth headers.
    private isolated function buildStreamRequest(ai:ChatMessage[]|ai:ChatUserMessage messages,
            ai:ChatCompletionFunctions[] tools, string? stop) returns StreamRequest|ai:Error {
        map<string> & readonly authHeaders = check self.authProvider.getHeaders();
        map<string> headers = buildRequestHeaders(authHeaders);
        if self.publisher == ANTHROPIC {
            return {
                format: ANTHROPIC_SSE,
                path: buildStreamPath(self.projectId, self.location, self.modelType, self.publisher),
                payload: check self.buildAnthropicStreamPayload(messages, tools, stop),
                headers
            };
        }
        if self.publisher == MISTRAL {
            return {
                format: OPENAI_COMPAT_SSE,
                path: buildStreamPath(self.projectId, self.location, self.modelType, self.publisher),
                // Mistral reports usage on its final chunk without being asked, and its API isn't
                // documented to accept `stream_options`, so it isn't sent.
                payload: check self.buildOpenAiCompatStreamPayload(messages, tools, stop, false),
                headers
            };
        }
        if isOpenModelPublisher(self.publisher) {
            return {
                format: OPENAI_COMPAT_SSE,
                path: buildOpenModelsPath(self.projectId, self.location),
                payload: check self.buildOpenAiCompatStreamPayload(messages, tools, stop, true),
                headers
            };
        }
        return {
            format: GEMINI_SSE,
            path: buildStreamPath(self.projectId, self.location, self.modelType, self.publisher) + "?alt=sse",
            payload: check self.buildGeminiStreamPayload(messages, tools, stop),
            headers
        };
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

    // ── Private publisher-specific streaming payloads ─────────────────────────

    private isolated function buildGeminiStreamPayload(ai:ChatMessage[]|ai:ChatUserMessage messages,
            ai:ChatCompletionFunctions[] tools, string? stop) returns map<json>|ai:Error {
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
        return requestPayload;
    }

    private isolated function buildAnthropicStreamPayload(ai:ChatMessage[]|ai:ChatUserMessage messages,
            ai:ChatCompletionFunctions[] tools, string? stop) returns map<json>|ai:Error {
        var [anthropicMessages, systemPrompt] = check convertMessagesToAnthropicMessages(messages);
        AnthropicTool[] anthropicTools = mapToAnthropicTools(tools);
        map<json> requestPayload = buildAnthropicPayload(
            anthropicMessages, systemPrompt, anthropicTools, (),
            self.maxTokens, self.temperature, stop);
        requestPayload["stream"] = true;
        return requestPayload;
    }

    private isolated function buildOpenAiCompatStreamPayload(ai:ChatMessage[]|ai:ChatUserMessage messages,
            ai:ChatCompletionFunctions[] tools, string? stop, boolean requestUsage) returns map<json>|ai:Error {
        MistralMessage[] mistralMessages = check convertMessagesToMistralMessages(messages);
        MistralTool[] mistralTools = mapToMistralTools(tools);
        string modelId = string `${self.publisher}/${self.modelType}`;
        map<json> requestPayload = buildMistralPayload(
            modelId, mistralMessages, mistralTools, (),
            self.maxTokens, self.temperature, stop);
        requestPayload["stream"] = true;
        if requestUsage {
            // The open-models endpoint follows the OpenAI streaming spec, which leaves `usage` out
            // of a streamed response unless usage reporting is asked for.
            requestPayload["stream_options"] = {"include_usage": true};
        }
        return requestPayload;
    }
}

// ── Streaming ─────────────────────────────────────────────────────────────────

# The wire format of a streaming endpoint, which picks the iterator that reads it.
enum StreamFormat {
    GEMINI_SSE,
    ANTHROPIC_SSE,
    OPENAI_COMPAT_SSE
}

# A streaming request, built on the caller's strand and opened on a separate one.
type StreamRequest record {|
    # The wire format of the endpoint
    StreamFormat format;
    # The endpoint path
    string path;
    # The request payload
    map<json> payload;
    # The request headers, auth included
    map<string> headers;
|};

# Opens the SSE stream for a streaming request and wraps it in the iterator for its wire format.
# The span is closed here if the connection fails, and by the stream otherwise.
#
# + vertexAiClient - The HTTP client for the Vertex AI endpoint
# + request - The streaming request
# + span - The span of the streamed response
# + return - The chunk stream, or an `ai:Error` if the stream could not be opened
isolated function openChunkStream(http:Client vertexAiClient, StreamRequest request, StreamSpan span)
        returns stream<ai:ChatMessageChunk, ai:Error?>|ai:Error {
    stream<http:SseEvent, error?>|ai:Error sseStream =
        openSseStream(vertexAiClient, request.path, request.payload, request.headers);
    if sseStream is ai:Error {
        closeSpan(span, sseStream);
        return sseStream;
    }
    ModelStream modelStream = new (sseStream, span);
    if request.format == GEMINI_SSE {
        return new stream<ai:ChatMessageChunk, ai:Error?>(new GeminiChunkIterator(modelStream));
    }
    if request.format == ANTHROPIC_SSE {
        return new stream<ai:ChatMessageChunk, ai:Error?>(new AnthropicChunkIterator(modelStream));
    }
    return new stream<ai:ChatMessageChunk, ai:Error?>(new OpenAiCompatChunkIterator(modelStream));
}

# The bookkeeping every streamed response shares, whatever its wire format: reading the SSE
# events, knowing whether the model signalled the end of its answer, recording what the caller
# receives on the span, and ending the stream and the span exactly once.
#
# The three iterators below only parse their wire format. Each one marks the response complete
# when its model's end signal arrives (a finish reason, Anthropic's `stop_reason` or
# `message_stop`, or `[DONE]`), and this object decides how the stream ends:
# - if the events run out before that signal, the connection dropped mid-answer, so the stream
#   ends with an `ai:LlmConnectionError` rather than handing back a truncated answer;
# - if reading fails after it, every chunk was already delivered, so it is only logged.
#
# When tracing is on, the content and tool calls the caller receives are assembled into the
# span's output message, as `chat()` records it. The span is closed on a separate strand, so the
# strand reading the stream keeps its current span.
class ModelStream {
    private final stream<http:SseEvent, error?> sseStream;
    private final StreamSpan span;
    // Off when tracing is disabled, so a stream doesn't hold the whole answer for a span that
    // records nothing.
    private final boolean recordOutput;
    private boolean done = false;
    // Whether the model signalled the end of its answer.
    private boolean completed = false;
    // Whether any content, reasoning or tool call has reached the caller.
    private boolean produced = false;
    private final string[] contentFragments = [];
    private final map<StreamedToolCall> toolCalls = {};

    isolated function init(stream<http:SseEvent, error?> sseStream, StreamSpan span,
            boolean recordOutput = tracing:isTracingEnabled()) {
        self.sseStream = sseStream;
        self.span = span;
        self.recordOutput = recordOutput;
    }

    # Reads the next non-blank `data` payload.
    #
    # + return - The trimmed payload, `()` once the stream has ended normally, or the error it
    # ended with
    isolated function nextData() returns string|ai:Error? {
        if self.isDone() {
            return ();
        }
        while true {
            record {|http:SseEvent value;|}|error? event = self.sseStream.next();
            if event is () {
                if self.isCompleted() {
                    return self.finish();
                }
                return self.failWith(error ai:LlmConnectionError("Model stream ended before the response was complete"));
            }
            if event is error {
                ai:Error err = error ai:LlmConnectionError("Error while reading the model stream", event);
                if self.isCompleted() {
                    log:printWarn("Failed to read the end of a completed model stream", err);
                    return self.finish();
                }
                return self.failWith(err);
            }
            string? data = event.value.data;
            if data is string && data.trim() != "" {
                return data.trim();
            }
        }
    }

    # Hands a chunk to the caller, recording its id and finish reason on the span and keeping its
    # content and tool calls for the span's output.
    #
    # + chunk - The chunk to hand over
    # + return - The chunk, as the iterator's next value
    isolated function emit(ai:ChatMessageChunk chunk) returns record {|ai:ChatMessageChunk value;|} {
        string? id = chunk.id;
        if id is string {
            self.llmSpan().addResponseId(id);
        }
        ai:FinishReason? finishReason = chunk.finishReason;
        if finishReason is ai:FinishReason {
            self.llmSpan().addFinishReason(finishReason);
        }
        if carriesOutput(chunk) {
            lock {
                self.produced = true;
            }
        }
        if self.recordOutput {
            self.collectOutput(chunk);
        }
        return {value: chunk};
    }

    # Records the token usage a wire chunk reports.
    #
    # + inputTokens - The prompt token count, if reported
    # + outputTokens - The completion token count, if reported
    isolated function addUsage(int? inputTokens, int? outputTokens) {
        if inputTokens is int {
            self.llmSpan().addInputTokenCount(inputTokens);
        }
        if outputTokens is int {
            self.llmSpan().addOutputTokenCount(outputTokens);
        }
    }

    # Records the response id when the wire format sends it apart from the chunks.
    #
    # + id - The response id
    isolated function addResponseId(string id) {
        self.llmSpan().addResponseId(id);
    }

    # Marks the answer as complete: the model signalled its end.
    isolated function markCompleted() {
        lock {
            self.completed = true;
        }
    }

    # Returns whether any content, reasoning or tool call has reached the caller.
    #
    # + return - `true` once a chunk carrying output was handed over
    isolated function hasProduced() returns boolean {
        lock {
            return self.produced;
        }
    }

    # Ends the stream normally.
    #
    # + return - `()`, the iterator's end-of-stream value
    isolated function finish() returns () {
        ai:Error? ignored = self.end((), false);
        if ignored is ai:Error {
            // `end` only returns an error when the caller closes the stream.
        }
        return ();
    }

    # Ends the stream with an error.
    #
    # + err - The error the stream ends with
    # + return - The error, as the iterator's next value
    isolated function failWith(ai:Error err) returns ai:Error {
        ai:Error? ignored = self.end(err, false);
        if ignored is ai:Error {
            // `err` is the root cause, so a failure to also close the SSE stream is not reported over it.
        }
        return err;
    }

    # Ends the stream when the caller closes it. Safe to call more than once.
    #
    # + return - An error if the connection could not be closed
    isolated function close() returns ai:Error? {
        return self.end((), true);
    }

    # Returns the assistant message assembled from the chunks handed over so far.
    #
    # + return - The message, or `()` if no content or tool call was handed over or the output
    # isn't being recorded
    isolated function outputMessage() returns ai:ChatAssistantMessage? {
        lock {
            string content = string:'join("", ...self.contentFragments);
            if content.length() == 0 && self.toolCalls.length() == 0 {
                return ();
            }
            ai:ChatAssistantMessage message = {role: ai:ASSISTANT, content: content.length() > 0 ? content : ()};
            if self.toolCalls.length() > 0 {
                message.toolCalls = toFunctionCalls(self.toolCalls.toArray());
            }
            return message.clone();
        }
    }

    private isolated function collectOutput(ai:ChatMessageChunk chunk) {
        lock {
            string? content = chunk.content;
            if content is string {
                self.contentFragments.push(content);
            }
            foreach ai:ToolCallChunk toolCall in chunk.toolCalls ?: [] {
                string key = toolCall.index.toString();
                StreamedToolCall accumulated = self.toolCalls[key] ?: {index: toolCall.index};
                string? id = toolCall.id;
                if id is string {
                    accumulated.id = id;
                }
                string? name = toolCall.name;
                if name is string {
                    accumulated.name = name;
                }
                string? arguments = toolCall.arguments;
                if arguments is string {
                    accumulated.argumentFragments.push(arguments);
                }
                self.toolCalls[key] = accumulated;
            }
        }
    }

    // Ends the stream once: closes the SSE stream, records the output, and closes the span, with
    // `err` when the stream failed. A failure to close the SSE stream is reported only when the
    // caller closed the stream; after a failure `err` is the root cause, and after a complete
    // answer every chunk was already delivered, so it is only logged.
    private isolated function end(ai:Error? err, boolean reportCloseError) returns ai:Error? {
        lock {
            if self.done {
                return;
            }
            self.done = true;
        }
        error? closeResult = self.sseStream.close();
        ai:ChatAssistantMessage? output = self.outputMessage();
        if output is ai:ChatAssistantMessage {
            self.llmSpan().addOutputType(observe:TEXT);
            self.llmSpan().addOutputMessages(stripThoughtSignatures(output));
        }
        if err is ai:Error {
            closeStreamSpan(self.span, err);
            return;
        }
        if closeResult is () {
            closeStreamSpan(self.span);
            return;
        }
        ai:Error closeError = error ai:LlmConnectionError("Error while closing the model stream", closeResult);
        if reportCloseError {
            closeStreamSpan(self.span, closeError);
            return closeError;
        }
        log:printWarn("Failed to close the completed model stream", closeError);
        closeStreamSpan(self.span);
    }

    // The span as its interface, for recording attributes.
    private isolated function llmSpan() returns observe:LlmSpan {
        return self.span;
    }

    private isolated function isDone() returns boolean {
        lock {
            return self.done;
        }
    }

    private isolated function isCompleted() returns boolean {
        lock {
            return self.completed;
        }
    }
}

# A tool call assembled from streamed `ai:ToolCallChunk` fragments that share an `index`.
type StreamedToolCall record {|
    # Index shared by the fragments of the call
    int index;
    # Identifier of the call, from its first fragment
    string id?;
    # Name of the function to call, from its first fragment
    string name?;
    # The JSON-string argument fragments, in the order they arrived
    string[] argumentFragments = [];
|};

# Converts streamed tool calls into the `ai:FunctionCall` values a span records.
#
# + calls - The assembled tool calls
# + return - The function calls; arguments that aren't a JSON object are recorded as empty
isolated function toFunctionCalls(StreamedToolCall[] calls) returns ai:FunctionCall[] {
    ai:FunctionCall[] result = [];
    foreach StreamedToolCall call in calls {
        string arguments = string:'join("", ...call.argumentFragments);
        map<json>|error parsed = arguments == "" ? {} : arguments.fromJsonStringWithType();
        ai:FunctionCall functionCall = {name: call.name ?: "", arguments: parsed is map<json> ? parsed : {}};
        string? id = call.id;
        if id is string {
            functionCall.id = id;
        }
        result.push(functionCall);
    }
    return result;
}

# Returns whether a chunk carries content, reasoning or a tool call.
#
# + chunk - The chunk
# + return - `true` if the chunk carries output for the caller
isolated function carriesOutput(ai:ChatMessageChunk chunk) returns boolean =>
    chunk.content is string || chunk.reasoning is string || chunk.toolCalls is ai:ToolCallChunk[];

# The span of a streamed response: a chat span, or a generate-content span for `generateAsStream`.
type StreamSpan observe:ChatSpan|observe:GenerateContentSpan;

# Closes the span of a streamed response.
#
# + span - The span
# + err - The error the response ended with, if any
isolated function closeSpan(StreamSpan span, error? err = ()) {
    if span is observe:ChatSpan {
        span.close(err);
    } else if span is observe:GenerateContentSpan {
        span.close(err);
    }
}

# Closes the span of a streamed response on a separate strand. Closing a span makes its parent the
# current span of the strand that closes it, so closing it on the strand that reads the stream
# would nest that strand's later spans under the call that opened the stream.
#
# + span - The span of the streamed response
# + err - The error the stream ended with, if any
isolated function closeStreamSpan(StreamSpan span, error? err = ()) {
    future<()> closed = start closeSpan(span, err);
    error? result = wait closed;
    if result is error {
        log:printError("Failed to close the span of a streaming response", result);
    }
}

# Iterator that converts Vertex AI Gemini's Server-Sent Event stream into a stream of
# normalized `ai:ChatMessageChunk` values. Each `data:` line is parsed as a partial
# `VertexAiResponse` and mapped via `toAiChunkGemini`, which returns `()` for an event that
# carries nothing for the caller. Gemini has no `[DONE]` sentinel: the chunk carrying a
# `finishReason` marks the answer complete.
#
# A frame that cannot be parsed is reported as an error rather than skipped: Vertex emits
# `{"error": {...}}` mid-stream when a generation is cut short, and that frame also parses
# cleanly into the open `VertexAiResponse` record, so it is detected explicitly. A response that
# ends with a finish reason this module doesn't recognise (such as `MALFORMED_FUNCTION_CALL`)
# before any output reached the caller is a failed generation, and fails as it does in `chat()`.
#
# The running tool-call index is held here because `ai:ToolCallChunk.index` identifies a call
# across the whole stream: two function calls arriving in separate events need distinct indexes.
class GeminiChunkIterator {
    private final ModelStream modelStream;
    private int nextToolCallIndex = 0;

    isolated function init(ModelStream modelStream) {
        self.modelStream = modelStream;
    }

    public isolated function next() returns record {|ai:ChatMessageChunk value;|}|ai:Error? {
        while true {
            string|ai:Error? data = self.modelStream.nextData();
            if data !is string {
                return data;
            }
            json|error payload = data.fromJsonString();
            if payload is error {
                return self.modelStream.failWith(error ai:LlmInvalidResponseError(
                        "Invalid or malformed chunk received from the model", payload));
            }
            string? errorMessage = extractStreamErrorFrame(payload);
            if errorMessage is string {
                return self.modelStream.failWith(
                        error ai:LlmError(string `Error received mid-stream from the model: ${errorMessage}`));
            }
            VertexAiResponse|error wireChunk = payload.cloneWithType();
            if wireChunk is error {
                return self.modelStream.failWith(error ai:LlmInvalidResponseError(
                        "Unexpected chunk shape received from the model", wireChunk));
            }
            VertexAiUsageMetadata? usage = wireChunk.usageMetadata;
            if usage is VertexAiUsageMetadata {
                self.modelStream.addUsage(usage.promptTokenCount, usage.candidatesTokenCount);
            }
            if hasGeminiFinishReason(wireChunk) {
                self.modelStream.markCompleted();
            }
            int toolCallIndex;
            lock {
                toolCallIndex = self.nextToolCallIndex;
            }
            var [chunk, nextIndex] = toAiChunkGemini(wireChunk, toolCallIndex);
            lock {
                self.nextToolCallIndex = nextIndex;
            }
            if chunk is () {
                continue;
            }
            if chunk.finishReason == ai:OTHER && !carriesOutput(chunk) && !self.modelStream.hasProduced() {
                VertexAiCandidate[] candidates = wireChunk.candidates ?: [];
                return self.modelStream.failWith(error ai:LlmInvalidResponseError(candidates.length() > 0
                        ? buildEmptyCandidateMessage(candidates[0]) : "Empty response from the Vertex AI model"));
            }
            return self.modelStream.emit(chunk);
        }
    }

    public isolated function close() returns ai:Error? {
        return self.modelStream.close();
    }
}

# Iterator that converts the Anthropic (on Vertex `:streamRawPredict`) Server-Sent Event
# stream into a stream of normalized `ai:ChatMessageChunk` values. Each event is parsed into an
# `AnthropicStreamEvent` and mapped via `toAiChunkAnthropicEvent`. `message_start` carries the
# message id and prompt tokens, and `message_delta` the output tokens and stop reason; the
# captured id is stamped onto every later chunk. The `message_delta` carrying the stop reason
# marks the answer complete, and `message_stop` ends the stream.
#
# An `error` event carries the failure Anthropic reports mid-stream (an overload, an aborted
# generation); its `type` and `message` are surfaced so an overload is distinguishable from an
# invalid request.
class AnthropicChunkIterator {
    private final ModelStream modelStream;
    private string? responseId = ();

    isolated function init(ModelStream modelStream) {
        self.modelStream = modelStream;
    }

    public isolated function next() returns record {|ai:ChatMessageChunk value;|}|ai:Error? {
        while true {
            string|ai:Error? data = self.modelStream.nextData();
            if data !is string {
                return data;
            }
            json|error payload = data.fromJsonString();
            if payload is error {
                return self.modelStream.failWith(error ai:LlmInvalidResponseError(
                        "Invalid or malformed chunk received from the model", payload));
            }
            AnthropicStreamEvent|error wireEvent = payload.cloneWithType();
            if wireEvent is error {
                return self.modelStream.failWith(error ai:LlmInvalidResponseError(
                        "Unexpected chunk shape received from the model", wireEvent));
            }
            if wireEvent.'type == "error" {
                return self.modelStream.failWith(error ai:LlmError(
                        string `Error received mid-stream from the model: ${describeAnthropicStreamError(wireEvent)}`));
            }
            if wireEvent.'type == "message_start" {
                string? id = wireEvent.message?.id;
                if id is string {
                    lock {
                        self.responseId = id;
                    }
                    self.modelStream.addResponseId(id);
                }
                self.modelStream.addUsage(wireEvent.message?.usage?.input_tokens, ());
                continue;
            }
            if wireEvent.'type == "message_delta" {
                self.modelStream.addUsage((), wireEvent.usage?.output_tokens);
                if wireEvent.delta?.stop_reason is string {
                    self.modelStream.markCompleted();
                }
            }
            if wireEvent.'type == "message_stop" {
                self.modelStream.markCompleted();
            }
            ai:ChatMessageChunk? chunk = toAiChunkAnthropicEvent(wireEvent);
            if chunk is ai:ChatMessageChunk {
                string? id;
                lock {
                    id = self.responseId;
                }
                if id is string {
                    chunk.id = id;
                }
                return self.modelStream.emit(chunk);
            }
            if wireEvent.'type == "message_stop" {
                return self.modelStream.finish();
            }
        }
    }

    public isolated function close() returns ai:Error? {
        return self.modelStream.close();
    }
}

# Iterator that converts a streamed OpenAI-compatible Server-Sent Event stream (used by the
# Mistral `:streamRawPredict` endpoint and the open-models `openapi/chat/completions` endpoint)
# into a stream of normalized `ai:ChatMessageChunk` values. Each `data:` line is parsed into the
# wire chunk and mapped via `toAiChunkOpenAiCompat`, which returns `()` for a chunk that carries
# nothing for the caller. A chunk with a finish reason marks the answer complete, and the
# `[DONE]` sentinel ends the stream.
class OpenAiCompatChunkIterator {
    private final ModelStream modelStream;

    isolated function init(ModelStream modelStream) {
        self.modelStream = modelStream;
    }

    public isolated function next() returns record {|ai:ChatMessageChunk value;|}|ai:Error? {
        while true {
            string|ai:Error? data = self.modelStream.nextData();
            if data !is string {
                return data;
            }
            if data == "[DONE]" {
                self.modelStream.markCompleted();
                return self.modelStream.finish();
            }
            json|error payload = data.fromJsonString();
            if payload is error {
                return self.modelStream.failWith(error ai:LlmInvalidResponseError(
                        "Invalid or malformed chunk received from the model", payload));
            }
            string? errorMessage = extractStreamErrorFrame(payload);
            if errorMessage is string {
                return self.modelStream.failWith(
                        error ai:LlmError(string `Error received mid-stream from the model: ${errorMessage}`));
            }
            MistralStreamChunk|error wireChunk = payload.cloneWithType();
            if wireChunk is error {
                return self.modelStream.failWith(error ai:LlmInvalidResponseError(
                        "Unexpected chunk shape received from the model", wireChunk));
            }
            // A chunk may carry usage alongside a finish reason, or alone (the final usage-only
            // chunk on the open-models endpoint), so this runs for every chunk.
            MistralUsage? usage = wireChunk.usage;
            if usage is MistralUsage {
                self.modelStream.addUsage(usage.prompt_tokens, usage.completion_tokens);
            }
            if hasOpenAiCompatFinishReason(wireChunk) {
                self.modelStream.markCompleted();
            }
            ai:ChatMessageChunk? chunk = toAiChunkOpenAiCompat(wireChunk);
            if chunk is () {
                continue;
            }
            return self.modelStream.emit(chunk);
        }
    }

    public isolated function close() returns ai:Error? {
        return self.modelStream.close();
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
