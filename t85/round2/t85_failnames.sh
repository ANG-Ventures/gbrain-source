#!/bin/bash
# t_85e7b5f0: pull failed-job logs of a run and extract failing test names. usage: t85_failnames.sh <run> <outdir>
set -u
R=$1; O=$2; mkdir -p "$O"
gh api "repos/ANG-Ventures/gbrain-source/actions/runs/$R/jobs?per_page=100" --paginate \
  --jq '.jobs[]|select(.conclusion=="failure" or .conclusion=="cancelled" or .conclusion=="timed_out")|"\(.id)\t\(.conclusion)\t\(.name)"' > "$O/jobs.tsv"
while IFS=$'\t' read -r id concl name; do
  f="$O/$id.log"
  [ -s "$f" ] || gh api --allow-escape-sequences "repos/ANG-Ventures/gbrain-source/actions/jobs/$id/logs" | sed -E "s/\x1b\[[0-9;]*m//g" > "$f" 2>/dev/null
  # bun prints "(fail) <describe> > <test>"; also catch error-annotated step failures
  grep -oE '\(fail\) .*' "$f" | sed -E 's/ \[[0-9.]+ ?m?s\]$//' | sort -u | sed "s|^|$name\t|" >> "$O/fails.tsv"
  grep -E '##\[error\]' "$f" | sed -E 's/^[^ ]+ //' | head -5 | sed "s|^|$name\tERR |" >> "$O/errs.tsv"
done < "$O/jobs.tsv"
wc -l "$O"/jobs.tsv "$O"/fails.tsv "$O"/errs.tsv
