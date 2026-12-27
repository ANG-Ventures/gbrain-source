**The gbrain deploy stack no longer names the revoked OpenAI key.**

### Changed
- `deploy/stack`: the `openai-key` secret reference and file are gone, so `gbrainctl render` no longer reads that
  1Password item. The server and cron containers keep reading `/run/secrets/openai-key`, which every host overlay
  fills with the embeddings door's key; the merged compose config is unchanged.
