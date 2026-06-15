#!/usr/bin/env bash
# Esegue i test RSpec per cartella: una cartella alla volta, un solo processo (M2-friendly).
#
# Uso:
#   ./script/run_specs_by_folder.sh              # tutte le cartelle (ordine: dalle più veloci)
#   ./script/run_specs_by_folder.sh models       # solo spec/models (accetta anche spec/models)
#
# Variabili d'ambiente:
#   SKIP_DB_PREPARE=1  — salta db:create e db:test:prepare all'avvio
#
# Output in tmp/rspec_run_<timestamp>/:
#   <folder>.log   — log completo per cartella (+ in cima i 10 test più lenti)
#   resume.txt     — riepilogo per cartella e 10 test più lenti globali
#   failures/      — solo se ci sono errori: un file per cartella con soli failures/errori
#
set -e
set -o pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

# Pulizia run precedenti
if [[ -d "tmp" ]]; then
  for old in tmp/rspec_run_*; do
    [[ -d "$old" ]] && rm -rf "$old"
  done
fi

TIMESTAMP=$(date +%Y%m%d_%H%M%S)
RUN_DIR="tmp/rspec_run_${TIMESTAMP}"
RESUME_FILE="${RUN_DIR}/resume.txt"
FAILURES_DIR="${RUN_DIR}/failures"
GLOBAL_SLOWEST_TSV="${RUN_DIR}/global_slowest.tsv"
mkdir -p "$RUN_DIR"
# Rimuovi sempre i file temporanei .slow_* (anche su Ctrl+C o errore)
trap "rm -f \"${RUN_DIR}\"/.slow_* 2>/dev/null" EXIT

# Prepara il database di test (fallisce in caso di errore)
if [[ -z "${SKIP_DB_PREPARE:-}" ]]; then
  echo "Preparazione database di test..."
  RAILS_ENV=test bundle exec rails db:create
  RAILS_ENV=test bundle exec rails db:test:prepare
  echo ""
fi

# Specificare qui le cartelle da testare
ALL_SPEC_FOLDERS=(spec/controllers spec/views spec/models)

if [[ -n "${1:-}" ]]; then
  folder_arg="$1"
  [[ "$folder_arg" == spec/* ]] || folder_arg="spec/${folder_arg}"
  if [[ ! -d "$folder_arg" ]]; then
    echo "Cartella non trovata: $folder_arg" >&2
    exit 1
  fi
  SPEC_FOLDERS=("$folder_arg")
else
  SPEC_FOLDERS=("${ALL_SPEC_FOLDERS[@]}")
fi

# Header resume
printf "RSpec — %s\nLog: %s\nResume: cat %s\n\n" \
  "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$RUN_DIR" "$RESUME_FILE" > "$RESUME_FILE"

PASSED=()
FAILED=()

parse_log() {
  local logfile="$1"
  local total=0 failures=0
  if [[ -f "$logfile" ]]; then
    local line
    line=$(grep -oE '[0-9]+ examples?, [0-9]+ failures?' "$logfile" 2>/dev/null | tail -1 || true)
    if [[ -n "$line" ]]; then
      total=$(echo "$line" | sed -nE 's/^([0-9]+) examples?, ([0-9]+) failures?/\1/p')
      failures=$(echo "$line" | sed -nE 's/^([0-9]+) examples?, ([0-9]+) failures?/\2/p')
      [[ -z "$total" ]] && total=0
      [[ -z "$failures" ]] && failures=0
    fi
  fi
  printf '%s\t%s\n' "$total" "$failures"
}

extract_failures() {
  [[ -f "$1" ]] || return
  awk '/^Failures:/{p=1; next} /^Finished in [0-9]/{p=0} p' "$1"
}

has_errors_in_log() {
  [[ -f "$1" ]] && grep -qE 'An error occurred|error[s]? occurred outside of examples' "$1" 2>/dev/null
}

extract_errors() {
  [[ -f "$1" ]] || return
  awk '/An error occurred/{p=1} p{print} /No examples found\.?$|^Finished in [0-9]|^Top [0-9]+ slowest/{if(p){print; p=0}; next} /^Randomized with seed/{p=0}' "$1"
}

extract_slowest_from_log() {
  local logfile="$1"
  local out="$2"
  [[ -f "$logfile" ]] || return
  # Strip ANSI codes (RSpec --profile boldens time/seconds) so grep trova "X.XX seconds ./path"
  sed $'s/\033\\[[0-9;]*m//g' "$logfile" 2>/dev/null | \
    grep -oE '[0-9]+\.[0-9]+ seconds \./[^[:space:]]+' | \
    sed -E 's/^([0-9.]+) seconds (\.\/.*)/\1\t\2/' | LC_NUMERIC=C sort -t$'\t' -k1 -rn > "$out" || true
}

for folder in "${SPEC_FOLDERS[@]}"; do
  [[ -d "$folder" ]] || continue
  count=$(find "$folder" -name '*_spec.rb' 2>/dev/null | wc -l | tr -d ' ')
  [[ "$count" -gt 0 ]] || continue

  folder_key="${folder#spec/}"
  folder_key="${folder_key//\//_}"
  logfile="${RUN_DIR}/${folder_key}.log"

  echo "------------------"
  echo "$folder"

  start_sec=$(date +%s)
  bundle exec rspec "$folder" --format progress --profile 10 2>&1 | tee "$logfile" || true
  rspec_exit=${PIPESTATUS[0]}
  end_sec=$(date +%s)

  # Classifica slowest per cartella + global_slowest
  # File temporaneo (come nello script originale): usato e subito rimosso con rm -f sotto
  fragment="${RUN_DIR}/.slow_${folder_key}"
  extract_slowest_from_log "$logfile" "$fragment"
  if [[ -s "$fragment" ]]; then
    ( echo "TEST PIU LENTI (questa cartella):"
      head -10 "$fragment" | LC_NUMERIC=C awk -F'\t' '{ printf "  %.2fs  %s\n", $1+0, $2 }'
      echo ""
      cat "$logfile"
    ) > "${logfile}.tmp" && mv "${logfile}.tmp" "$logfile"
    head -20 "$fragment" >> "$GLOBAL_SLOWEST_TSV"
  fi
  rm -f "$fragment"

  elapsed=$((end_sec - start_sec))
  IFS=$'\t' read -r total failures <<< "$(parse_log "$logfile")"
  total=${total:-0}
  failures=${failures:-0}
  passed=$((total - failures))
  # Cartella fallita se nel log ci sono fallimenti; altrimenti passata (anche con exit != 0 per at_exit tipo sunspot)
  if [[ "$failures" -gt 0 ]]; then
    FAILED+=("$folder")
  else
    PASSED+=("$folder")
  fi

  pct="—"
  if [[ -n "$total" && "$total" -gt 0 ]]; then
    pct=$(awk -v p="$passed" -v t="$total" 'BEGIN { printf "%.1f", (t>0 ? 100*p/t : 0) }')
  fi

  {
    echo "=== $folder_key ==="
    echo "  Tempo:       ${elapsed}s"
    echo "  Totali:      $total"
    echo "  Passati:     $passed"
    echo "  Falliti:     $failures"
    echo "  Percentuale: ${pct}%"
    echo ""
  } >> "$RESUME_FILE"

  if [[ -n "$failures" && "$failures" -gt 0 ]] || has_errors_in_log "$logfile"; then
    mkdir -p "$FAILURES_DIR"
    {
      if [[ -n "$failures" && "$failures" -gt 0 ]]; then
        echo "========== FALLIMENTI - failed examples =========="
        echo ""
        extract_failures "$logfile"
        echo ""
      fi
      if has_errors_in_log "$logfile"; then
        echo "========== ERRORI - load / outside of examples =========="
        echo ""
        extract_errors "$logfile"
      fi
    } > "${FAILURES_DIR}/${folder_key}.txt"
  fi

  echo "  Totali: $total  Passati: $passed  Falliti: $failures  ${elapsed}s"
  echo "------------------"
  echo ""
done

# Classifica globale: top 10 test più lenti
if [[ -f "$GLOBAL_SLOWEST_TSV" ]] && [[ -s "$GLOBAL_SLOWEST_TSV" ]]; then
  {
    echo ""
    echo "=== 10 TEST PIU LENTI ==="
    LC_NUMERIC=C sort -t$'\t' -k1 -rn "$GLOBAL_SLOWEST_TSV" | head -10 | LC_NUMERIC=C awk -F'\t' '{ printf "  %.2fs  %s\n", $1+0, $2 }'
    echo ""
  } >> "$RESUME_FILE"
fi

# Riepilogo finale
{
  echo "========== RIEPILOGO FINALE =========="
  echo "Passate: ${#PASSED[@]}"
  echo "Fallite: ${#FAILED[@]}"
  if [[ ${#FAILED[@]} -gt 0 ]]; then
    echo ""
    echo "Cartelle fallite:"
    for f in "${FAILED[@]}"; do echo "  - $f"; done
  fi
  echo ""
  echo "Finished at $(date -u +%Y-%m-%dT%H:%M:%SZ)"
} >> "$RESUME_FILE"

echo ""
echo "Log directory: $RUN_DIR"
echo "Resume: cat $RESUME_FILE"
if [[ -d "$FAILURES_DIR" ]]; then
  echo "Failures: $FAILURES_DIR"
else
  echo "Failures: Nessun Errore"
fi
echo ""
echo "========== RIEPILOGO - da resume =========="
cat "$RESUME_FILE"
[[ ${#FAILED[@]} -eq 0 ]] || { echo "Cartelle fallite: ${FAILED[*]}"; exit 1; }
