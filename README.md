# CloudSyncStaging

日本語 | [English](README.en.md)

Microsoft Entra Cloud Sync には、Microsoft Entra Connect Sync のステージングモードがない。このツールは、同期ルール（属性マッピングの式、スコープ）の変更が、
どのユーザーのどの属性をどう変えるかを、本番に反映する前に確かめるための「疑似ステージングモード」です。

確かめているあいだは同期ジョブを一時停止しておき、確認が済んだら変更を反映して再開します（または変更を取り消して再開します）。

- 開発の状況: CLI、HTML のレポート、Web UI（式ビルダーを含む）を検証テナントで通しで試した。アプリ登録の準備用のスクリプト、ブラウザーでのサインイン、英語の表示もある。
  スコープと上限の点検、Connect Sync からの移行前の突き合わせもできる（「[スコープと上限の点検、移行前の突き合わせ](#スコープと上限の点検移行前の突き合わせ)」）
- 対象: ユーザーとグループ（グループは「[グループ](#グループ)」。連絡先は対象外）
- 試す環境の作り方とデモの手順: [demo/README.md](demo/README.md)
- ブログ記事（下書き）: [docs/blog/article.md](docs/blog/article.md)。手順ごとのスクリーンショットと動画は [docs/blog](docs/blog/README.md)

![Web UI。上の帯に同期ジョブとステージングの状態、下に式エディター](docs/screenshots/03-staging.png)

## しくみ

| 処理 | 方法 |
| --- | --- |
| スコープ判定（OU、グループ、スコープフィルター） | ローカルで再現する |
| 紐付け | ソースアンカー（mS-DS-ConsistencyGuid、なければ objectGUID の Base64）と Entra の onPremisesImmutableId |
| 属性の式 | `[属性]` と定数はローカルで、関数は Graph の parseExpression API で評価する。式と入力の組み合わせでキャッシュし、キャッシュにない呼び出しは評価の前にまとめて並列で行う。人数が多いときは、関数もローカルで評価（シミュレーション）し、API ではサンプルだけを確かめられる（「[式の評価のしかた](#式の評価のしかた)」） |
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

- グループを評価するときは、委任のアクセス許可 GroupMember.Read.All（管理者の同意）も要る（「[グループ](#グループ)」）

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
| （グループを評価するとき）API のアクセス許可 | Microsoft Graph の委任のアクセス許可 GroupMember.Read.All と、その管理者の同意 | Entra のグループとメンバーの読み取り。スクリプトでは `-IncludeGroups` で足す |

シークレットや証明書は作りません（パブリック クライアントなので要りません）。
アクセス許可は委任なので、サインインした人のロールで許される範囲でしか操作できません。式の評価（parseExpression）にも、同期ジョブを止めたりルールを書き換えたりするのにも、
ハイブリッド ID 管理者、アプリケーション管理者、クラウド アプリケーション管理者のどれかのロールが要ります（[parseExpression](https://learn.microsoft.com/graph/api/synchronization-synchronizationschema-parseexpression)）。差分を見るだけの人にも、このロールが要ります。

### スクリプトで作る（`tools/Register-CssApp.ps1`）

```powershell
./tools/Register-CssApp.ps1 -TenantId <テナント ID>                          # アプリ登録「CloudSyncStaging」を作り、確認の後に管理者の同意を与える
./tools/Register-CssApp.ps1 -TenantId <テナント ID> -ClientId <アプリ ID>    # ポータルで作ったアプリ登録の設定と同意を確かめ、足りないものだけを直す
./tools/Register-CssApp.ps1 -TenantId <テナント ID> -WhatIf                   # 何を作り、何に同意するかだけを見る（サインインと読み取りはする）
./tools/Register-CssApp.ps1 -TenantId <テナント ID> -ClientId <アプリ ID> -IncludeGroups   # グループを評価するためのアクセス許可 GroupMember.Read.All も足す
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
サインイン済みの PowerShell で `Start-CssWebUI` を実行すると、今のサインインを使います（`-IncludeGroups` を付けてもサインインし直しません）。
グループを読むアクセス許可を足すときは、新しい PowerShell で起動してください。

## 使い方（Web UI）

```powershell
Import-Module ./src/CloudSyncStaging/CloudSyncStaging.psd1
Start-CssWebUI -TenantId <テナント ID> -ClientId <アプリ ID>            # サインインして、既定のブラウザーで開く
Start-CssWebUI -AdSnapshotPath .\ad-snapshot.json                      # Connect-CssGraph の後。AD に届かないとき
Start-CssWebUI -ThrottleLimit 16                                       # 単体テストと全体実行で parseExpression を並列で呼ぶ数（既定 8）
Start-CssWebUI -TenantId <テナント ID> -ClientId <アプリ ID> -IncludeGroups   # グループも評価する（GroupMember.Read.All も求める）
```

| 画面 | できること |
| --- | --- |
| 右上の「対象」（全タブ共通） | 評価するオブジェクトを、ユーザーとグループで切り替える（「[グループ](#グループ)」） |
| 上の帯（全タブ共通） | 同期ジョブの状態（有効・一時停止、最後の実行、隔離）、停止からの経過時間（1 時間を超えると赤）、ステージングの状態。ステージング開始、反映して再開、取り消して再開、一時停止、再開 |
| 式エディター | マッピングの一覧と式の編集。入力を止めると、サンプルのユーザーでの変更前の結果、編集中の式の結果、Entra の現在値を並べて出す。保存すると変更後のスキーマ（`schema-proposed.json`）の users と inetOrgPersons の両方に入る。式ビルダーで関数を選んで式を組み立てられる。変更後のスキーマを JSON で読み込む・書き出すこともできる |
| 単体テスト | 1 人について、スコープ、紐付け、属性ごとの変更前後と Entra の現在値 |
| 全体実行 | スコープに入りうる全員を評価して進捗を出し、HTML のレポートを画面の中に開く（JSON と CSV も作る）。「変わらない属性とユーザーも入れる」を選ぶと、変わらない属性の行と、変化なしのユーザーもレポートに入れる。「移行前の突き合わせ」を選ぶと、`Invoke-CssDiff -Migration` と同じ評価をする。「評価のしかた」「式ごとのサンプル数」「対象の OU」で、評価のしかたと評価するユーザーを選ぶ（「[式の評価のしかた](#式の評価のしかた)」）。上の「点検する」で、スコープと上限を点検する |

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
Invoke-CssDiff -SearchBase 'OU=Pilot,DC=contoso,DC=com'   # 評価するユーザーを OU で絞る（AD のスナップショットのユーザーも絞る）
Invoke-CssDiff -EvaluationMode Sample               # 式ごとにサンプルを API で確かめ、残りはシミュレーション（「式の評価のしかた」）

# 4. 反映（PUT して再開）か、5. 取り消し（退避したスキーマを PUT して再開）
Publish-CssStaging      # -Restart でやり直して再開、-NoResume で止めたまま（「再開の方法」）
Undo-CssStaging
```

`Test-CssUser` と `Invoke-CssDiff` は、キャッシュにない parseExpression の呼び出しを、評価の前にまとめて並列で行います（同じ式と入力は 1 回だけ）。
検証テナントでは、ユーザー 1 人のすべてのマッピング（API 61 回）が、1 件ずつで 112 秒、並列 4 本で 25 秒、8 本で 10.5 秒でした（429 は返りませんでした）。
429 が返ったときは、Retry-After に従って待ってから呼び直します。

### 式の評価のしかた

関数の式は、parseExpression で評価するのがいちばん確かです。ただし式と入力の組み合わせごとに 1 回呼ぶので、人数とマッピングが多いと時間がかかります
（検証テナントでは、並列 8 本で 1 秒に約 8.7 回）。`Invoke-CssDiff` と Web UI の全体実行では、評価のしかたを 3 つから選べます。

| 評価のしかた | 動き | 向く場面 |
| --- | --- | --- |
| `Api`（既定） | すべての組み合わせを parseExpression で評価する。保存した結果にない呼び出しが 2,000 回以上なら、かかる時間の見込みを警告に出し、`-SearchBase` で OU に絞るか、ほかの評価のしかたを勧める | 評価するユーザーを OU などで絞ったとき。反映の前の最後の確認 |
| `Sample` | 全員をローカルで評価（シミュレーション）し、式ごとにサンプル（既定 20 件）を parseExpression でも評価して比べる。サンプルがすべて一致した式は、残りをシミュレーションの値にする。1 件でも違った式は、すべて parseExpression で評価し直す | 人数が多く、サンプルで確かめながら時間を減らしたいとき（サンプルに選ばれなかった入力での違いは見つからない） |
| `Simulate` | 全員をローカルで評価（シミュレーション）し、式ごとに少し（既定 5 件）だけ parseExpression でも評価して確かめる。違ったものはその値に置き換えて警告を出すが、同じ式のほかの値はシミュレーションのまま | 影響の範囲を素早く見積もるとき。`-SampleSize 0` なら parseExpression では確かめない。サインインしていなければ parseExpression をまったく呼ばない |

```powershell
Invoke-CssDiff -SearchBase 'OU=Pilot,DC=contoso,DC=com'   # Api のまま、評価するユーザーを OU で絞る
Invoke-CssDiff -AllMappings -EvaluationMode Sample         # 式ごとに 20 件を parseExpression で確かめ、残りはシミュレーション
Invoke-CssDiff -EvaluationMode Simulate -SampleSize 0      # parseExpression では確かめない（サインインしていなければ parseExpression を呼ばない）
```

- サンプルは、式の中で通った分岐（IIF のどちらに進んだか、Coalesce と Switch のどれを選んだか）と、入力の値の形（値がないか、値の数、長さ、前後の空白、ASCII 以外の文字や記号を含むか、数字だけか、式の中の文字列と同じか、含むか）が違うものから先に選ぶ。
  保存した parseExpression の結果（`cache/parse-cache.json`）にある組み合わせは、呼ばずにサンプルとして使う
- シミュレーションできない式（確かめていない関数、parseExpression が解析で失敗する式など）は、どの評価のしかたでも parseExpression で評価する。
  サインインしていない `Simulate` では、評価できない（エラー）として出す
- 結果（`Evaluation`）とレポートの「評価のしかた」に、式ごとの組み合わせの数、保存した結果、シミュレーション、parseExpression、サンプル、違ったサンプルの数と、違った例を出す
- 単体テスト（`Test-CssUser`、Web UI の単体テスト）は、いつも parseExpression で評価する

合成の 5 万人で、Department の式と DisplayName の式（`Join(" ", [givenName], [sn])`。人ごとに値が違う）を変えて数えると、`Api` は parseExpression を 84,087 回呼びます（Department の分は 80 回。並列 8 本で約 2.7 時間）。
`Sample` は 80 回（Department と DisplayName の変更前と変更後の式 4 つ × 20 件）で、ローカルの処理（parseExpression は即答の模擬、並列 1 本、Entra とは比べない）は約 9 分でした。シミュレーターは 1 回 0.8〜2 ms です。

#### シミュレーター

シミュレーター（`Private/Simulate.ps1`）は、Cloud Sync の式の関数をローカルで再現します。動きは、検証テナントの parseExpression に 975 の試験の式を送って記録した結果
（`tests/conformance/recorded.json`）に合わせました。試験の式には、Microsoft Learn の 3 つのリファレンス（[Cloud Sync の式](https://learn.microsoft.com/entra/identity/hybrid/cloud-sync/reference-expressions)、
[アプリのプロビジョニングの式](https://learn.microsoft.com/entra/identity/app-provisioning/functions-for-customizing-application-data)、
[Connect Sync の関数](https://learn.microsoft.com/entra/identity/hybrid/connect/reference-connect-sync-functions-reference)）の例と仕様と、Connect Sync の同期規則から変換した式も入れています。
記録のうち、シミュレーションできる 932 件はすべて一致します。既定のスキーマの式は、すべてシミュレーションできます。
検証テナントの実際のスキーマ（すべてのマッピング、式 62 個）とユーザーでも、`Sample` で 84 の組み合わせをすべて parseExpression と比べ、違いはありませんでした。

- 合わせた動きの例: 属性名は大文字と小文字を区別し、`=` は区別しない。比較は IIF の最初の引数でだけ使える。IIF と Coalesce は複数値の先頭だけを返す。
  IIF は選んだ枝だけを評価するが、Coalesce、Switch（既定の値、キー、値）、Join は引数をすべて評価し、どれかが失敗すると、選ばない引数でも式全体が失敗する。
  Join は値のないものと空の文字列を飛ばす。FormatDateTime はインバリアント カルチャで読み書きし、時差の付いた時刻は UTC に直す（サーバーの時刻が UTC のため。書式の `zzz` は `+00:00` になる）
- 日付の関数: CDate と DateAdd は `M/d/yyyy h:mm:ss tt`（UTC）の文字列を返す。DateDiff は差を単位で割って四捨五入する（偶数への丸めで、2.5 週は 2）。
  間隔は大文字と小文字を区別し、`q`（四半期）は使えない
- Connect Sync にだけある関数（Right、UCase、CRef、Contains など）は、parseExpression と同じ「認識されない関数」のエラーを、同じ位置と名前で返す
- シミュレーションしないもの: 値が時刻や乱数、テナントで決まる関数（Now、RandomString、SelectUniqueValue、DefaultDomain など）、年のない日付（今年が入る）、
  DateDiff の `m` と `yyyy` で 1 か月や 1 年の長さの取り方で結果が変わる差、parseExpression が解析で失敗する式（引数の数の誤りなど）。これらは parseExpression で評価する
- 試験の式は `tests/conformance/Cases.ps1` にある。記録し直すときは `pwsh -File tests/conformance/Record-Conformance.ps1 -TenantId <ID> -ClientId <アプリ ID>`
  （parseExpression を呼ぶだけで、Graph には書き込まない）
- objectSid は、実際の同期と同じく SID のバイナリ（Base64）で式に渡す（StringFromSID は、`S-1-5-…` の文字列には値を返さない）

#### Learn の例で、Cloud Sync では動かないもの

Learn の [Cloud Sync の式のリファレンス](https://learn.microsoft.com/entra/identity/hybrid/cloud-sync/reference-expressions) の例のうち、次のものは parseExpression で例のとおりになりません
（2026-12-20 Zava で記録）。右の列に挙げた書き方は、どれも Zava の parseExpression で例と同じ結果になりました。「なし」の二つは、例と同じ結果になる書き方を見つけていません。

| Learn の例 | parseExpression の結果 | 例と同じ結果になる書き方 |
| --- | --- | --- |
| `BitAnd(&HF, &HF7)` | `Unexpected input`。`&H` の 16 進数は書けない | `BitAnd("15", "247")`（7） |
| `CBool([attrib1] = [attrib2])` | `The function has too many parameters`。比較は IIF の最初の引数でだけ使える | `IIF([attrib1] = [attrib2], "True", "False")` |
| `DNComponent(CRef([dn]),1)` | CRef が認識されない関数 | `DNComponent([dn], 1)` |
| `IIF([employeeType]="Intern","t-" & [alias],[alias])` | `Unexpected input`。`&` で文字列をつなげない | `IIF([employeeType]="Intern", Join("", "t-", [alias]), [alias])`（`Append("t-", [alias])` でもよい） |
| `InStr("repEated","e",3,vbBinaryCompare)` | `Unexpected input`。`vbBinaryCompare` は名前のままでは書けない。文字列にするとエラーにはならないが、値なしになる | `InStr("repEated", "e", 3)`（7。大文字と小文字を区別する） |
| `Mid(Item([proxyAddresses],Contains([proxyAddresses], "SMTP:")),6)` | Contains が認識されない関数 | なし（Contains は Cloud Sync にない） |
| `FormatDateTime([extensionAttribute1], "yyyyMMddHHmmss.fZ", "yyyy-MM-dd")` | エラー。2 つ目の引数を、日時の解釈のしかた（dateTimeStyles）として読む | `FormatDateTime([extensionAttribute1], , "yyyyMMddHHmmss.fZ", "yyyy-MM-dd")`（引数は 4 つ） |
| `Split([extensionAttribute5], ",")` | 2 つ目の値の先頭に空白が残る（`" PermissionSetTwo"`） | `Trim(Split([extensionAttribute5], ","))` |
| `SelectUniqueValue(…)` | 候補をすべて複数値で返す（ディレクトリで重ならないかは確かめない） | なし（Learn にも、Workday と SuccessFactors から AD へのプロビジョニングでだけ使えるとある） |

Replace の replacementAttributeName（6 番目の引数）は、Cloud Sync の式のリファレンスの説明と動きが違います（アプリのプロビジョニングの式のリファレンスの説明とは同じ）。Cloud Sync の説明では「source に値があれば、regexPattern を source に当てて、
regexGroupName の部分を replacementAttributeName の値で置き換える」とありますが、記録した動きは次のとおりです。

- source に空白でない値があれば、source をそのまま返す
- source に値がない（または空白だけ）なら、replacementAttributeName に書いた名前の属性の値に regexPattern を当て、regexGroupName の部分を返す
- 引数の値を属性の名前として使う。アプリのプロビジョニングのページの例 `Replace([telephoneNumber], , "…", "phoneNumber", , [mobile], )` は、
  mobile の値（電話番号）を属性の名前として探すので、期待どおりにならない。`"mobile"` と文字列で書くと、mobile の値から番号を取り出せた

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
| `schema-proposed.json` | 変更後のスキーマ（`Set-CssUserMapping` か式エディターで編集する。`Import-CssProposedSchema`、「JSON を読み込む」、「Connect の規則を読み込む」で置き換える） |
| `schema-*-live-import.json` | ジョブのスキーマを取り込んだときのスキーマ（反映のとき、その後にジョブのスキーマが変わっていないかを確かめる） |
| `backups/` | PUT の直前に退避したスキーマと、読み込みで置き換える前の `schema-proposed.json` |
| `cache/parse-cache.json` | parseExpression の結果のキャッシュ |
| `reports/` | 差分の HTML、JSON、CSV |
| `connect-import/` | `ConvertFrom-CssConnectSyncRule` が書き出す、変換したスキーマ、規則ごとの結果、元にした同期ジョブのスキーマ（`schema-connect-<日時>-base.json`） |

作業フォルダーにはテナントのスキーマや、ユーザーの属性値が入ります。共有するときは注意してください。

### AD のスナップショット

```powershell
# ドメインのマシンで（Windows PowerShell 5.1 でよい。src/CloudSyncStaging/Private の AdReader.ps1 と I18n.ps1 を同じフォルダーに置く）
.\Export-CssAdSnapshot.ps1 -Path .\ad-snapshot.json -SchemaPath .\schema-baseline.json, .\schema-proposed.json
```

- `-IncludeGroups` を付けると、グループと、グループの式とスコープが参照する属性も入れる（グループを評価するとき）
- 入るのは、`-SchemaPath` のスキーマのスコープの OU にいるユーザーと、式とスコープが参照する属性。どれかのスキーマが OU で絞っていなければ、ドメイン全体を読む。`-SearchBase` で読む場所を指定できる（例：`-SearchBase 'DC=example,DC=com'`。DN はカンマを含むので引用符で囲む）
- 変更後のルールで新しい属性を参照したときや、スコープの場所を広げたとき（OU を足す、OU で絞るのをやめる）は、書き出し直す。同じパスに上書きすれば、Web UI は起動し直さなくても次の評価から読み直す
- スナップショットにない属性は値がないものとして評価し、警告を出す。スナップショットが読んでいない OU がスコープにあれば、そこにいるユーザーは評価に入らないので、警告を出す
- `Invoke-CssDiff -SearchBase` は、スナップショットのユーザーも、その OU の中にいる人に絞る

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
| スコープの OU とグループが AD にあるか | DN が AD にあるか。OU とグループに、読んだユーザーがいるか | OU やグループの名前を変えても、同期ジョブは気づかず、隔離にもならずに正常のまま。OU の名前を変えたり移したりしても、同期したユーザーは消えない。スコープのグループを消しても、そのメンバーは消えない |
| グループのメンバー | 直接のメンバーの数。入れ子のグループと、そのグループを通してだけメンバーになっているユーザーの数 | グループのスコープの差分同期は 5 万メンバーまで。入れ子のグループのメンバーはスコープに入らない |
| オブジェクトの数 | スコープに入るユーザーの数。`-CountDomain` で、ドメインのユーザー、グループ、連絡先の数 | ドメインあたり 15 万オブジェクトまで |
| スコープ内の inetOrgPerson | スコープに入る inetOrgPerson | inetOrgPerson はパスワード ハッシュ同期の対象外 |

- AD のスナップショットを使うと、読んだユーザーからわかることだけを調べる。OU とグループが AD にあるかは、そこに読んだユーザーがいるかで判断する（DN を AD で引かない）。グループのメンバーは、読んだユーザーのうちの直接のメンバーだけを数え、入れ子は調べない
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

## Connect Sync の同期規則から移行ルールを作る（`ConvertFrom-CssConnectSyncRule`）

Connect Sync の Synchronization Rules Editor（同期規則エディター）で足した同期規則を、Cloud Sync の属性マッピングの式とスコープフィルターに書き換えます。
元にするのは、Synchronization Rules Editor の Export（エクスポート）で書き出した PowerShell のスクリプト（.ps1）です。
ツールはこのスクリプトを PowerShell の構文として読むだけで、実行しません。
Cloud Sync で書けないものは変換せずに、規則の名前、ファイルの行、理由を警告に出します。

```powershell
# Connect Sync のサーバーで、Synchronization Rules Editor の規則を選んで Export を押し、.ps1 を .\rules に保存しておく
Connect-CssGraph -TenantId <テナント ID> -ClientId <アプリ ID>
ConvertFrom-CssConnectSyncRule -Path .\rules        # .\rules の直下の .ps1 をすべて読む。元はステージング中なら変更後のスキーマ、でなければ同期ジョブの今のスキーマ
ConvertFrom-CssConnectSyncRule -Path .\rules -SchemaPath .\schema.json -ObjectType User -WhatIf   # 保存したスキーマを元に、ユーザーの規則だけを変換し、警告と件数だけを見る（書き出さない。サインインしていれば parseExpression は呼ぶ）
```

- `-Path` には、.ps1 のファイル、フォルダー、`.\rules\*.ps1` のようなワイルドカードを指定できる
- 書き出すのは、作業フォルダーの `connect-import` に、変換したスキーマ（`schema-connect-<日時>.json`）と、規則ごとの結果（`schema-connect-<日時>.report.json`）。同期ジョブのスキーマを元にしたときは、それも `schema-connect-<日時>-base.json` として保存する。
  `-OutputPath` を指定すると、スキーマはそのパスに、ほかのファイルはその隣に書き出す。Graph に書き込むことはない（式を解析するのに parseExpression を呼ぶ）
- サインインしていないときは、`-SchemaPath` を指定するか、ステージング中である必要がある（どちらでもなければ、何も書き出さずに止まる）。
  変換した式に parseExpression で解析する式があれば、スキーマは作らずに、規則ごとの結果だけを書き出す（式が `[属性]`、`%DomainFQDN%` のような変数、文字列の定数だけのときと、スコープだけを変えるときは、スキーマも書き出す）
- スキーマを書き出したときは、次の手順も出す。ステージング中なら `Import-CssProposedSchema -Path <書き出したスキーマ>` で変更後のスキーマに読み込み、`Invoke-CssDiff` で差分を確かめる。
  ステージングしていなければ `Invoke-CssDiff -BeforeSchemaPath <元にしたスキーマ> -AfterSchemaPath <書き出したスキーマ>` で差分を確かめる。`-Migration` を付けると移行前の突き合わせになり、すべてのマッピングを評価して Entra の今の値（Connect Sync が書いた値）と比べ、同期の対象にならない人とマッピングにない属性も調べる
- Web UI では、ステージング中に式エディターの「Connect の規則を読み込む」で .ps1 を選ぶ。変換の結果（変換できないもの、動きが違うことがあるもの）と、ステージング開始時からの変更を確認ダイアログに出し、「読み込む」で変更後のスキーマにする（前の変更後のスキーマは作業フォルダーの `backups/` に退避する）。
  Web UI から読み込むときは、`connect-import` のファイルは作らない

変換するのは、標準ではない（ImmutableTag が空の）、有効な規則のうち、AD から受け取る規則（Inbound）と Entra に送る規則（Outbound）で、オブジェクトの種類がユーザー（user、inetOrgPerson）とグループのものです。

どちらのコネクタの規則かは、`-AdConnectorId` と `-EntraConnectorId` に指定したコネクタの ID（規則の `-Connector` の値）、スクリプトの中で Entra のコネクタと分かる名前、規則の名前（`In from AD`、`Out to AAD` など）の順に決めます。
どれでも決まらない規則は、受信なら AD から受け取る規則、送信なら Entra に送る規則として扱い、注記を付けます（状態は Approximate）。Web UI では、コネクタの ID を指定できません。
Synchronization Rules Editor の Export は、コネクタを ID（`-Connector '<GUID>'`）だけで書き、名前は入れません。コネクタの ID は、Connect Sync のサーバーで `Get-ADSyncConnector | Select-Object Name, Identifier` で確かめられます。

Synchronization Rules Editor で標準の規則を編集すると、規則が複製され（ImmutableTag が空で、既定では名前に `- Cloned -` が入る）、元の規則は無効になります。
複製には、編集しなかった属性の流れと紐付けの条件も入ります。ツールは、向き、オブジェクトの種類、規則のスコープ、属性の流れ（または紐付けの条件）が標準の規則と同じものを変換せず、今の Cloud Sync の式のままにします（変換しないものとして数え、警告は出しません）。
ただし、優先順位は残します。同じ属性に流す規則のうち、その流れより優先順位の低いものは、その流れが値を返さないときだけ使われるので、その流れを今の Cloud Sync の式として、優先順位の順に重ねます（注記に出す）。
送信の規則の流れが、メタバースの同じ属性をそのまま流すもの（Direct か、`IIF(IsNullOrEmpty([x]),IgnoreThisFlow,[x])`）なら、その位置に受信の規則の結果と今の式が入り、それより優先順位の低い送信の規則の式は、今の式が値を返さないときだけ使います。
読んだファイルの中の有効な標準の規則のうち、AD から受け取る規則と Entra に送る規則も、同じく優先順位の位置に置きます（Entra から受け取る規則、例えば `In from AAD - User Join` の優先順位は残りません）。
無効になった元の規則が同じファイルにあれば、元の規則にあって複製にない属性の流れ（複製で消したもの）を警告に出します。Connect では、ほかの規則が流さなければその属性は流れなくなりますが、ツールは Cloud Sync のマッピングを消さず、今の式のままにします。
標準の規則は、Entra Connect Sync 2.6.92.0 の標準の規則（AD から受け取るユーザーとグループの規則と、Entra に送るユーザーとグループの規則）と、読んだファイルの中の標準の規則（ImmutableTag がある規則）を使います。
ほかの版の Connect Sync では、規則をすべて選んで Export したファイル（標準の規則と、無効になった元の規則も入る）を読むと、その版の標準の規則と比べられます。
組み込みの標準の規則は、比べるための鍵（SHA-256）だけを `src/CloudSyncStaging/Private/ConnectStandard.ps1` に持ち、規則の中身は入れていません（`tools/Build-ConnectStandardKeys.ps1` で、書き出した標準の規則から作ります）。

| 規則の中身 | Cloud Sync でのしかた |
| --- | --- |
| 属性の流れ（Direct、Constant、Expression） | 送り先の Entra の属性のマッピングの式にする。同じ属性を変える規則が複数あれば、Entra に送る規則、AD から受け取る規則の順に、それぞれ優先順位の順で `Coalesce` で重ね、最後に今の式に戻す（Connect では、値を返さない規則の次の規則が使われるため）。規則のスコープの条件は `IIF` の条件にする |
| Connect の式の関数 | 同じ動きの Cloud Sync の関数にする（`UCase` は `ToUpper`、`&` のつなぎは `Join("", …)`、`Switch` は `IIF` を重ねた式など） |
| 送信の規則が読むメタバースの属性 | Cloud Sync に当たる属性がないものは、それを作る受信の規則が 1 つで、スコープの条件がなく、式に NULL、IgnoreThisFlow、AuthoritativeNull がない（いつも値を返す）ときだけ、その式に置き換える。ほかのメタバースの属性は、同じ名前の AD の属性として読む（Connect の受信の規則で変えた値にはならない。注記に出す） |
| cloudFiltered を True にする規則（同期しない条件） | 条件を否定して、今のスコープフィルターのグループごとに足す |
| cloudFiltered を False にする規則（同期するものを選ぶ条件） | 優先順位の順に見て、その規則の条件から、優先順位が上の規則の条件を除いたものを足す（どの規則にも当てはまらないものは、今までどおり同期する）。Connect ではこの規則が標準の除外（重要なシステム オブジェクトなど）より優先されるが、変換したスコープは Cloud Sync の今の除外を残す（注記に出す） |
| 送信の規則のスコープの、標準の条件 | 標準の送信の規則（`Out to AAD` の規則）と、それを複製した規則にある、メタバースの次の属性の条件は、標準の受信の規則が入れる値で決める（注記に出す）。`cloudMastered` と `cloudFiltered` が `True` でない、ユーザーの `accountEnabled` がある、グループの `sourceAnchor` がある、はいつも成り立つので、条件から除く。ユーザーの `sourceObjectType` が `User`、`sourceAnchor` がある、は、リンクされたメールボックス（`msExchRecipientTypeDetails` が 2）でないことにする（標準の受信の規則は、リンクされたメールボックスにソースアンカーを入れず、Connect は Entra に送らない。Cloud Sync の既定のスコープは除かない）。グループには `sourceObjectType` が入らないので、`sourceObjectType` が値と等しい条件は成り立たない。`sourceObjectType` がほかの種類（`Contact` など）の条件も、成り立たない（その規則は当てはまらない） |
| user と inetOrgPerson | 同じ式を両方のマッピングに入れる。inetOrgPerson だけの規則の属性の流れは、user にも入ってしまうので変換しない |

変換できない主なものは、次のとおりです（警告と、規則ごとの結果に理由を出します）。

- Cloud Sync の式にない関数と書き方: `Right`、`LTrim`、`RTrim`、`PadLeft`、`PadRight`、`InStrRev`、`BitOr`、`CNum`、`CGuid`、`Contains`、`IsEmpty`、`IsDate`、`IsNumeric`、`IsGuid` などの関数、`CRLF`、算術の演算子、`Select`、`Where`、`With` と、その中で使う変数、`InStr` の比べ方の引数、`Split` の数の上限、
  `Replace` の探す文字列か置き換える文字列に `\` を含むもの（`\n` など）、`DateAdd` の `q`
- Cloud Sync で引数の形が違う関数: `FormatDateTime`（Cloud Sync は引数が 4 つで、入力の書式が要る）。手で書き直す
- Cloud Sync のスコープフィルターで書けない条件（cloudFiltered を決める規則のスコープ）: `ISMEMBEROF`（グループのメンバーかどうか。Cloud Sync ではスコープのグループで選ぶ）、`ISIN`、複数値の属性の条件、整数でない値の `GREATERTHAN` と `LESSTHAN`、
  式で決める cloudFiltered、変換するとスコープフィルターのグループが 50 個を超えるもの（このツールの上限）
- 属性の流れの規則のスコープで、`IIF` の条件に書けない条件: `ENDSWITH` と `NOTENDSWITH`（Cloud Sync の式に末尾を比べる関数がない）、`ISMEMBEROF`、`ISIN`、複数値の属性の条件（`ISNULL` と `ISNOTNULL` は書ける）
- 参照の属性（manager など）への流れ。複数値の属性への流れのうち、規則が複数あるか、スコープの条件があるか、値を返さないことがあるもの。送信の規則の cloudFiltered。
  Cloud Sync にないメタバースの属性を、条件つきか複数の規則、または値を返さないことがある式で作り、送信の規則で読むもの
- 規則ごと変換しないもの: 書き戻しと共存のための規則（AD に送る規則、Entra から受け取る規則）、ユーザーとグループ以外（連絡先など）の規則、向き（Direction の Inbound か Outbound か）を読めない規則
- 紐付けの条件（Join）、ソースアンカーを決める規則、値のまとめ方（ValueMergeType の Merge など）、Cloud Sync にない Entra の属性への流れ

無効の規則、標準の規則（ImmutableTag がある規則）、JoinNoFlow の規則（属性を流さない規則。共存のための送信の規則など）、`-ObjectType` で選ばなかった種類の規則は、警告を出さずに「変換しない規則」として数えます（標準の規則は、Cloud Sync の既定のマッピングとスコープに当たります）。
属性の流れのうち、cloudNoFlow（共存のための目印）への流れと、値を返さない（NULL の）式の流れも、警告を出さずに「変換しない」として数えます。

変換できても、動きが違うことがあるものには注記を付けます（状態は Approximate）。例えば、次のようなものです。

- Cloud Sync の式の `=` は大文字と小文字を区別せず、スコープフィルターは区別する（Connect のスコープの比べ方が区別するかは Learn に書かれていない）
- 日時を扱う関数は、Cloud Sync では文字列を受け渡す
- `IgnoreThisFlow` は値なしとして変換する（Connect は今の値を残す）
- 数か `BitAnd` 以外の値を `CBool` に渡す式（Cloud Sync の `CBool` は、`"abc"` のような数でない文字列を True、空の文字列と値なしを False にする）
- 複数の規則を重ねた式（Cloud Sync の Coalesce は引数をすべて評価するので、重ねた式のどれかが失敗すると、優先順位が上の規則が値を返すときも、式全体が失敗する）

変換した式は、parseExpression が認識しない関数を使っていないかをツールのシミュレーターで確かめ、さらに parseExpression で解析できたものだけをスキーマに入れます（どちらかで引っかかれば、変換できないものにします）。
変換は Connect の規則の動きをできるだけ再現するもので、同じ結果になることは保証しません。変換したルールを本番に入れる前に、移行前の突き合わせか、ステージングの全体実行で、Entra の今の値と比べて確かめてください。
検証環境の Entra Connect Sync 2.6.92.0 で書き出した規則で試しました（2026-12-20）。標準の規則 49 個、それを Synchronization Rules Editor で編集したときと同じ形で複製した 49 個、そのうち 2 つの属性の流れだけを変えたもの、よくある変更を書いた規則 5 個です。
複製では、標準の規則と同じ 561 の属性の流れはどれも変換されず、変えた 2 つだけが変換されました。変換した式は、検証テナントの parseExpression がすべて受け付け、入力を変えてシミュレーターと比べた結果も一致しました。

## グループ

ユーザーと同じしかたで、グループのマッピング（AD の group から Entra の Group）の変更も確かめられます。CLI では `-ObjectType Group` を付け、Web UI では右上の「対象」で「グループ」を選びます。

```powershell
Connect-CssGraph -TenantId <テナント ID> -ClientId <アプリ ID> -IncludeGroups   # グループとメンバーを読むアクセス許可（GroupMember.Read.All）も求める
Get-CssUserMapping -ObjectType Group
Set-CssUserMapping -ObjectType Group -TargetAttribute Description -Expression 'Left(Trim([description]), 448)'
Test-CssGroup -Identity Sales -AllMappings       # 1 個。sAMAccountName、DN、cn で探す
Invoke-CssDiff -ObjectType Group                 # スコープに入りうるグループすべて
Invoke-CssDiff -ObjectType Group -Migration      # 移行前の突き合わせ（グループ）
Get-CssAdGroup -Identity Sales                   # AD のグループを読む（読み取りだけ）
```

| 処理 | グループでのしかた |
| --- | --- |
| スコープ判定 | group の object mapping のスコープフィルターと、構成の OU・グループのスコープ。グループのスコープに指定したグループそのものが同期されるかは Learn に書かれていないので、「判定できない」とする |
| 紐付け | SID（AD の objectSid と Entra の onPremisesSecurityIdentifier）。スキーマの紐付けの属性は OnPremisesObjectIdentifier（objectGUID）だが、Graph のグループにはこれにあたるプロパティがないため、Entra のグループは SID で探す |
| メンバー（Member） | AD の member の DN を、同期の対象になるものだけにして比べる。ユーザーはユーザーのルールで、グループはグループのルールでスコープを判定する。スコープ外のメンバーと、読んでいないメンバーは、数を注記に出す（スコープの OU の外の DN は、スコープ外として数える）。Entra のメンバーは、ユーザーはソースアンカー（onPremisesImmutableId）、グループは SID で AD の DN に戻す。Entra だけのメンバー（クラウドのユーザーなど）はそのまま出し、連絡先とデバイスは数だけを出す |
| Entra の値 | Graph の group のプロパティ（displayName、description、mail、mailNickname、proxyAddresses、securityEnabled、onPremisesSecurityIdentifier、onPremisesSamAccountName など）と比べる。ExtensionAttribute1〜15 は onPremisesExtensionAttributes と比べるが、Cloud Sync がグループに書くかは確かめていない（注記に出す）。mailNickname（Alias）は、式の結果が空なら Entra が表示名の空白を _ にした値を入れるので、その値なら Entra で変わるとしない |
| 点検 | スコープに入るグループの数、直接のメンバーが 5 万を超えるグループ（[FAQ](https://learn.microsoft.com/entra/identity/hybrid/cloud-sync/reference-cloud-sync-faq) の OU のスコープでの上限）、グループのスコープに指定したグループそのもの |
| 移行前の突き合わせ | Entra で同期しているグループのうち、このルールでは同期の対象にならないもの（スコープ外、読んだ AD にない）と、マッピングにない属性で Entra に値があるもの |

- メンバーを比べるため、グループを評価するときはスコープのユーザーも読む（AD のスナップショットは、ユーザーとグループの両方を入れる。`Export-CssAdSnapshot -IncludeGroups`）
- Entra のグループとメンバーを読むには、委任のアクセス許可 GroupMember.Read.All と、その管理者の同意が要る（Group.Read.All か Directory.Read.All でもよい）。
  トークンにないとき、CLI はサインインのし直し方を出して止まる（`-SkipEntra` を付けると、Entra と比べずに続ける）。Web UI は Entra と比べずに、警告を出す
- メンバーは `GET /groups/{id}/members` で読む。`$select` を付けるには高度なクエリ（`ConsistencyLevel: eventual` と `$count`）が要り、その索引には最近の変更がまだ入っていないことがある（[List group members](https://learn.microsoft.com/graph/api/group-list-members)）
- AD の member は、値が多いと一度に返らないので、範囲を指定して（`member;range=`）残りを読む
- `Set-CssUserMapping -ObjectType Group` は、group の object mapping だけを変える（ユーザーのように 2 つに同じ式を入れることはない）
- 検証テナントで、グループ 2 つ（1 つは入れ子）を実際に同期させて試した（2026-12-20）。Entra の属性とメンバーは、ツールの評価と一致した。グループのスコープと、多数のグループやメンバーでの動きは試していない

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
pwsh -File tests/Run-Tests.ps1                 # オフライン（合成データ。Graph と AD には接続しない。Pode があれば Web UI の待ち受けも試す。シミュレーターは parseExpression の記録と突き合わせる）
pwsh -File tests/Invoke-E2E.ps1 -TenantId <ID> -ClientId <アプリ ID> -AdSnapshotPath <スナップショット> -WorkspacePath <作業フォルダー> [-AllowWrites]
```

`Invoke-E2E.ps1` は検証テナント用です。`-AllowWrites` を付けると、反映と取り消しを実際に行い、Entra の値が差分の予測どおりに変わるかを確かめます。
