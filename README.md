# CloudSyncStaging

Entra Cloud Sync には Entra ID Connect のステージングモードがない。このツールは、同期ルール（属性マッピングの式、スコープ）の変更が、
どのユーザーのどの属性をどう変えるかを、本番に反映する前に確かめるための「疑似ステージングモード」です。

確かめているあいだは同期ジョブを一時停止しておき、確認が済んだら変更を反映して再開します（または変更を取り消して再開します）。

- 開発の状況: 開発ステップ 5（仕上げ）まで。CLI、HTML のレポート、Web UI（式ビルダーを含む）を検証テナントで通しで試した
- 対象: ユーザーだけ（グループ、連絡先は対象外）
- 試す環境の作り方とデモの手順: [demo/README.md](demo/README.md)
- ブログ記事（下書き）: [docs/blog/article.md](docs/blog/article.md)。手順ごとのスクリーンショットと動画は [docs/blog](docs/blog/README.md)

![Web UI。上の帯に同期ジョブとステージングの状態、下に式エディター](docs/screenshots/03-staging.png)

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
- Web UI は 127.0.0.1 だけで待ち受け、サービスには登録しない（`Start-CssWebUI` を動かしているあいだだけ）。
  API は起動のたびに作るトークンを付けた呼び出しだけを受け付け、Host ヘッダーと Origin も確かめる（ほかのサイトや、DNS リバインディングからの呼び出しを断る）。
  同期の制御は、画面の確認ダイアログで何をするかを見てから行う。
  ただし、同じ PC のほかのプロセスやユーザーからの接続は防げない（ほかの人も使う PC では、使い終わったらすぐ「終了」する）

## 要るもの

- PowerShell 7.5 以降
- アプリ登録（パブリック クライアント。デバイスコードでサインインする）。委任のアクセス許可:
  Synchronization.ReadWrite.All、Application.Read.All、User.Read.All
  （parseExpression は Synchronization.Read.All では 401 になる。詳しくは `spike/README.md`）
- AD を読むマシン（ドメインのマシン）。ツールを動かすマシンから AD に届かないときは、`tools/Export-CssAdSnapshot.ps1`
  （Windows PowerShell 5.1 でも動く）で AD のスナップショットを書き出して使う

- Web UI を使うときは Pode 2.x（`Install-PSResource Pode -Scope CurrentUser`）。
  **Pode は Microsoft 公式ではない OSS（MIT ライセンス）です**（https://github.com/Badgerati/Pode）。2.14.2 で試した

## 使い方（Web UI）

```powershell
Import-Module ./src/CloudSyncStaging/CloudSyncStaging.psd1
Start-CssWebUI -TenantId <テナント ID> -ClientId <アプリ ID>            # サインインして、既定のブラウザーで開く
Start-CssWebUI -AdSnapshotPath .\ad-snapshot.json                      # Connect-CssGraph の後。AD に届かないとき
```

| 画面 | できること |
| --- | --- |
| 上の帯（全タブ共通） | 同期ジョブの状態（有効・一時停止、最後の実行、隔離）、停止からの経過時間（1 時間を超えると赤）、ステージングの状態。ステージング開始、反映して再開、取り消して再開、一時停止、再開 |
| 式エディター | マッピングの一覧と式の編集。入力を止めると、サンプルのユーザーでの変更前の結果、編集中の式の結果、Entra の現在値を並べて出す。保存すると変更後のスキーマ（`schema-proposed.json`）の users と inetOrgPersons の両方に入る。式ビルダーで関数を選んで式を組み立てられる |
| 単体テスト | 1 人について、スコープ、紐付け、属性ごとの変更前後と Entra の現在値 |
| 全体実行 | スコープに入りうる全員を評価して進捗を出し、HTML のレポートを画面の中に開く（JSON と CSV も作る） |

- 反映と取り消しは、確認ダイアログで変更の中身（式の前後、OU、スコープフィルター）と再開の方法（start、restart、再開しない）を選んでから行う
- ステージングしていないときも、式を試すことと、単体テスト・全体実行はできる（ジョブの現行スキーマで評価して、Entra の現在値と比べる。評価する属性を指定するか、すべてのマッピングを選ぶ）
- 反映や取り消しの後の単体テスト・全体実行は、ステージング開始時のスキーマとジョブの現行スキーマを比べる
- 「終了」でサーバーを止める。止めるときに同期ジョブが一時停止のままなら、コンソールに警告を出す
- 右上のボタンで表示の色を切り替える（OS の設定に合わせる → ライト → ダーク）。選んだ色はブラウザーに保存し、全体実行のレポートにも当てる

### 画面のデザイン

Web UI と HTML のレポートの見た目は、GitHub のデザインシステム [Primer](https://primer.style/) に合わせています。

- 色、大きさ、角の丸み、影は Primer のデザイントークン（CSS 変数）を使う。ライトとダークの 2 組がある
- ボタン、ラベル、タブ（UnderlineNav）、注意の帯（Flash）、ダイアログ、トーストは Primer の部品の形に合わせて自前の CSS で書いた（Primer の CSS や React の部品は入れていない）
- アイコンは [Octicons](https://primer.style/octicons/)
- 分類の色は Primer の意味の色に当てた（新規作成は success、スコープ外になるは danger、属性更新は attention、判定できないは done、Entra の値が変わるは accent）

トークンとアイコンは、npm パッケージ @primer/primitives と @primer/octicons から、このツールで使うものだけを
`tools/Build-PrimerAssets.ps1` で取り出して、`src/CloudSyncStaging/Web/primer.css` と `octicons.js` に入れています
（パッケージをそのまま入れると大きく、単一ファイルのレポートに埋め込めないため）。どちらも **GitHub の OSS（MIT ライセンス）** で、
二つのファイルの先頭にパッケージの版とライセンスの全文を入れています。実行時にネットワークは使いません。
使うトークンやアイコンを変えたときは、スクリプトの先頭の一覧を直して作り直します（手順はスクリプトのヘルプ）。

### 式ビルダー

式エディターの「式ビルダー」を押すと開きます。関数を選び、引数ごとに種類（属性、文字列、数値、式、編集中の式、比較、省略）を選んで値を入れると、
できる式がその場で出ます。「式を置き換える」か「カーソルの位置に入れる」で編集中の式に入れると、サンプルのユーザーで評価し直します（保存はまだしない）。

- 属性の候補は、スキーマにある AD の user と inetOrgPerson の属性（型と複数値かどうかも出す）
- 「編集中の式」を引数にすると、今の式を包める（例: 今の `Trim([department])` を `Join(" ", Trim([department]), "(staged)")` にする）
- IIF の条件は「比較」で `[属性]="値"` か `[属性]<>"値"` を作れる
- 関数は Microsoft Learn の Cloud Sync の式の一覧と、既定のスキーマで使われている Coalesce、IgnoreFlowIfNullOrEmpty。
  Cloud Sync の parseExpression が受け付けない書き方は出さない（InStr の比べ方の引数、CBool に比較を渡すこと）。
  FormatDateTime は Cloud Sync では引数が 4 つ（値、日時の解釈のしかた、元の書式、変換後の書式）

![式ビルダー。Join を選び、1 つ目の値に編集中の式、2 つ目に文字列を入れたところ](docs/screenshots/04-builder.png)

Error 関数が選ばれる入力では、parseExpression は失敗にせず、呼び出しごとに違う GUID を値として返します。
このツールは、式に Error があり結果が入力にない GUID なら「評価できない（Error 関数が選ばれた）」として出します。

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
Invoke-CssDiff                              # スコープに入りうる全員。staging/reports に HTML、JSON、CSV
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

### HTML のレポート

`Invoke-CssDiff` は、差分のデータを埋め込んだ単一ファイルの HTML も書き出します（外部のファイルやネットワークを使わない。
Primer のトークンとアイコンも埋め込む。OS の設定がダークならダークで表示し、印刷はいつもライト）。
分類ごとの件数（押すと絞り込む）、ルールの変更（式の前後、OU とスコープフィルターの行ごとの差分）、属性ごとの件数、
ユーザーの一覧（検索、分類・属性・Entra で変わるかでの絞り込み、行を開くと属性ごとの前後と Entra の現在値）を出します。
JSON から作り直すときは `Export-CssDiffReport -Path .\staging\reports\diff-*.json` を使います。

![全体実行の結果。分類ごとの件数とルールの変更](docs/screenshots/08-run.png)

### 作業フォルダー（既定は `./staging`）

| ファイル | 中身 |
| --- | --- |
| `state.json` | ステージングの状態（ジョブ、開始・停止の時刻、退避したスキーマのパス）。秘密情報は入れない |
| `schema-*-baseline.json` | ステージング開始時に退避した現行スキーマ（取り消しで戻す先） |
| `schema-proposed.json` | 変更後のスキーマ（`Set-CssUserMapping` で編集する） |
| `backups/` | PUT の直前に退避したスキーマ |
| `cache/parse-cache.json` | parseExpression の結果のキャッシュ |
| `reports/` | 差分の HTML、JSON、CSV |

作業フォルダーにはテナントのスキーマや、ユーザーの属性値が入ります。共有するときは注意してください。

### AD のスナップショット

```powershell
# ドメインのマシンで（Windows PowerShell 5.1 でよい。AdReader.ps1 を同じフォルダーに置く）
.\Export-CssAdSnapshot.ps1 -Path .\ad-snapshot.json -SchemaPath .\schema-baseline.json, .\schema-proposed.json
```

## テスト

```powershell
pwsh -File tests/Run-Tests.ps1                 # オフライン（合成データ。Graph と AD には接続しない。Pode があれば Web UI の待ち受けも試す）
pwsh -File tests/Invoke-E2E.ps1 -TenantId <ID> -ClientId <アプリ ID> -AdSnapshotPath <スナップショット> -WorkspacePath <作業フォルダー> [-AllowWrites]
```

`Invoke-E2E.ps1` は検証テナント用です。`-AllowWrites` を付けると、反映と取り消しを実際に行い、Entra の値が差分の予測どおりに変わるかを確かめます。
