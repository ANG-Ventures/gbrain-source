<!-- behavior-change: think_no_answer_is_error -->
**`gbrain think` now fails when no model answered, instead of returning a stub as a success.**

### Fixed
- When a model is configured and the call is refused, fails or comes back empty, the `think` tool returns an error and the CLI exits non-zero. The error names the model, the HTTP status and the provider's error code (`HTTP 400 model_retired`) and carries no provider message or prompt text, and `mcp_request_log` records the call as `error`. Before, a refused call came back as a "(no LLM available ...)" answer and was logged as a success.
- Each failed think call leaves one zero-token row in `chat_usage_log` with the phase `think:failed:<status>:<code>`, so the `get_usage` op and `phase LIKE '%:failed:%'` count it.
- A brain with no model key is unchanged: `think` still returns the gathered evidence and says no model is available.
