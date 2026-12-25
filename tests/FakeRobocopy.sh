#!/usr/bin/env bash
# Minimal robocopy stand-in for tests. It copies real files, prints
# robocopy-shaped output, and simulates unreadable files by name.
set -u

src=${1:?source}
dst=${2:?destination}
shift 2

if [[ ! -d "$src" ]]; then
  printf 'ERROR : The source directory does not exist  %s\n' "$src"
  exit 16
fi

if [[ -n "${FAKE_CONCURRENCY_FILE:-}" ]]; then
  lock="${FAKE_CONCURRENCY_FILE}.lock"
  counter="${FAKE_CONCURRENCY_FILE}.count"
  peak="${FAKE_CONCURRENCY_FILE}.peak"
  while ! mkdir "$lock" 2>/dev/null; do sleep 0.01; done
  current=$(cat "$counter" 2>/dev/null || echo 0)
  current=$((current + 1))
  echo "$current" > "$counter"
  old_peak=$(cat "$peak" 2>/dev/null || echo 0)
  if (( current > old_peak )); then echo "$current" > "$peak"; fi
  rmdir "$lock"
  trap 'while ! mkdir "$lock" 2>/dev/null; do sleep 0.01; done; c=$(cat "$counter" 2>/dev/null || echo 1); echo $((c-1)) > "$counter"; rmdir "$lock"' EXIT
fi

# Sleep after counting so two workers are guaranteed to overlap in the
# concurrency test.
sleep "${FAKE_SLEEP:-0}"

mkdir -p "$dst"
total_files=0
total_bytes=0
copied_files=0
copied_bytes=0
failed_files=0
failed_bytes=0
bad="${FAKE_BAD_SUBSTR:-__never_matches__}"

while IFS= read -r -d '' file; do
  rel=${file#"$src"/}
  size=$(stat -c%s "$file")
  total_files=$((total_files + 1))
  total_bytes=$((total_bytes + size))
  if [[ "$file" == *"$bad"* ]]; then
    failed_files=$((failed_files + 1))
    failed_bytes=$((failed_bytes + size))
    printf 'ERROR : Access is denied.  %s\n' "$file"
    continue
  fi
  mkdir -p "$dst/$(dirname "$rel")"
  cp -p "$file" "$dst/$rel"
  copied_files=$((copied_files + 1))
  copied_bytes=$((copied_bytes + size))
  printf '  New File     %s  2026/01/01 12:00:01  %s\n' "$size" "$file"
done < <(find "$src" -type f -print0)

cat <<EOF

               Total    Copied   Skipped  Mismatch    FAILED    Extras
    Dirs :         1         1         0         0         0         0
   Files : $total_files $copied_files 0 0 $failed_files 0
   Bytes : $total_bytes $copied_bytes 0 0 $failed_bytes 0
   Times :   0:00:01   0:00:01   0:00:00   0:00:00   0:00:00   0:00:00

Ended : 2026/01/01 12:00:01
EOF

if (( failed_files > 0 )); then
  exit 8
elif (( copied_files > 0 )); then
  exit 1
fi
exit 0
