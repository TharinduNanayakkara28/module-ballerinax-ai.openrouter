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
import ballerina/test;

const SSE_BASE_URL = "http://localhost:8082/sse";

isolated function streamingProvider(string scenario) returns ModelProvider|ai:Error =>
    new (API_KEY, "openai/gpt-5", string `${SSE_BASE_URL}/${scenario}`);

// Collects the text of a chunk stream, so a test asserts on the assembled answer rather
// than on chunk bookkeeping.
isolated function collectContent(stream<ai:ChatMessageChunk, ai:Error?> chunks) returns string|ai:Error {
    string content = "";
    while true {
        record {|ai:ChatMessageChunk value;|}|ai:Error? next = chunks.next();
        if next is () {
            return content;
        }
        if next is ai:Error {
            return next;
        }
        content += next.value.content ?: "";
    }
}

@test:Config
function testChatStreamAssemblesText() returns error? {
    ModelProvider provider = check streamingProvider("text");
    stream<ai:ChatMessageChunk, ai:Error?> chunks =
        check provider->chatAsStream({role: ai:USER, content: "hi"});

    string content = "";
    ai:FinishReason? finishReason = ();
    int chunkCount = 0;

    check from ai:ChatMessageChunk chunk in chunks
        do {
            chunkCount += 1;
            content += chunk.content ?: "";
            ai:FinishReason? reason = chunk.finishReason;
            if reason is ai:FinishReason {
                finishReason = reason;
            }
        };

    test:assertEquals(content, "Hello world");
    test:assertEquals(finishReason, ai:STOP);
    test:assertEquals(chunkCount, 3, "The [DONE] sentinel and the usage-only chunk must not surface as chunks");
}

@test:Config
function testChatStreamSetsRoleOnEveryChunk() returns error? {
    ModelProvider provider = check streamingProvider("text");
    stream<ai:ChatMessageChunk, ai:Error?> chunks =
        check provider->chatAsStream({role: ai:USER, content: "hi"});

    int chunkCount = 0;
    check from ai:ChatMessageChunk chunk in chunks
        do {
            chunkCount += 1;
            test:assertEquals(chunk.role, ai:ASSISTANT, "role must be set on every chunk");
        };
    test:assertTrue(chunkCount > 1, "This scenario must stream more than one chunk");
}

@test:Config
function testChatStreamCarriesId() returns error? {
    ModelProvider provider = check streamingProvider("text");
    stream<ai:ChatMessageChunk, ai:Error?> chunks =
        check provider->chatAsStream({role: ai:USER, content: "hi"});
    record {|ai:ChatMessageChunk value;|}|ai:Error? first = chunks.next();
    if first !is record {|ai:ChatMessageChunk value;|} {
        test:assertFail("Expected a first chunk");
    }
    test:assertEquals(first.value?.id, "gen-1");
    test:assertEquals(first.value.role, ai:ASSISTANT);
    check chunks.close();
}

// Regression test for the leaner envelopes some upstream providers send: only `choices`
// is guaranteed, so requiring `id`/`object`/`created`/`model` would drop the whole chunk.
@test:Config
function testChatStreamAcceptsMinimalEnvelope() returns error? {
    ModelProvider provider = check streamingProvider("minimal");
    stream<ai:ChatMessageChunk, ai:Error?> chunks =
        check provider->chatAsStream({role: ai:USER, content: "hi"});
    test:assertEquals(check collectContent(chunks), "Lean envelope");
}

@test:Config
function testChatStreamAccumulatesToolCallFragments() returns error? {
    ModelProvider provider = check streamingProvider("tools");
    stream<ai:ChatMessageChunk, ai:Error?> chunks =
        check provider->chatAsStream({role: ai:USER, content: "hi"});

    map<string> names = {};
    map<string> arguments = {};
    map<string> ids = {};
    ai:FinishReason? finishReason = ();

    check from ai:ChatMessageChunk chunk in chunks
        do {
            test:assertEquals(chunk.role, ai:ASSISTANT, "role must be set on every chunk");
            ai:FinishReason? reason = chunk.finishReason;
            if reason is ai:FinishReason {
                finishReason = reason;
            }
            ai:ToolCallChunk[]? toolCalls = chunk.toolCalls;
            if toolCalls is ai:ToolCallChunk[] {
                foreach ai:ToolCallChunk toolCall in toolCalls {
                    string key = toolCall.index.toString();
                    string? id = toolCall?.id;
                    if id is string {
                        ids[key] = id;
                    }
                    string? name = toolCall?.name;
                    if name is string {
                        names[key] = name;
                    }
                    arguments[key] = (arguments[key] ?: "") + (toolCall?.arguments ?: "");
                }
            }
        };

    test:assertEquals(finishReason, ai:TOOL_CALLS);
    test:assertEquals(ids, {"0": "call_a", "1": "call_b"});
    test:assertEquals(names, {"0": "getWeather", "1": "getTime"});
    // Fragments of call 0 arrive either side of call 1, so they must be correlated by index.
    test:assertEquals(arguments, {"0": string `{"city":"Colombo"}`, "1": "{}"});
}

@test:Config
function testChatStreamExposesReasoning() returns error? {
    ModelProvider provider = check streamingProvider("reasoning");
    stream<ai:ChatMessageChunk, ai:Error?> chunks =
        check provider->chatAsStream({role: ai:USER, content: "What is 6 times 7?"});

    string reasoning = "";
    string content = "";
    check from ai:ChatMessageChunk chunk in chunks
        do {
            reasoning += chunk.reasoning ?: "";
            content += chunk.content ?: "";
        };

    test:assertEquals(reasoning, "Let me think about it");
    test:assertEquals(content, "42");
}

// OpenRouter normalizes upstream failures to a finish reason of "error", which is outside
// the `ai:FinishReason` set; it must map to `()` rather than failing the stream. A chunk
// whose only content is that unrecognized reason carries nothing mappable at all, so it is
// skipped entirely rather than surfacing as an empty chunk.
@test:Config
function testChatStreamMapsUnknownFinishReasonToNil() returns error? {
    ModelProvider provider = check streamingProvider("unknownfinish");
    stream<ai:ChatMessageChunk, ai:Error?> chunks =
        check provider->chatAsStream({role: ai:USER, content: "hi"});

    string content = "";
    check from ai:ChatMessageChunk chunk in chunks
        do {
            content += chunk.content ?: "";
            test:assertEquals(chunk.finishReason, (), "An unrecognized finish reason must map to ()");
        };
    test:assertEquals(content, "Partial");
}

// A choice with no `delta` or no `index` and a usage chunk with only a total are well-formed, and none of them may
// end the stream: the content is fine even when a non-essential field is not there.
// An event stream that serves the given events and records whether it was closed, which is what returns the
// underlying connection to the pool.
isolated class RecordingEventStream {
    private final readonly & http:SseEvent[] events;
    private int position = 0;
    private boolean closed = false;

    isolated function init(http:SseEvent[] events) {
        self.events = events.cloneReadOnly();
    }

    public isolated function next() returns record {|http:SseEvent value;|}|error? {
        lock {
            if self.position < self.events.length() {
                int index = self.position;
                self.position += 1;
                return {value: self.events[index].clone()};
            }
        }
        return ();
    }

    public isolated function close() returns error? {
        lock {
            self.closed = true;
        }
    }

    isolated function wasClosed() returns boolean {
        lock {
            return self.closed;
        }
    }
}

// The response ends at `[DONE]` (or at an error), but its connection is only returned to the pool once the body is
// closed, and a caller that reads to the end never calls `close()`: the stream must release it by itself.
@test:Config
function testConnectionIsReleasedWhenTheStreamEnds() returns error? {
    foreach http:SseEvent[] events in [
        [{data: chatChunk(string `{"role":"assistant","content":"Hi"}`)}, {data: chatChunkWithFinishReason("stop")},
            {data: "[DONE]"}],
        [{data: chatChunk(string `{"role":"assistant","content":"Hi"}`)}, {data: "{not json"}],
        [{data: chatChunk(string `{"role":"assistant","content":"Hi"}`)}]
    ] {
        RecordingEventStream recording = new (events);
        stream<http:SseEvent, error?> sse = new (recording);
        final observe:ChatSpan span = observe:createChatSpan("openai/gpt-5");
        OpenRouterChunkIterator iterator = new (sse, span, isolated function(error? err) {
            span.close(err);
        });
        while true {
            record {|ai:ChatMessageChunk value;|}|ai:Error? next = iterator.next();
            if next is () || next is ai:Error {
                break;
            }
        }
        test:assertTrue(recording.wasClosed(), "The connection must be released once the stream has ended");
        // Closing afterwards is still fine.
        test:assertEquals(iterator.close(), ());
    }
}

// Drains a chunk stream, keeping the text that arrived and the error that ended it, if any.
isolated function drainTextAndError(stream<ai:ChatMessageChunk, ai:Error?> chunks) returns [string, ai:Error?] {
    string text = "";
    while true {
        record {|ai:ChatMessageChunk value;|}|ai:Error? next = chunks.next();
        if next is () {
            return [text, ()];
        }
        if next is ai:Error {
            return [text, next];
        }
        text += next.value.content ?: "";
    }
}

// A stream that ends with neither a finish reason nor `[DONE]` was cut short, so it must not be handed to the
// caller as a normal completion; the text that did arrive is still delivered first.
@test:Config
function testChatStreamTruncatedStreamIsAnError() returns error? {
    ModelProvider provider = check streamingProvider("truncated");
    stream<ai:ChatMessageChunk, ai:Error?> chunks =
        check provider->chatAsStream({role: ai:USER, content: "hi"});
    [string, ai:Error?] [text, failure] = drainTextAndError(chunks);

    test:assertEquals(text, "Partial", "The text received before the cut-off must still be delivered");
    test:assertTrue(failure is ai:LlmInvalidResponseError, "A truncated stream must fail, not look complete");
    test:assertTrue((<ai:Error>failure).message().includes("ended before the response was complete"),
            string `Unexpected message: ${(<ai:Error>failure).message()}`);
}

@test:Config
function testGenerateAsStreamTruncatedStreamIsAnError() returns error? {
    ModelProvider provider = check streamingProvider("truncated");
    stream<string, ai:Error?> textStream = check provider->generateAsStream(`hi`);
    string[] fragments = [];
    ai:Error? failure = ();
    while true {
        record {|string value;|}|ai:Error? next = textStream.next();
        if next is () {
            break;
        }
        if next is ai:Error {
            failure = next;
            break;
        }
        fragments.push(next.value);
    }
    test:assertEquals(fragments, ["Partial"]);
    test:assertTrue(failure is ai:Error, "The truncation must be reported after the partial text");
}

// A finish reason without the `[DONE]` sentinel is a complete response, not a truncated one.
@test:Config
function testChatStreamCompletesWithFinishReasonAndNoDoneSentinel() returns error? {
    ModelProvider provider = check streamingProvider("nodone");
    stream<ai:ChatMessageChunk, ai:Error?> chunks =
        check provider->chatAsStream({role: ai:USER, content: "hi"});
    [string, ai:Error?] [text, failure] = drainTextAndError(chunks);

    test:assertEquals(text, "Hello");
    test:assertEquals(failure, ());
}

// A plain-text frame must be reported with the text the server sent, not with the JSON parser's internal error
// name, and with the reason in the message: a query expression over the stream surfaces an error's cause.
@test:Config
function testChatStreamPlainTextFrameReportsThePayload() returns error? {
    ModelProvider provider = check streamingProvider("plaintext");
    stream<ai:ChatMessageChunk, ai:Error?> chunks =
        check provider->chatAsStream({role: ai:USER, content: "hi"});
    [string, ai:Error?] [_, failure] = drainTextAndError(chunks);

    test:assertTrue(failure is ai:LlmInvalidResponseError, "A non-JSON frame is an invalid response");
    string message = (<ai:Error>failure).message();
    test:assertTrue(message.includes(PLAIN_TEXT_FRAME), string `The server's text must be in the message: ${message}`);
    test:assertFalse(message.includes("FromJsonStringError"), string `The parser's error name leaked: ${message}`);
    test:assertTrue((<ai:Error>failure).cause() is (), "The reason belongs in the message, not in a cause");
}

@test:Config
function testChatStreamMalformedFrameMessageShowsThePayload() returns error? {
    ModelProvider provider = check streamingProvider("malformed");
    stream<ai:ChatMessageChunk, ai:Error?> chunks =
        check provider->chatAsStream({role: ai:USER, content: "hi"});
    [string, ai:Error?] [_, failure] = drainTextAndError(chunks);

    string message = (<ai:Error>failure).message();
    test:assertTrue(message.includes("{not json"), string `The payload must be in the message: ${message}`);
    test:assertFalse(message.includes("FromJsonStringError"), string `The parser's error name leaked: ${message}`);
}

@test:Config
function testChatStreamToleratesLeanFrames() returns error? {
    ModelProvider provider = check streamingProvider("lean");
    stream<ai:ChatMessageChunk, ai:Error?> chunks =
        check provider->chatAsStream({role: ai:USER, content: "hi"});

    string content = "";
    ai:FinishReason? finishReason = ();
    check from ai:ChatMessageChunk chunk in chunks
        do {
            content += chunk.content ?: "";
            finishReason = chunk.finishReason ?: finishReason;
        };
    test:assertEquals(content, "Hello world");
    test:assertEquals(finishReason, ai:STOP);
}

// Explicit JSON `null` in fields that are absent elsewhere (the envelope id, the role, the id / type / name of a
// continuation fragment) is well-formed, and a fragment with no `index` is numbered by its position.
@test:Config
function testChatStreamToleratesExplicitNullFields() returns error? {
    ModelProvider provider = check streamingProvider("nulls");
    stream<ai:ChatMessageChunk, ai:Error?> chunks =
        check provider->chatAsStream({role: ai:USER, content: "hi"});

    string arguments = "";
    string? name = ();
    string? id = ();
    ai:FinishReason? finishReason = ();
    check from ai:ChatMessageChunk chunk in chunks
        do {
            foreach ai:ToolCallChunk toolCall in chunk.toolCalls ?: [] {
                test:assertEquals(toolCall.index, 0, "A fragment with no index is numbered by its position");
                arguments += toolCall.arguments ?: "";
                name = toolCall.name ?: name;
                id = toolCall.id ?: id;
            }
            finishReason = chunk.finishReason ?: finishReason;
        };
    test:assertEquals(arguments, "{\"city\":\"Paris\"}");
    test:assertEquals(name, "getWeather");
    test:assertEquals(id, "call_a");
    test:assertEquals(finishReason, ai:TOOL_CALLS);
}

// OpenRouter reports an upstream provider failing part-way as a finish reason of "error". The answer is incomplete,
// and mapping it to "no finish reason" would hand the caller a truncated answer that looks complete, so it ends the
// stream with an error. The text streamed before it is still delivered.
@test:Config
function testChatStreamReportsAnErrorFinishReasonAsAnError() returns error? {
    ModelProvider provider = check streamingProvider("finisherror");
    stream<ai:ChatMessageChunk, ai:Error?> chunks =
        check provider->chatAsStream({role: ai:USER, content: "hi"});
    [string, ai:Error?] [text, failure] = drainTextAndError(chunks);

    test:assertEquals(text, "Partial");
    test:assertTrue(failure is ai:LlmConnectionError, "A provider failure must not look like a normal finish");
    test:assertTrue((<ai:Error>failure).message().includes("finish_reason: error"),
            string `Unexpected message: ${(<ai:Error>failure).message()}`);
}

// When the frame also carries an `error` object, the provider's own message is what the caller sees.
@test:Config
function testChatStreamReportsTheProvidersMessageForAnErrorFinishReason() returns error? {
    ModelProvider provider = check streamingProvider("finisherrordetail");
    stream<ai:ChatMessageChunk, ai:Error?> chunks =
        check provider->chatAsStream({role: ai:USER, content: "hi"});
    [string, ai:Error?] [text, failure] = drainTextAndError(chunks);

    test:assertEquals(text, "Partial");
    test:assertTrue(failure is ai:Error);
    test:assertTrue((<ai:Error>failure).message().includes("Provider disconnected unexpectedly"),
            string `Unexpected message: ${(<ai:Error>failure).message()}`);
}

@test:Config
function testGenerateAsStreamReportsAnErrorFinishReasonAsAnError() returns error? {
    ModelProvider provider = check streamingProvider("finisherror");
    stream<string, ai:Error?> textStream = check provider->generateAsStream(`hi`);
    string[] fragments = [];
    ai:Error? failure = ();
    while true {
        record {|string value;|}|ai:Error? next = textStream.next();
        if next is () {
            break;
        }
        if next is ai:Error {
            failure = next;
            break;
        }
        fragments.push(next.value);
    }
    test:assertEquals(fragments, ["Partial"]);
    test:assertTrue(failure is ai:LlmConnectionError, "A partial answer must be reported as incomplete");
}

// Only the first fragment of a tool call carries its id and name. An upstream provider that sends an empty string on
// the rest must not overwrite them when the fragments are accumulated: an empty `tool_call_id` makes the next
// request fail.
@test:Config
function testChatStreamIgnoresEmptyToolCallIdsAndNames() returns error? {
    ModelProvider provider = check streamingProvider("emptyids");
    stream<ai:ChatMessageChunk, ai:Error?> chunks =
        check provider->chatAsStream({role: ai:USER, content: "hi"});

    string id = "";
    string name = "";
    string arguments = "";
    check from ai:ChatMessageChunk chunk in chunks
        do {
            foreach ai:ToolCallChunk toolCall in chunk.toolCalls ?: [] {
                // The accumulation a consumer does: the latest value wins.
                id = toolCall.id ?: id;
                name = toolCall.name ?: name;
                arguments += toolCall.arguments ?: "";
            }
        };
    test:assertEquals(id, "call_a");
    test:assertEquals(name, "getWeather");
    test:assertEquals(arguments, "{\"city\":\"Paris\"}");
}

// A model that still streams the deprecated single `function_call` must not end with a tool-calls finish reason and
// no tool call to run: `chat` handles the same response, so the stream does too.
@test:Config
function testChatStreamMapsTheLegacyFunctionCall() returns error? {
    ModelProvider provider = check streamingProvider("legacyfunction");
    stream<ai:ChatMessageChunk, ai:Error?> chunks =
        check provider->chatAsStream({role: ai:USER, content: "hi"});

    string name = "";
    string arguments = "";
    ai:FinishReason? finishReason = ();
    check from ai:ChatMessageChunk chunk in chunks
        do {
            foreach ai:ToolCallChunk toolCall in chunk.toolCalls ?: [] {
                test:assertEquals(toolCall.index, 0, "The legacy function call is the one call at index 0");
                name = toolCall.name ?: name;
                arguments += toolCall.arguments ?: "";
            }
            finishReason = chunk.finishReason ?: finishReason;
        };
    test:assertEquals(name, "getWeather");
    test:assertEquals(arguments, "{\"city\":\"Paris\"}");
    test:assertEquals(finishReason, ai:TOOL_CALLS);
}

@test:Config
function testChatStreamSkipsKeepAliveFrames() returns error? {
    ModelProvider provider = check streamingProvider("keepalive");
    stream<ai:ChatMessageChunk, ai:Error?> chunks =
        check provider->chatAsStream({role: ai:USER, content: "hi"});
    test:assertEquals(check collectContent(chunks), "After keep-alive");
}

// A generation cut short must surface as an error. Skipping the error frame would hand the
// caller "Partial" as though it were the whole answer.
@test:Config
function testChatStreamSurfacesMidStreamError() returns error? {
    ModelProvider provider = check streamingProvider("midstreamerror");
    stream<ai:ChatMessageChunk, ai:Error?> chunks =
        check provider->chatAsStream({role: ai:USER, content: "hi"});

    string|ai:Error content = collectContent(chunks);
    if content !is ai:Error {
        test:assertFail(string `Expected a mid-stream error, got "${content}"`);
    }
    test:assertTrue(content.message().includes("Rate limit exceeded"),
            string `Expected the upstream message, got "${content.message()}"`);
}

@test:Config
function testChatStreamSurfacesMalformedFrame() returns error? {
    ModelProvider provider = check streamingProvider("malformed");
    stream<ai:ChatMessageChunk, ai:Error?> chunks =
        check provider->chatAsStream({role: ai:USER, content: "hi"});

    string|ai:Error content = collectContent(chunks);
    if content !is ai:Error {
        test:assertFail(string `Expected a malformed-frame error, got "${content}"`);
    }
    test:assertTrue(content is ai:LlmInvalidResponseError,
            "A malformed frame must surface as an ai:LlmInvalidResponseError");
}

// The status code must be read before the SSE stream is opened, or OpenRouter's own message
// is lost and the caller sees only that the stream could not be opened.
@test:Config
function testChatStreamReportsUnauthorized() returns error? {
    ModelProvider provider = check streamingProvider("unauthorized");
    stream<ai:ChatMessageChunk, ai:Error?>|ai:Error chunks =
        provider->chatAsStream({role: ai:USER, content: "hi"});
    if chunks !is ai:Error {
        test:assertFail("Expected a 401 to fail the request");
    }
    test:assertTrue(chunks is ai:LlmConnectionError, "A connection failure must surface as an ai:LlmConnectionError");
    test:assertTrue(chunks.message().includes("401"), chunks.message());
    test:assertTrue(chunks.message().includes("No auth credentials found"), chunks.message());
}

@test:Config
function testChatStreamReportsInsufficientCredits() returns error? {
    ModelProvider provider = check streamingProvider("insufficientcredits");
    stream<ai:ChatMessageChunk, ai:Error?>|ai:Error chunks =
        provider->chatAsStream({role: ai:USER, content: "hi"});
    if chunks !is ai:Error {
        test:assertFail("Expected a 402 to fail the request");
    }
    test:assertTrue(chunks.message().includes("Insufficient credits"), chunks.message());
}

@test:Config
function testChatStreamReportsPlainTextErrorBody() returns error? {
    ModelProvider provider = check streamingProvider("plaintexterror");
    stream<ai:ChatMessageChunk, ai:Error?>|ai:Error chunks =
        provider->chatAsStream({role: ai:USER, content: "hi"});
    if chunks !is ai:Error {
        test:assertFail("Expected a 502 to fail the request");
    }
    test:assertTrue(chunks.message().includes("upstream provider unavailable"), chunks.message());
}

@test:Config
function testChatStreamSendsAttributionHeaders() returns error? {
    ModelProvider provider = check new (API_KEY, "openai/gpt-5", string `${SSE_BASE_URL}/attribution`,
            siteUrl = "https://example.com", siteName = "Example App");
    stream<ai:ChatMessageChunk, ai:Error?> chunks =
        check provider->chatAsStream({role: ai:USER, content: "hi"});
    _ = check collectContent(chunks);
}

@test:Config
function testGenerateAsStreamYieldsTextFragments() returns error? {
    ModelProvider provider = check streamingProvider("text");
    stream<string, ai:Error?> fragments = check provider->generateAsStream(`Say hello`);

    string[] collected = [];
    check from string fragment in fragments
        do {
            collected.push(fragment);
        };

    // Only non-empty content fragments are yielded; the finish-reason and usage-only
    // chunks carry no text and must be skipped rather than emitted as "".
    test:assertEquals(collected, ["Hello", " world"]);
}

// The stream is closable part-way through, which is what an early `break` in a consumer does.
@test:Config
function testChatStreamCloseIsIdempotent() returns error? {
    ModelProvider provider = check streamingProvider("text");
    stream<ai:ChatMessageChunk, ai:Error?> chunks =
        check provider->chatAsStream({role: ai:USER, content: "hi"});
    record {|ai:ChatMessageChunk value;|}|ai:Error? first = chunks.next();
    test:assertTrue(first is record {|ai:ChatMessageChunk value;|});
    check chunks.close();
    check chunks.close();
}
