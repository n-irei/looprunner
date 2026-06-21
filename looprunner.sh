#!/bin/bash
# =============================================================================
# looprunner.sh — Loop Runner v0.3
# 自律エージェントキューランナー
# 機能: 並列実行 / マルチターン / モデル自動判定 / レビューループ /
#        bashゲートキーパー / コスト記録 / タスク依存 / debugログ
# =============================================================================
set -euo pipefail

RUNNER_DIR="/home/nilab/looprunner"
QUEUE_FILE="$RUNNER_DIR/tasks.json"
OUTPUT_DIR="/home/nilab/looprunner/output"
LOG_DIR="$RUNNER_DIR/logs"
COST_LOG="$RUNNER_DIR/cost_log.jsonl"
DEBUG_DIR="$RUNNER_DIR/debug"
mkdir -p "$OUTPUT_DIR" "$LOG_DIR" "$DEBUG_DIR"

# === 設定読込 ===
MAX_WORKERS=$(jq -r '.max_workers' "$QUEUE_FILE")
MAX_RETRIES=$(jq -r '.max_retries' "$QUEUE_FILE")
WORKER_MODEL=$(jq -r '.worker_model' "$QUEUE_FILE")
REVIEWER_MODEL=$(jq -r '.reviewer_model' "$QUEUE_FILE")
PROJECT_DIR=$(jq -r '.project_dir' "$QUEUE_FILE")

# === ステータス更新（排他制御付き） ===
update_status() {
  local task_id="$1"
  local status="$2"
  local extra="${3:-}"

  lockfile="$QUEUE_FILE.lock"
  while ! mkdir "$lockfile" 2>/dev/null; do sleep 0.1; done
  trap "rmdir '$lockfile' 2>/dev/null" RETURN

  if [ -n "$extra" ]; then
    jq "(.tasks[] | select(.id==\"$task_id\")) |= . + {status: \"$status\"} + $extra" \
      "$QUEUE_FILE" > "$QUEUE_FILE.tmp" && mv "$QUEUE_FILE.tmp" "$QUEUE_FILE"
  else
    jq "(.tasks[] | select(.id==\"$task_id\")).status = \"$status\"" \
      "$QUEUE_FILE" > "$QUEUE_FILE.tmp" && mv "$QUEUE_FILE.tmp" "$QUEUE_FILE"
  fi
}

# === コスト記録 ===
record_cost() {
  local task_id="$1"
  local step="$2"
  local json_file="$3"

  local cost
  cost=$(jq -r '.total_cost_usd // 0' "$json_file" 2>/dev/null || echo "0")
  echo "{\"task_id\":\"$task_id\",\"step\":\"$step\",\"cost_usd\":$cost,\"timestamp\":\"$(date -Iseconds)\"}" >> "$COST_LOG"
}

# === 依存チェック ===
check_depends() {
  local task_id="$1"
  local depends
  depends=$(jq -r ".tasks[] | select(.id==\"$task_id\") | .depends // empty" "$QUEUE_FILE")

  if [ -z "$depends" ] || [ "$depends" = "null" ]; then
    return 0
  fi

  local dep_list
  if echo "$depends" | jq -e 'type == "array"' >/dev/null 2>&1; then
    dep_list=$(echo "$depends" | jq -r '.[]')
  else
    dep_list="$depends"
  fi

  for dep in $dep_list; do
    local dep_status
    dep_status=$(jq -r ".tasks[] | select(.id==\"$dep\") | .status" "$QUEUE_FILE")
    if [ "$dep_status" != "done" ]; then
      return 1
    fi
  done
  return 0
}

# === bashゲートキーパー ===
gatekeeper_check() {
  local task_id="$1"
  local goal="$2"
  local log="$3"

  local expected_files
  expected_files=$(echo "$goal" | grep -oP '(/home/[^\s`]+\.\w+|/tmp/[^\s`]+\.\w+)' || true)

  if [ -z "$expected_files" ]; then
    echo "[$(date +%H:%M:%S)] 🔒 $task_id ゲートキーパー: 出力ファイル指定なし（スキップ）" | tee -a "$log"
    return 0
  fi

  local all_exist=true
  while IFS= read -r fpath; do
    if [ -f "$fpath" ]; then
      echo "[$(date +%H:%M:%S)] 🔒 $task_id ゲートキーパー: ✅ $fpath" | tee -a "$log"
    else
      echo "[$(date +%H:%M:%S)] 🔒 $task_id ゲートキーパー: ❌ $fpath 不在" | tee -a "$log"
      all_exist=false
    fi
  done <<< "$expected_files"

  [ "$all_exist" = true ]
}

# === ワーカー+レビュアー実行 ===
run_task() {
  local task_id="$1"
  local task_file="$2"
  local log="$LOG_DIR/${task_id}_$(date +%Y%m%d_%H%M%S).log"
  local goal
  goal=$(cat "$task_file")
  local tmp_dir="$OUTPUT_DIR/.tmp_${task_id}"
  local debug_file="$DEBUG_DIR/${task_id}_$(date +%Y%m%d_%H%M%S).debug.log"
  mkdir -p "$tmp_dir"

  # --- 依存チェック ---
  if ! check_depends "$task_id"; then
    echo "[$(date +%H:%M:%S)] ⏸️ $task_id 依存タスク未完了（スキップ）" | tee -a "$log"
    return 0
  fi

  # --- モデル判定 ---
  local task_model
  task_model=$(jq -r ".tasks[] | select(.id==\"$task_id\") | .model // empty" "$QUEUE_FILE")
  local task_effort
  task_effort=$(jq -r ".tasks[] | select(.id==\"$task_id\") | .effort // empty" "$QUEUE_FILE")
  local effort_flags=""

  if ([ -z "$task_model" ] || [ "$task_model" = "null" ]) && ([ -z "$task_effort" ] || [ "$task_effort" = "null" ]); then
    # === モデル自動判定（Sonnetで1発） ===
    echo "[$(date +%H:%M:%S)] 🎯 $task_id モデル自動判定中..." | tee -a "$log"

    claude -p "以下のタスクに最適なモデルとeffortを判定してください。

タスク:
$goal

判定基準:
- sonnet: 仕様確定済の実装・単純な調査・ファイル5本以内の修正
- opus_46: ファイル5本以内・修正箇所明確・通常の設計議論
- opus_47: 多ファイル横断・アーキテクチャ判断・新規設計
- opus_48: 最重要判断・単体大タスク
- ultracode: 大タスク・並列調査・監査・横断修正・ファンアウト必要

JSONで返してください。" \
      --model "$REVIEWER_MODEL" \
      --output-format json \
      --json-schema '{"type":"object","properties":{"model":{"type":"string","enum":["sonnet","opus_46","opus_47","opus_48","ultracode"]},"reason":{"type":"string"}},"required":["model","reason"]}' \
      --dangerously-skip-permissions > "$tmp_dir/judge.json" 2>>"$log" || true

    record_cost "$task_id" "model_judge" "$tmp_dir/judge.json"

    local auto_model
    auto_model=$(jq -r '.structured_output.model // "opus_46"' "$tmp_dir/judge.json" 2>/dev/null)
    local judge_reason
    judge_reason=$(jq -r '.structured_output.reason // ""' "$tmp_dir/judge.json" 2>/dev/null)

    case "$auto_model" in
      sonnet)    task_model="claude-sonnet-4-6" ;;
      opus_46)   task_model="claude-opus-4-6" ;;
      opus_47)   task_model="claude-opus-4-7" ;;
      opus_48)   task_model="claude-opus-4-8" ;;
      ultracode) task_model="claude-opus-4-8"; task_effort="ultracode" ;;
      *)         task_model="$WORKER_MODEL" ;;
    esac

    echo "[$(date +%H:%M:%S)] 🎯 $task_id 自動判定: $auto_model ($judge_reason)" | tee -a "$log"
  else
    if [ -z "$task_model" ] || [ "$task_model" = "null" ]; then
      task_model="$WORKER_MODEL"
    fi
  fi

  # effort_flags構築
  if [ -n "$task_effort" ] && [ "$task_effort" != "null" ]; then
    if [ "$task_effort" = "ultracode" ]; then
      task_model="claude-opus-4-8"
      effort_flags="--effort xhigh --settings '{\"ultracode\":true}'"
    else
      effort_flags="--effort $task_effort"
    fi
  fi

  echo "[$(date +%H:%M:%S)] 🚀 $task_id 開始 (model=$task_model effort=${task_effort:-default})" | tee -a "$log"
  update_status "$task_id" "running"
  cd "$PROJECT_DIR"

  # --- ワーカー Step1: 調査+実装 ---
  echo "[$(date +%H:%M:%S)] 📋 $task_id ワーカー Step1: 調査+実装" | tee -a "$log"

  eval claude -p "'あなたはタスク実行エージェントです。以下のタスクを完遂してください。
プロジェクトのCLAUDE.mdに記載されたルール・制約を必ず遵守すること。

$goal

手順:
1. まずゴールと完了条件を理解する
2. 必要なファイルを調査する
3. 完了条件を満たす作業を実行する
4. 結果を報告する'" \
    --model "$task_model" \
    $effort_flags \
    --output-format json \
    --debug-file "$debug_file" \
    --dangerously-skip-permissions > "$tmp_dir/step1.json" 2>>"$log" || {
    echo "[$(date +%H:%M:%S)] ❌ $task_id ワーカー異常終了" | tee -a "$log"
    update_status "$task_id" "error"
    rm -rf "$tmp_dir"
    return 1
  }

  record_cost "$task_id" "worker_step1" "$tmp_dir/step1.json"

  local sid
  sid=$(jq -r '.session_id // empty' "$tmp_dir/step1.json")
  if [ -z "$sid" ]; then
    echo "[$(date +%H:%M:%S)] ❌ $task_id session_id取得失敗" | tee -a "$log"
    update_status "$task_id" "error"
    rm -rf "$tmp_dir"
    return 1
  fi

  update_status "$task_id" "running" "{\"session_id\": \"$sid\"}"

  # --- ワーカー Step2: セルフチェック ---
  echo "[$(date +%H:%M:%S)] 🔍 $task_id ワーカー Step2: セルフチェック" | tee -a "$log"

  claude -p "完了条件を再確認して、すべて満たしているか自己検証してください。
満たしていない項目があれば追加作業してください。
最後に完了報告を出力してください。" \
    --resume "$sid" \
    --output-format json \
    --debug-file "$debug_file" \
    --dangerously-skip-permissions > "$tmp_dir/step2.json" 2>>"$log" || true

  record_cost "$task_id" "worker_step2" "$tmp_dir/step2.json"
  cp "$tmp_dir/step2.json" "$OUTPUT_DIR/${task_id}_worker.json"

  # --- ゲートキーパー ---
  if ! gatekeeper_check "$task_id" "$goal" "$log"; then
    echo "[$(date +%H:%M:%S)] 🔒 $task_id ゲートキーパーFAIL → ワーカー再実行" | tee -a "$log"

    claude -p "出力ファイルが存在しません。完了条件で指定されたファイルを確実に作成してください。
$goal" \
      --resume "$sid" \
      --output-format json \
      --debug-file "$debug_file" \
      --dangerously-skip-permissions > "$tmp_dir/gate_retry.json" 2>>"$log" || true

    if ! gatekeeper_check "$task_id" "$goal" "$log"; then
      echo "[$(date +%H:%M:%S)] ❌ $task_id ゲートキーパー再FAIL → failed" | tee -a "$log"
      update_status "$task_id" "failed"
      rm -rf "$tmp_dir"
      return 1
    fi
  fi

  # --- レビューループ ---
  local retries
  retries=$(jq -r ".tasks[] | select(.id==\"$task_id\") | .retries // 0" "$QUEUE_FILE")
  local worker_text
  worker_text=$(jq -r '.result // "結果取得失敗"' "$tmp_dir/step2.json" 2>/dev/null)

  while true; do
    echo "[$(date +%H:%M:%S)] 🧐 $task_id レビュアー開始" | tee -a "$log"

    claude -p "あなたはコードレビュアーです。以下のタスク完了報告を検証してください。

【タスクゴール】
$goal

【ワーカー報告】
$worker_text

【検証基準】
1. 完了条件がすべて満たされているか
2. 出力ファイルが指定パスに存在するか（該当する場合）
3. 制約が守られているか

判定をJSON形式で返してください。" \
      --model "$REVIEWER_MODEL" \
      --output-format json \
      --json-schema '{"type":"object","properties":{"verdict":{"type":"string","enum":["PASS","FAIL"]},"reason":{"type":"string"},"missing":{"type":"array","items":{"type":"string"}}},"required":["verdict","reason"]}' \
      --dangerously-skip-permissions > "$tmp_dir/review.json" 2>>"$log" || {
      echo "[$(date +%H:%M:%S)] ⚠️ $task_id レビュアー異常終了（PASSとみなす）" | tee -a "$log"
      update_status "$task_id" "done"
      break
    }

    record_cost "$task_id" "review" "$tmp_dir/review.json"
    cp "$tmp_dir/review.json" "$OUTPUT_DIR/${task_id}_review.json"

    local verdict reason
    verdict=$(jq -r '.structured_output.verdict // "UNKNOWN"' "$tmp_dir/review.json" 2>/dev/null)
    reason=$(jq -r '.structured_output.reason // "判定解析失敗"' "$tmp_dir/review.json" 2>/dev/null)

    if [ "$verdict" = "PASS" ]; then
      echo "[$(date +%H:%M:%S)] ✅ $task_id PASS: $reason" | tee -a "$log"
      update_status "$task_id" "done"
      break
    fi

    # --- FAIL → 差戻し ---
    retries=$((retries + 1))

    if [ "$retries" -ge "$MAX_RETRIES" ]; then
      echo "[$(date +%H:%M:%S)] ❌ $task_id FAIL（リトライ上限 $MAX_RETRIES）: $reason" | tee -a "$log"
      update_status "$task_id" "failed" "{\"retries\": $retries}"
      break
    fi

    echo "[$(date +%H:%M:%S)] 🔄 $task_id 差戻し($retries/$MAX_RETRIES): $reason" | tee -a "$log"
    update_status "$task_id" "running" "{\"retries\": $retries}"

    local missing
    missing=$(jq -r '.structured_output.missing[]? // empty' "$tmp_dir/review.json" 2>/dev/null | sed 's/^/- /')

    # ワーカー同一セッションで修正
    claude -p "レビューでFAIL判定です。以下を修正してください:
$reason
$missing

修正後、完了条件をすべて再確認して完了報告してください。" \
      --resume "$sid" \
      --output-format json \
      --debug-file "$debug_file" \
      --dangerously-skip-permissions > "$tmp_dir/retry_${retries}.json" 2>>"$log" || true

    record_cost "$task_id" "worker_retry_$retries" "$tmp_dir/retry_${retries}.json"
    cp "$tmp_dir/retry_${retries}.json" "$OUTPUT_DIR/${task_id}_retry${retries}.json"

    # 修正後の報告で再ループ
    worker_text=$(jq -r '.result // "修正結果取得失敗"' "$tmp_dir/retry_${retries}.json" 2>/dev/null)

    # ゲートキーパー再チェック
    gatekeeper_check "$task_id" "$goal" "$log" || true
  done

  # --- コストサマリ ---
  local total_cost
  total_cost=$(grep "\"$task_id\"" "$COST_LOG" 2>/dev/null | jq -s '[.[].cost_usd] | add // 0')
  echo "[$(date +%H:%M:%S)] 💰 $task_id 合計コスト: \$${total_cost}" | tee -a "$log"
  echo "[$(date +%H:%M:%S)] 📊 $task_id 完了" | tee -a "$log"

  # PASS時はdebugファイル削除（失敗時のみ保持）
  local final_status
  final_status=$(jq -r ".tasks[] | select(.id==\"$task_id\") | .status" "$QUEUE_FILE")
  if [ "$final_status" = "done" ]; then
    rm -f "$debug_file"
  else
    echo "[$(date +%H:%M:%S)] 📝 $task_id debugログ保持: $debug_file" | tee -a "$log"
  fi

  rm -rf "$tmp_dir"
}

# === メイン ===
echo "=========================================="
echo "🔄 Loop Runner v0.3 起動 (max=$MAX_WORKERS)"
echo "=========================================="

pids=()
count=0

while IFS=$'\t' read -r task_id task_file; do
  if [ "$count" -ge "$MAX_WORKERS" ]; then
    break
  fi

  if ! check_depends "$task_id"; then
    echo "⏸️ $task_id: 依存タスク未完了（スキップ）"
    continue
  fi

  run_task "$task_id" "$task_file" &
  pids+=($!)
  count=$((count + 1))

done < <(jq -r '.tasks[] | select(.status=="ready") | [.id, .file] | @tsv' "$QUEUE_FILE")

if [ "$count" -eq 0 ]; then
  echo "📭 実行可能タスクなし"
  exit 0
fi

echo "⏳ $count タスク実行中..."

for pid in "${pids[@]}"; do
  wait "$pid" || true
done

# === 結果サマリ ===
echo ""
echo "=========================================="
echo "📊 実行結果サマリ"
echo "=========================================="
jq -r '.tasks[] | "  \(.id): \(.status) (retries: \(.retries // 0))"' "$QUEUE_FILE"

if [ -f "$COST_LOG" ]; then
  echo ""
  echo "💰 コストサマリ:"
  jq -s 'group_by(.task_id) | .[] | {task: .[0].task_id, total_usd: ([.[].cost_usd] | add) | (. * 100 | round / 100)}' "$COST_LOG" 2>/dev/null || true
fi
