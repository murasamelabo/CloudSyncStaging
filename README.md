# CloudSyncStaging

Entra Cloud Sync には Entra ID Connect のステージングモードがない。このツールは、同期ルール（属性マッピングの式、スコープ）の変更が、
どのユーザーのどの属性をどう変えるかを、本番に反映する前に確かめるための「疑似ステージングモード」です。

確かめているあいだは同期ジョブを一時停止しておき、確認が済んだら変更を反映して再開します（または変更を取り消して再開します）。

- 開発の状況: 開発ステップ 2（CLI のコア）まで。HTML のレポート（ステップ 3）と Web UI（ステップ 4）はこれから
- 対象: ユーザーだけ（グループ、連絡先は対象外）

## しくみ

| 処理 | 方法 |
| --- | --- |
| スコープ判定（OU、グループ、スコープフィルター） | ローカルで再現する |
| 紐付け | ソースアンカー（mS-DS-ConsistencyGuid、なければ objectGUID の Base64）と Entra の onPremisesImmutableId |
| 属性の式 | `[属性]` と定数はローカルで、関数は Graph の parseExpression API で評価する。式と入力の組み合わせでキャッシュする |
| 差分 | 現行ルールの結果 / 変更後ルールの結果 / Entra の現在値 を突き合わせる |
| 同期の制御 | 一時停止（pause）、再開（start、restart）、スキーマの更新（PUT） |

Cloud Sync のユーザーのマッピングは、ターゲットが User の object mapping 2 つ（users と inetOrgPersons）に同じ式で入っています。
片方だけ変えると、サービスが `Coalesce(inetOrgPersons 側, users 側)` にまとめてしまい、元の値が優先されます。
このツールはマッピングを変えるとき両方を同じ式にし、式の違うスキーマを読んだときは警告して、Coalesce でまとめた式で評価します。

## 守っていること

- AD は読み取るだけ
- Graph の呼び出しは、読み取りも書き込みも許可リストで制限している（`src/CloudSyncStaging/Private/Graph.ps1`）。書き込みは次だけ
  - 同期ジョブの一時停止（pause）と再開（start）
  - 同期ジョブの restart。resetScope は空だけ（ポータルの「プロビジョニングを再開する」と同じ）
  - スキーマの更新（PUT）。送る前に必ず現行のスキーマを作業フォルダーに退避し、送った後は読み直して、送った式のまま保存されたかを確かめる
- 書き込みのコマンドは `-WhatIf` と `-Confirm` に対応する（既定で確認する）
- トークンはメモリーにだけ置き、画面、ログ、ファイルに出さない

## 要るもの

- PowerShell 7.5 以降
- アプリ登録（パブリック クライアント。デバイスコードでサインインする）。委任のアクセス許可:
  Synchronization.ReadWrite.All、Application.Read.All、User.Read.All
  （parseExpression は Synchronization.Read.All では 401 になる。詳しくは `spike/README.md`）
- AD を読むマシン（ドメインのマシン）。ツールを動かすマシンから AD に届かないときは、`tools/Export-CssAdSnapshot.ps1`
  （Windows PowerShell 5.1 でも動く）で AD のスナップショットを書き出して使う

ステップ 4 で使う予定の Web フレームワーク Pode は、Microsoft 公式ではない OSS（MIT ライセンス）です。

## 使い方（CLI）

```powershell
Import-Module ./src/CloudSyncStaging/CloudSyncStaging.psd1
Connect-CssGraph -TenantId <テナント ID> -ClientId <アプリ ID>
Get-CssSyncJobStatus

# 1. ステージング開始: 現行スキーマを ./staging に退避し、同期ジョブを一時停止する
Start-CssStaging

# 2. ルールの変更: users と inetOrgPersons の両方を同じ式にする（ポータルで編集してもよい）
Set-CssUserMapping -TargetAttribute Department -Expression 'Join(" ", Trim([department]), "(staged)")'
Compare-CssSchema

# 3. 差分の確認
Test-CssUser -Identity cs-user01            # 1 人。-AllMappings ですべてのマッピング
Invoke-CssDiff                              # スコープに入りうる全員。staging/reports に JSON と CSV
Invoke-CssDiff -AdSnapshotPath .\ad-snapshot.json   # AD に届かないとき

# 4. 反映（PUT して再開）か、5. 取り消し（退避したスキーマを PUT して再開）
Publish-CssStaging      # -Restart で restart、-NoResume で停止のまま
Undo-CssStaging
```

### 差分の分類

| 分類 | 意味 |
| --- | --- |
| 新規作成 | 変更後だけスコープに入る |
| スコープ外になる（削除相当） | 変更前だけスコープに入る |
| 属性更新 | 両方でスコープに入り、評価した属性の値が変わる |
| 変化なし | 両方でスコープに入り、値が変わらない |
| スコープ外のまま | どちらでもスコープに入らない（件数だけ数える） |

属性ごとに、変更後の値が Entra の現在値と違うか（`EntraWillChange`）も出します。

### 作業フォルダー（既定は `./staging`）

| ファイル | 中身 |
| --- | --- |
| `state.json` | ステージングの状態（ジョブ、開始・停止の時刻、退避したスキーマのパス）。秘密情報は入れない |
| `schema-*-baseline.json` | ステージング開始時に退避した現行スキーマ（取り消しで戻す先） |
| `schema-proposed.json` | 変更後のスキーマ（`Set-CssUserMapping` で編集する） |
| `backups/` | PUT の直前に退避したスキーマ |
| `cache/parse-cache.json` | parseExpression の結果のキャッシュ |
| `reports/` | 差分の JSON と CSV |

作業フォルダーにはテナントのスキーマや、ユーザーの属性値が入ります。共有するときは注意してください。

### AD のスナップショット

```powershell
# ドメインのマシンで（Windows PowerShell 5.1 でよい。AdReader.ps1 を同じフォルダーに置く）
.\Export-CssAdSnapshot.ps1 -Path .\ad-snapshot.json -SchemaPath .\schema-baseline.json, .\schema-proposed.json
```

## テスト

```powershell
pwsh -File tests/Run-Tests.ps1                 # オフライン（合成データ。Graph と AD には接続しない）
pwsh -File tests/Invoke-E2E.ps1 -TenantId <ID> -ClientId <アプリ ID> -AdSnapshotPath <スナップショット> -WorkspacePath <作業フォルダー> [-AllowWrites]
```

`Invoke-E2E.ps1` は検証テナント用です。`-AllowWrites` を付けると、反映と取り消しを実際に行い、Entra の値が差分の予測どおりに変わるかを確かめます。
