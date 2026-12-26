**The gbrain deploy stack calls the embeddings door with its own key.**

### Changed
- `deploy/stack`: the `openai-door-key` reference names gbrain's own caller key instead of the key every program shared,
  so the door counts and prices gbrain's embedding calls by key. It takes effect on a host after `gbrainctl render` and a
  recreate of the server and cron containers.
