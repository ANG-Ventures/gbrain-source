---
kind: fix
---
gbrain think is now an error when a model is configured but none answered: a refused call (for example a retired model id), a failed call, an unusable configured model or an empty reply. The MCP think tool returns isError with code unavailable and the CLI exits non-zero; the message names the model, the HTTP status and the provider's error code. Before, these came back as a successful result with a stub answer. The failed call is counted in chat_usage_log under a phase such as think:failed:400:model_retired. A brain with no model key still returns the gathered evidence, and the synthesize verb keeps its extractive fallback.
