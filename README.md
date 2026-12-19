# CloudSyncStaging

日本語 | [English](README.en.md)

Microsoft Entra Cloud Sync には、Microsoft Entra Connect Sync のステージングモードがない。このツールは、同期ルール（属性マッピングの式、スコープ）の変更が、
どのユーザーのどの属性をどう変えるかを、本番に反映する前に確かめるための「疑似ステージングモード」です。

確かめているあいだは同期ジョブを一時停止しておき、確認が済んだら変更を反映して再開します（または変更を取り消して再開します）。

- 開発の状況: CLI、HTML のレポート、Web UI（式ビルダーを含む）を検証テナントで通しで試した。アプリ登録の準備用のスクリプト、ブラウザーでのサインイン、英語の表示もある。
  スコープと上限の点検、Connect Sync からの移行前の突き合わせもできる（「[スコープと上限の点検、移行前の突き合わせ](#スコープと上限の点検移行前の突き合わせ)」）
- 対象: ユーザーだけ（グループ、連絡先は対象外）
- 試す環境の作り方とデモの手順: [demo/README.md](demo/README.md)
- ブログ記事（下書き）: [docs/blog/article.md](docs/blog/article.md)。手順ごとのスクリーンショットと動画は [docs/blog](docs/blog/README.md)

![Web UI。上の帯に同期ジョブとステージングの状態、下に式エディター](docs/screenshots/03-staging.png)

## しくみ

| 処理 | 方法 |
| --- | --- |
| スコープ判定（OU、グループ、スコープフィルター） | ローカルで再現する |
| 紐付け | ソースアンカー（mS-DS-ConsistencyGuid、なければ objectGUID の Base64）と Entra の onPremisesImmutableId |
| 属性の式 | `[属性]` と定数はローカルで、関数は Graph の parseExpression API で評価する。式と入力の組み合わせでキャッシュし、キャッシュにない呼び出しは評価の前にまとめて並列で行う |
| 差分 | 現行ルールの結果 / 変更後ルールの結果 / Entra の現在値 を突き合わせる |
| 同期の制御 | 一時停止（pause）、再開（start）、やり直して再開（restart）、ルールの書き換え（スキーマの PUT）。それぞれで起きることは「[再開の方法](#再開の方法)」 |

Cloud Sync のユーザーのマッピングは、ターゲットが User の object mapping 2 つ（users と inetOrgPersons）に同じ式で入っています。
片方だけ変えると、サービスが `Coalesce(inetOrgPersons 側, users 側)` にまとめてしまい、元の値が優先されます。
このツールはマッピングを変えるとき両方を同じ式にし、式の違うスキーマを読んだときは警告して、Coalesce でまとめた式で評価します。

## 守っていること

- AD は読み取るだけ
- Graph の呼び出しは、読み取りも書き込みも許可リストで制限している（`src/CloudSyncStaging/Private/Graph.ps1`）。書き込みは次だけ
  - 同期ジョブの一時停止（pause）と再開（start）
  - 同期ジョブのやり直しの再開（restart）。resetScope は空だけ（ポータルの「プロビジョニングの再起動」と同じ。どこまで同期したかの記録を消して、全員を評価し直す）。
    削除の保留を流す ForceDeletes や、キャッシュを消す ConnectorDataStore などは送らない
  - スキーマの更新（PUT）。送る前に必ず現行のスキーマを作業フォルダーに退避し、送った後は読み直して、送った式のまま保存されたかを確かめる
- 書き込みのコマンドは `-WhatIf` と `-Confirm` に対応する（既定で確認する）
- トークンはメモリーにだけ置き、画面、ログ、ファイルに出さない
- Web UI は 127.0.0.1 だけで待ち受け、サービスには登録しない（`Start-CssWebUI` を動かしているあいだだけ）。
  API は起動のたびに作るトークンを付けた呼び出しだけを受け付け、Host ヘッダーと Origin も確かめる（ほかのサイトや、DNS リバインディングからの呼び出しを断る）。
  同期の制御は、画面の確認ダイアログで何をするかを見てから行う。
  ただし、同じ PC のほかのプロセスやユーザーからの接続は防げない（ほかの人も使う PC では、使い終わったらすぐ「終了」する）

## 要るもの

- PowerShell 7.5 以降
- 利用する組織のアプリ登録（パブリック クライアント）。委任のアクセス許可は Microsoft Graph の
  Synchronization.ReadWrite.All、Application.Read.All、User.Read.All に、管理者の同意を与えておく
  （parseExpression は Synchronization.Read.All では 401 になる。詳しくは `spike/README.md`）。
  作り方は「[事前準備（アプリ登録）](#事前準備アプリ登録)」
- AD を読むマシン（ドメインのマシン）。ツールを動かすマシンから AD に届かないときは、`tools/Export-CssAdSnapshot.ps1`
  （Windows PowerShell 5.1 でも動く）で AD のスナップショットを書き出して使う

- Web UI を使うときは Pode 2.x（`Install-PSResource Pode -Scope CurrentUser`）。
  **Pode は Microsoft 公式ではない OSS（MIT ライセンス）です**（https://github.com/Badgerati/Pode）。2.14.2 で試した

## 事前準備（アプリ登録）

CloudSyncStaging は、利用する組織に登録したアプリ（パブリック クライアント）で、利用者としてサインインします（委任のアクセス許可）。
アプリ登録は、準備用のスクリプトでも、ポータルでも作れます。スクリプトで作ると、次の設定になります。ポータルで作るときも同じ設定にします（パブリック クライアント フローは、デバイス コードを使わなければ省けます）。

| 設定 | 値 | 何のためか |
| --- | --- | --- |
| サポートされているアカウントの種類 | シングル テナント | 自分の組織のアカウントだけがサインインできるようにする |
| リダイレクト URI | プラットフォーム「パブリック クライアント/ネイティブ (モバイルとデスクトップ)」に `http://localhost` | ブラウザーでのサインインの戻り先。ツールは、この PC の空いているポートで待ち受ける（localhost はポートを問わない） |
| パブリック クライアント フローを許可する | はい | デバイスコードでサインインするとき（`-UseDeviceCode`）に要る |
| API のアクセス許可 | Microsoft Graph の委任のアクセス許可 Synchronization.ReadWrite.All、Application.Read.All、User.Read.All | 同期ジョブとスキーマの読み書きと式の評価、Cloud Sync の構成の検索、Entra のユーザーの読み取り |
| 管理者の同意 | テナント全体 | 3 つとも、管理者の同意が要るアクセス許可（[Microsoft Graph のアクセス許可の一覧](https://learn.microsoft.com/graph/permissions-reference)） |

シークレットや証明書は作りません（パブリック クライアントなので要りません）。
アクセス許可は委任なので、サインインした人のロールで許される範囲でしか操作できません。式の評価（parseExpression）にも、同期ジョブを止めたりルールを書き換えたりするのにも、
ハイブリッド ID 管理者、アプリケーション管理者、クラウド アプリケーション管理者のどれかのロールが要ります（[parseExpression](https://learn.microsoft.com/graph/api/synchronization-synchronizationschema-parseexpression)）。差分を見るだけの人にも、このロールが要ります。

### スクリプトで作る（`tools/Register-CssApp.ps1`）

```powershell
./tools/Register-CssApp.ps1 -TenantId <テナント ID>                          # アプリ登録「CloudSyncStaging」を作り、確認の後に管理者の同意を与える
./tools/Register-CssApp.ps1 -TenantId <テナント ID> -ClientId <アプリ ID>    # ポータルで作ったアプリ登録の設定と同意を確かめ、足りないものだけを直す
./tools/Register-CssApp.ps1 -TenantId <テナント ID> -WhatIf                   # 何を作り、何に同意するかだけを見る（サインインと読み取りはする）
```

- スクリプトのサインインは、既定のブラウザーで行う（Microsoft Graph PowerShell のアプリ「Microsoft Graph Command Line Tools」で、
  委任のアクセス許可 Application.ReadWrite.All と DelegatedPermissionGrant.ReadWrite.All を求める）。
  サインインする人には、クラウド アプリケーション管理者、アプリケーション管理者、特権ロール管理者のどれかのロールが要る
- 同じ名前のアプリ登録があれば、それを使う。足りない設定（リダイレクト URI、パブリック クライアント フロー、アクセス許可）だけを足す
- Graph に書き込むのは、アプリ登録とエンタープライズ アプリケーション（サービス プリンシパル）の作成・更新と、管理者の同意だけ。
  書き込む前に、何をするかを出して確認を求める（`-Force` で確認を省く）。このスクリプトはツールの Graph の許可リストとは別に動く準備用のもので、
  ツール本体（`src/CloudSyncStaging`）からは呼ばない
- 管理者の同意は、既定では Graph で与える（`oauth2PermissionGrants`）。`-ConsentInBrowser` で Microsoft の同意の画面をブラウザーで開いて与える。
  `-SkipConsent` で同意は与えず、ほかの管理者に頼むための手順と URL を出す
- ブラウザーを開けない環境では `-UseDeviceCode` でデバイスコードを使う
- PowerShell 7 だけで動き、ほかのモジュールは要らない。トークンは表示せず、終わるときにメモリーから消す

### ポータルで作る

1. [Microsoft Entra 管理センター](https://entra.microsoft.com) の「Entra ID」→「アプリの登録」→「新規登録」で、名前（例: CloudSyncStaging）を入れ、
   アカウントの種類は「シングル テナントのみ」、リダイレクト URI はプラットフォーム「パブリック クライアント/ネイティブ (モバイルとデスクトップ)」に
   `http://localhost` を入れて「登録」
2. デバイスコードも使うなら、「Authentication」の「設定」で「パブリック クライアント フローを許可する」を有効にして保存
3. 「API のアクセス許可」→「アクセス許可の追加」→「Microsoft Graph」→「委任されたアクセス許可」で、
   Synchronization.ReadWrite.All、Application.Read.All、User.Read.All を追加し、「<テナント名> に管理者の同意を与えます」を押す
4. 「概要」の「アプリケーション (クライアント) ID」と「ディレクトリ (テナント) ID」を控える

ポータルで作った後に `./tools/Register-CssApp.ps1 -TenantId <テナント ID> -ClientId <アプリ ID>` を流すと、設定と同意を確かめられます。

### サインイン

`Connect-CssGraph`（と、`-TenantId` と `-ClientId` を付けた `Start-CssWebUI`）は、既定のブラウザーで Microsoft のサインインの画面を開きます。
サインインが済むと、ブラウザーが `http://localhost:<ポート>` に戻り、ツールがそれをこの PC の中で受け取ってトークンに換えます
（認可コード + PKCE。デスクトップ アプリが MSAL でシステムのブラウザーを使ってサインインするときと同じ流れ）。
ブラウザーが開かないときは、表示される URL を開いてください。ブラウザーを使えない環境や、別の端末でサインインするときは、
`-UseDeviceCode` を付けるとデバイスコードでサインインします。トークンはメモリーにだけ置きます。

## 使い方（Web UI）

```powershell
Import-Module ./src/CloudSyncStaging/CloudSyncStaging.psd1
Start-CssWebUI -TenantId <テナント ID> -ClientId <アプリ ID>            # サインインして、既定のブラウザーで開く
Start-CssWebUI -AdSnapshotPath .\ad-snapshot.json                      # Connect-CssGraph の後。AD に届かないとき
Start-CssWebUI -ThrottleLimit 16                                       # 単体テストと全体実行で parseExpression を並列で呼ぶ数（既定 8）
```

| 画面 | できること |
| --- | --- |
| 上の帯（全タブ共通） | 同期ジョブの状態（有効・一時停止、最後の実行、隔離）、停止からの経過時間（1 時間を超えると赤）、ステージングの状態。ステージング開始、反映して再開、取り消して再開、一時停止、再開 |
| 式エディター | マッピングの一覧と式の編集。入力を止めると、サンプルのユーザーでの変更前の結果、編集中の式の結果、Entra の現在値を並べて出す。保存すると変更後のスキーマ（`schema-proposed.json`）の users と inetOrgPersons の両方に入る。式ビルダーで関数を選んで式を組み立てられる。変更後のスキーマを JSON で読み込む・書き出すこともできる |
| 単体テスト | 1 人について、スコープ、紐付け、属性ごとの変更前後と Entra の現在値 |
| 全体実行 | スコープに入りうる全員を評価して進捗を出し、HTML のレポートを画面の中に開く（JSON と CSV も作る）。「変わらない属性とユーザーも入れる」を選ぶと、変わらない属性の行と、変化なしのユーザーもレポートに入れる。「移行前の突き合わせ」を選ぶと、`Invoke-CssDiff -Migration` と同じ評価をする。上の「点検する」で、スコープと上限を点検する |

- 反映と取り消しは、確認ダイアログで変更の中身（式の前後、OU、スコープフィルター）を見て、再開の方法（再開する、やり直して再開する、再開しない）を選んでから行う。
  確認ダイアログの下には、その操作で Graph に書き込むかどうかを出す
- 「JSON を読み込む」は、スキーマの JSON（ジョブの GET の応答か、それを編集したもの）を変更後のスキーマにする。読み込む前に、ステージング開始時からの変更と警告（users と inetOrgPersons で式が違うなど）を確認ダイアログに出す。
  前の `schema-proposed.json` は `backups/` に退避する。ソースのディレクトリ（AD のドメイン）が違うスキーマは読み込まない。「JSON を書き出す」は今の変更後のスキーマを保存する
- ステージング中にジョブのスキーマが変わったとき（ポータルで編集したときなど）は、上の帯の「状態を読み直す」ボタン（円の矢印）を押すと、式エディターの下に、変わった中身と警告を出す（ジョブのスキーマは 20 秒キャッシュする）。
  「ジョブのスキーマを取り込む」を押すと、それを変更後のスキーマにして、式エディターで続けて編集できる（users と inetOrgPersons の片方だけ変わったマッピングは「式が 2 つ」と出るので、保存し直すと両方が同じ式になる）。
  取り込んだ後にジョブのスキーマが変わっていなければ、反映でそのまま書き込む
- ステージングしていないときも、式を試すことと、単体テスト・全体実行はできる（ジョブの現行スキーマで評価して、Entra の現在値と比べる。評価する属性を指定するか、すべてのマッピングを選ぶ）
- 反映や取り消しの後の単体テスト・全体実行は、ステージング開始時のスキーマとジョブの現行スキーマを比べる
- 「終了」でサーバーを止める。止めるときに同期ジョブが一時停止のままなら、コンソールに警告を出す
- 右上のボタンで表示の色を切り替える（OS の設定に合わせる → ライト → ダーク）。選んだ色はブラウザーに保存し、全体実行のレポートにも当てる
- 右上の「English」「日本語」のボタンで表示の言語を切り替える（「[表示の言語](#表示の言語)」）

### 再開の方法

反映、取り消し、再開のときに選びます。CLI では、`Publish-CssStaging` と `Undo-CssStaging` の `-Restart` と `-NoResume`、`Resume-CssSyncJob` の `-Restart` を使います。

| 選ぶもの | 起きること |
| --- | --- |
| 再開する（start。既定） | 止めたところから同期を続ける。1 分ほどで次の実行が始まり、止めていたあいだの AD の変更が Entra に流れる。検証テナントで属性の式を書き換えたときは、その実行で、スコープ内の全員を新しい式で処理した |
| やり直して再開する（restart） | どこまで同期したかの記録を消して、すぐに実行を始める。その実行では、AD で変わっていないユーザーも含めて、スコープ内の全員を評価し直す。前の実行で失敗して再試行を待っているユーザーの記録も消し、隔離されていれば一時的に解除する。ポータルの「プロビジョニングの再起動」と同じ操作。人数が多いと、その実行に時間がかかる。属性の式を反映するだけなら要らない（検証テナントで確かめた）。スコープを変えたときは、こちらを勧める（下を参照） |
| 再開しない（反映と取り消しだけ） | ルールだけを書き換え（または元に戻し）、同期ジョブは止めたままにする。再開するまで Entra の値は変わらない |

restart は、Graph の [restart](https://learn.microsoft.com/graph/api/synchronization-synchronizationjob-restart) に `resetScope` を空で送ります。
空のときは、ポータルの「プロビジョニングの再起動」と同じで、`Watermark`（どこまで処理したか）、`Escrows`（再試行を待つ失敗）、`QuarantineState`（隔離）を消すのに近い動きです（[synchronizationJobRestartCriteria](https://learn.microsoft.com/graph/api/resources/synchronization-synchronizationjobrestartcriteria)）。
restart の直後の 1 分ほどは、最後の実行の状態が Failed になります（画面では「restart の直後」と出します。失敗ではありません）。
スコープ（OU、グループ、スコープのフィルター）を変えたときは、Cloud Sync の構成の手順が、プロビジョニングを再起動してすぐに同期を始めるよう勧めています（[Provision Active Directory to Microsoft Entra ID - Configuration](https://learn.microsoft.com/entra/identity/hybrid/cloud-sync/how-to-configure)）。スコープの変更を start だけで反映したときの動きは、まだ確かめていません。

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

IIF の 2 番目か 3 番目の引数が空の式（既定の LastPasswordChangeTimestamp の `IIF(IsPresent([pwdLastSet]), FormatDateTime(…), )` など）は、
parseExpression が `ExpressionInvalid: A required parameter is missing` を返します（ほかの関数の空の引数は受け付けます）。
このツールは、IIF の空の引数を目印の文字列にして送り、結果が目印なら「値なし」として扱います（その式の属性には、目印に置き換えて評価したことを注記に書きます）。

ジョブのスキーマにしかない属性（AD のスキーマを拡張した属性など）を参照する式も評価できます。parseExpression は入力に渡した属性の値をそのまま使い、
テンプレートのスキーマにない名前でも結果が変わりません（2026-12-18 Zava で、スキーマにない名前の属性で確かめました）。

## 使い方（CLI）

```powershell
Import-Module ./src/CloudSyncStaging/CloudSyncStaging.psd1
Connect-CssGraph -TenantId <テナント ID> -ClientId <アプリ ID>
Get-CssSyncJobStatus

# 1. ステージング開始: 現行スキーマを ./staging に退避し、同期ジョブを一時停止する
Start-CssStaging

# 2. ルールの変更: users と inetOrgPersons の両方を同じ式にする（ポータルで編集してもよい）
Set-CssUserMapping -TargetAttribute Department -Expression 'Join(" ", Trim([department]), "(staged)")'
Import-CssProposedSchema -Path .\schema-edited.json   # 別に作ったスキーマの JSON を変更後のスキーマにする
Import-CssProposedSchema -FromJob                     # ポータルで編集したジョブのスキーマを取り込み、続けて編集する
Compare-CssSchema

# 3. 差分の確認
Test-CssUser -Identity cs-user01            # 1 人。-AllMappings ですべてのマッピング
Invoke-CssDiff                              # スコープに入りうる全員。staging/reports に HTML、JSON、CSV
Invoke-CssDiff -AdSnapshotPath .\ad-snapshot.json   # AD に届かないとき
Invoke-CssDiff -AllMappings -ThrottleLimit 16       # parseExpression を並列で呼ぶ数（既定 8、1 なら 1 件ずつ）
Invoke-CssDiff -IncludeUnchanged                    # 変わらない属性の行と、変化なしのユーザーも入れる（既定では件数だけ）

# 4. 反映（PUT して再開）か、5. 取り消し（退避したスキーマを PUT して再開）
Publish-CssStaging      # -Restart でやり直して再開、-NoResume で止めたまま（「再開の方法」）
Undo-CssStaging
```

`Test-CssUser` と `Invoke-CssDiff` は、キャッシュにない parseExpression の呼び出しを、評価の前にまとめて並列で行います（同じ式と入力は 1 回だけ）。
検証テナントでは、ユーザー 1 人のすべてのマッピング（API 61 回）が、1 件ずつで 112 秒、並列 4 本で 25 秒、8 本で 10.5 秒でした（429 は返りませんでした）。
429 が返ったときは、Retry-After に従って待ってから呼び直します。

### 差分の分類

| 分類 | 意味 |
| --- | --- |
| 新規作成 | 変更後だけスコープに入る |
| スコープ外になる（削除相当） | 変更前だけスコープに入る |
| 属性更新 | 両方でスコープに入り、評価した属性の値が変わる |
| 変化なし | 両方でスコープに入り、値が変わらない（既定では件数だけ数える。`-IncludeUnchanged` で一覧に入れる） |
| スコープ外のまま | どちらでもスコープに入らない（件数だけ数える） |

属性ごとに、変更後の値が Entra の現在値と違うか（`EntraWillChange`）も出します。

### HTML のレポート

`Invoke-CssDiff` は、差分のデータを埋め込んだ単一ファイルの HTML も書き出します（外部のファイルやネットワークを使わない。
Primer のトークンとアイコンも埋め込む。OS の設定がダークならダークで表示し、印刷はいつもライト）。
分類ごとの件数（押すと絞り込む）、ルールの変更（式の前後、OU とスコープフィルターの行ごとの差分）、属性ごとの件数、
ユーザーの一覧（検索、分類・属性・Entra で変わるかでの絞り込み、行を開くと属性ごとの前後と Entra の現在値）を出します。
ユーザーの一覧は 200 人ずつ出し、「さらに表示」で続きを出します。
JSON から作り直すときは `Export-CssDiffReport -Path .\staging\reports\diff-*.json` を使います。

![全体実行の結果。分類ごとの件数とルールの変更](docs/screenshots/08-run.png)

### 作業フォルダー（既定は `./staging`）

| ファイル | 中身 |
| --- | --- |
| `state.json` | ステージングの状態（ジョブ、開始・停止の時刻、退避したスキーマのパス）。秘密情報は入れない |
| `schema-*-baseline.json` | ステージング開始時に退避した現行スキーマ（取り消しで戻す先） |
| `schema-proposed.json` | 変更後のスキーマ（`Set-CssUserMapping` か式エディターで編集する。`Import-CssProposedSchema` か「JSON を読み込む」で置き換える） |
| `schema-*-live-import.json` | ジョブのスキーマを取り込んだときのスキーマ（反映のとき、その後にジョブのスキーマが変わっていないかを確かめる） |
| `backups/` | PUT の直前に退避したスキーマと、読み込みで置き換える前の `schema-proposed.json` |
| `cache/parse-cache.json` | parseExpression の結果のキャッシュ |
| `reports/` | 差分の HTML、JSON、CSV |

作業フォルダーにはテナントのスキーマや、ユーザーの属性値が入ります。共有するときは注意してください。

### AD のスナップショット

```powershell
# ドメインのマシンで（Windows PowerShell 5.1 でよい。src/CloudSyncStaging/Private の AdReader.ps1 と I18n.ps1 を同じフォルダーに置く）
.\Export-CssAdSnapshot.ps1 -Path .\ad-snapshot.json -SchemaPath .\schema-baseline.json, .\schema-proposed.json
```

- 入るのは、`-SchemaPath` のスキーマのスコープの OU にいるユーザーと、式とスコープが参照する属性。どれかのスキーマが OU で絞っていなければ、ドメイン全体を読む。`-SearchBase` で読む場所を指定できる（例：`-SearchBase 'DC=example,DC=com'`。DN はカンマを含むので引用符で囲む）
- 変更後のルールで新しい属性を参照したときや、スコープの場所を広げたとき（OU を足す、OU で絞るのをやめる）は、書き出し直す。同じパスに上書きすれば、Web UI は起動し直さなくても次の評価から読み直す
- スナップショットにない属性は値がないものとして評価し、警告を出す。スナップショットが読んでいない OU がスコープにあれば、そこにいるユーザーは評価に入らないので、警告を出す

## スコープと上限の点検、移行前の突き合わせ

Cloud Sync の上限と既知の制限には、超えても、同期ジョブの状態に出ないものがあります（Learn の [既知の制限](https://learn.microsoft.com/entra/identity/hybrid/cloud-sync/how-to-prerequisites#known-limitations) と [FAQ](https://learn.microsoft.com/entra/identity/hybrid/cloud-sync/reference-cloud-sync-faq)）。
また Connect Sync から移るときは、Cloud Sync のルールで、今 Entra にある値が変わらないかを、切り替える前に確かめておきたいところです。
この 2 つを、AD と Graph を読むだけで調べます（同期ジョブにもスキーマにも書き込まない）。

### スコープと上限の点検（`Test-CssSyncScope`）

```powershell
Test-CssSyncScope                                       # 同期ジョブの今のスキーマ。AD は LDAP で読む
Test-CssSyncScope -SchemaPath .\staging\schema-proposed.json -AdSnapshotPath .\ad-snapshot.json
Test-CssSyncScope -Server dc01.contoso.local -CountDomain   # ドメインのユーザー、グループ、連絡先も数える
```

| 項目 | 調べること | Learn にある上限と制限 |
| --- | --- | --- |
| スコープの OU とグループの数 | 数と、ほかのスコープの OU の下にある OU | スコープの構成は 4 MB まで（標準の環境で OU かグループが約 50 個）。大きさそのものを確かめる方法はない |
| スコープの OU とグループが AD にあるか | DN が AD にあるか。OU とグループに、読んだユーザーがいるか | OU やグループの名前を変えたり、移したり、消したりしても、同期ジョブは気づかず、正常のまま |
| グループのメンバー | 直接のメンバーの数。入れ子のグループと、そのグループを通してだけメンバーになっているユーザーの数 | グループのスコープの差分同期は 5 万メンバーまで。入れ子のグループのメンバーはスコープに入らない |
| オブジェクトの数 | スコープに入るユーザーの数。`-CountDomain` で、ドメインのユーザー、グループ、連絡先の数 | ドメインあたり 15 万オブジェクトまで |
| スコープ内の inetOrgPerson | スコープに入る inetOrgPerson | inetOrgPerson はパスワード ハッシュ同期の対象外 |

- AD のスナップショットを使うと、読んだユーザーからわかることだけを調べる（DN が AD にあるか、グループのメンバーの数と入れ子は調べない）
- `Invoke-CssDiff` の結果とレポート、Web UI の全体実行にも、変更後のスキーマの点検（読んだユーザーからわかる項目）が入る。エラーと警告はコンソールにも出す
- AD を LDAP で読むとき、スコープの OU が AD になければ、警告を出してその OU を読まずに続ける
- Web UI では、全体実行のタブの「スコープと上限の点検」の「点検する」で、変更後のスキーマ（ステージングしていなければ同期ジョブの今のスキーマ）を点検する

### 移行前の突き合わせ（`Invoke-CssDiff -Migration`）

Cloud Sync の構成のルールで、ステージングを始めずにすべてのマッピングを評価し、Entra の今の値（Connect Sync が書いた値）と比べます。
Entra のユーザーは全員を読み、次も調べます。

- Entra で同期しているユーザー（`onPremisesSyncEnabled`）のうち、このルールでは同期の対象にならない人（スコープ外、読んだ AD にいない）
- このルールのスコープに入るユーザーが、Entra のユーザーとソースアンカーで一致するか、UPN だけが同じか、Entra にいないか
- このルールのマッピングにない属性で、Entra に値があるもの（Cloud Sync に移ると、その値は更新されない。調べるのは Graph のユーザーのプロパティになる属性だけ）

```powershell
Connect-CssGraph -TenantId <テナント ID> -ClientId <アプリ ID>   # 構成が複数あるときは -ServicePrincipalId で選ぶ
Invoke-CssDiff -Migration
Invoke-CssDiff -Migration -AfterSchemaPath .\schema-edited.json  # ファイルのスキーマで評価する
```

- ステージング中なら、退避したスキーマと変更後のスキーマを使う。ステージングしていなければ、同期ジョブの今のスキーマを作業フォルダーに保存して使う
- レポートは「移行前の突き合わせ」の形になり、Entra の今の値と違う属性、同期の対象にならない人の一覧、マッピングにない属性を出す
- 移行ツールが作った、まだ有効にしていない構成で使うことを想定している。無効の構成のジョブで動くかは、まだ試していない
- Web UI では、全体実行の「移行前の突き合わせ」を選んでから「全体実行」を押す

## 表示の言語

画面、メッセージ、確認、コマンドのヘルプ、レポートは、日本語と英語で出せます。

| 対象 | 言語の決まり方 |
| --- | --- |
| CLI（メッセージ、確認、エラー） | 環境変数 `CSS_LANGUAGE`（`ja` か `en`）。なければ OS の表示言語（日本語なら日本語、それ以外は英語）。モジュールを読み込んだ後は `Set-CssLanguage en` で変えられ、`Get-CssLanguage` で今の言語を返す |
| Web UI | 起動したときの言語で開く。右上の「English」「日本語」のボタンで切り替える。選んだ言語はブラウザーに保存し、API の応答（確認ダイアログの中身、エラー）も同じ言語になる |
| HTML のレポート | 作ったときの言語（全体実行なら画面の言語）。後から開いても変わらない |
| コマンドのヘルプ | `Get-Help` の中に日本語と英語を並べて書いている |

```powershell
$env:CSS_LANGUAGE = 'en'          # モジュールを読み込む前に
Import-Module ./src/CloudSyncStaging/CloudSyncStaging.psd1
Set-CssLanguage ja                # 読み込んだ後に変える
```

Web UI で選んだ言語は、ブラウザーにポート（`http://127.0.0.1:<ポート>`）ごとに保存します。`Start-CssWebUI` は起動のたびに空いているポートを使うので、
次に起動したときは、起動したときの言語で開きます（いつも同じ言語で開くなら、`CSS_LANGUAGE` を設定するか、`-Port` を固定してください）。

## テスト

```powershell
pwsh -File tests/Run-Tests.ps1                 # オフライン（合成データ。Graph と AD には接続しない。Pode があれば Web UI の待ち受けも試す）
pwsh -File tests/Invoke-E2E.ps1 -TenantId <ID> -ClientId <アプリ ID> -AdSnapshotPath <スナップショット> -WorkspacePath <作業フォルダー> [-AllowWrites]
```

`Invoke-E2E.ps1` は検証テナント用です。`-AllowWrites` を付けると、反映と取り消しを実際に行い、Entra の値が差分の予測どおりに変わるかを確かめます。
