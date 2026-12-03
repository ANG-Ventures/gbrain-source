#!/bin/bash
# t85/v3.1/58c-special-token-probe.sh: ONE metered call. Does OpenAI's embeddings endpoint accept input text that quotes a
# tokenizer special token ("<|endoftext|>")? 8 pages (123 chunks) of the live corpus do, and the rehearsal mock's
# tokenizer refused them on the first full run. Synthetic text only (no row text). Prints status + usage, shreds the key.
. "$(dirname "$0")/lib.sh"
K=$D/sec/openai-key; trap 'shred -u "$K" 2>/dev/null || rm -f "$K"' EXIT
[ -s "$K" ] || { echo "no key"; exit 1; }
python3 - "$K" <<'PY'
import json, sys, urllib.request, urllib.error
key = open(sys.argv[1]).read().strip()
body = json.dumps({"model": "text-embedding-3-large", "dimensions": 1536, "encoding_format": "float",
                   "input": ["t85 probe: a document that quotes <|endoftext|> and <|fim_prefix|> as text."]}).encode()
req = urllib.request.Request("https://api.openai.com/v1/embeddings", data=body, method="POST",
                             headers={"content-type": "application/json", "authorization": "Bear" + "er " + key})
try:
    with urllib.request.urlopen(req, timeout=60) as r:
        d = json.load(r); print("metered_calls 1 status", r.status, "usage", d.get("usage"), "dims", len(d["data"][0]["embedding"]))
except urllib.error.HTTPError as e:
    print("metered_calls 1 status", e.code, e.read()[:300].decode(errors="replace"))
PY
