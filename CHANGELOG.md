# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

### Added
- Workload Identity Federation: `WorkloadIdentityConfig` is accepted in the `auth` parameter of `ModelProvider` and `EmbeddingProvider`. An identity token from an external identity provider is exchanged for a short-lived access token at the Google Cloud Security Token Service, optionally followed by service account impersonation, and the access token is cached until it is about to expire.
- `ModelProvider` client class implementing `ai:ModelProvider` interface for LLM chat and structured content generation via Google Vertex AI, supporting Google Gemini models and partner models (Anthropic Claude, Mistral, Meta Llama, DeepSeek, Qwen, Kimi, MiniMax) through Vertex AI Model Garden.
- `EmbeddingProvider` client class implementing `ai:EmbeddingProvider` interface for vector embedding generation via Vertex AI embedding models.
- `ModelProvider.chatAsStream()` for streaming chat completions, routing to each publisher's streaming endpoint (Gemini `:streamGenerateContent`, Anthropic and Mistral `:streamRawPredict`, and the OpenAI-compatible open-models endpoint) and normalizing every native event format onto `ai:ChatMessageChunk`.
- `ModelProvider.generateAsStream()` for streaming generated text as `string` fragments.

### Changed
- Increased the default `maxTokens` for `ModelProvider` from 512 to 4096.
- Requires Ballerina 2201.14.0 (Java 25) and `ballerina/ai` 1.19.0. Users on earlier distributions keep resolving 1.1.0.

### Fixed
- `generate()` returns the error when a service account access token cannot be obtained, instead of sending the request without a token.
- Tool calling with Gemini 3 models: the thought signature Gemini attaches to a function call is now sent back with it. Before, every request after a tool call was rejected with HTTP 400.
- Parallel tool calls with Gemini models: the results of a turn's function calls are now sent together in one message. Before, each result went as its own message and Vertex AI rejected the request with HTTP 400.

[Unreleased]: https://github.com/ballerina-platform/module-ballerinax-ai.googleapis.vertex/compare/v1.0.0...HEAD
