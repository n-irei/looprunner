# Loop Runner（ルナ）

自律エージェントキューランナー。ゴール定義だけ渡せば、AIエージェントが自律的にタスクを実行・レビュー・完了する。

## 特徴

- **ゴール駆動** — 人間はWHAT+DONE+DON'Tを定義するだけ。HOWはエージェントが自律判断
- **並列実行** — 最大N件のタスクを同時処理
- **マルチターン** — `--resume`で同一セッション内に調査→実装→セルフチェックを実行
- **ワーカー/レビュアー分離** — 実装者と検証者は別エージェント（セルフレビューの盲点を排除）
- **レビューループ** — FAIL→差戻し→修正→再レビューを自動繰返し（最大N回）
- **モデル自動判定** — タスク内容からSonnetが最適モデルを1発判定（手動指定も可）
- **bashゲートキーパー** — LLMレビュー前に出力ファイル存在をbashで実チェック
- **コスト記録** — 全ステップのAPIコストをJSONLに蓄積
- **タスク依存** — `depends`フィールドで実行順序を制御
- **debugログ** — PASS時は自動削除、FAIL時のみ保持（事後調査用）

## クイックスタート

```bash
cd /home/nilab/looprunner
chmod +x looprunner.sh
./looprunner.sh
```

## ファイル構成

```
looprunner/
├── looprunner.sh        # メインスクリプト
├── tasks.json           # タスクキュー
├── GOAL_TEMPLATE.md     # ゴール定義テンプレート（必読）
├── goals/               # タスクゴール定義（1ファイル=1タスク）
├── output/              # ワーカー・レビュー結果JSON
├── logs/                # 実行ログ
├── debug/               # debugログ（FAIL時のみ）
└── cost_log.jsonl       # コスト記録
```

## タスクの追加

### 1. ゴールファイル作成

`goals/` に作成。3項目必須（GOAL_TEMPLATE.md参照）：

```markdown
# タスクID: my-task-001

## ゴール
READMEの現状を調査し改善提案をまとめる

## 完了条件
- 現在の内容を要約する
- 不足項目を3つ以上列挙する
- 結果を /home/nilab/looprunner/output/my-task-001_report.md に出力する

## 制約
- ファイル編集は行わない（調査のみ）
- 出力は日本語
```

### 2. tasks.json にエントリ追加

```json
{
  "id": "my-task-001",
  "file": "/home/nilab/looprunner/goals/my-task-001.md",
  "status": "ready",
  "result": null,
  "retries": 0,
  "session_id": null,
  "depends": null,
  "model": null,
  "effort": null
}
```

### 3. 実行

```bash
./looprunner.sh
```

## タスク定義リファレンス

| フィールド | 説明 | 例 |
|---|---|---|
| `id` | 一意のタスクID | `"my-task-001"` |
| `file` | ゴールファイルのフルパス | `"/home/nilab/looprunner/goals/my-task-001.md"` |
| `status` | ステータス（`ready`で開始） | `"ready"` |
| `depends` | 依存タスクID（null=なし） | `"other-task"` or `["a", "b"]` |
| `model` | ワーカーモデル（null=自動判定） | `"claude-opus-4-7"` |
| `effort` | effort設定（null=デフォルト） | `"ultracode"` |

## モデル判定

`model`と`effort`が両方nullの場合、Sonnetがタスク内容を読んで自動判定する。

| 判定結果 | モデル | 用途 |
|---|---|---|
| sonnet | claude-sonnet-4-6 | 仕様確定済み実装・単純調査 |
| opus_46 | claude-opus-4-6 | 通常タスク（デフォルト） |
| opus_47 | claude-opus-4-7 | 多ファイル横断・新規設計 |
| opus_48 | claude-opus-4-8 | 最重要判断・大タスク |
| ultracode | claude-opus-4-8 + xhigh | 並列調査・監査・横断修正 |

## ステータス遷移

```
ready → running → done（PASS）
                 → failed（リトライ上限）
                 → error（異常終了）
```

## 監視（別ターミナル）

```bash
# リアルタイムログ
tail -f logs/*.log

# ステータス監視
watch -n1 'jq ".tasks[] | {id, status, retries}" tasks.json'

# コスト監視
tail -f cost_log.jsonl | jq .
```

## グローバル設定（tasks.json）

| キー | 説明 | デフォルト |
|---|---|---|
| `max_workers` | 並列ワーカー数 | 3 |
| `max_retries` | 差戻し最大回数 | 3 |
| `worker_model` | デフォルトワーカーモデル | claude-opus-4-6 |
| `reviewer_model` | レビュアーモデル | claude-sonnet-4-6 |
| `project_dir` | ワーカーの作業ディレクトリ | - |

## 設計思想

HACD（知覚→判断→行動→観察）ループの自動化。人間はゴール定義と評価のみ、HOWはエージェントが自律判断する。

## License

MIT
