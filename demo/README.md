# デモ環境

CloudSyncStaging を試すための、検証用の環境の作り方とデモの手順です。本番のテナントと AD では行わないでください。
デモでは同期ジョブの一時停止・再開と、スキーマの更新（PUT）を実際に行います。

## 構成

| 置き場所 | 用意するもの |
| --- | --- |
| AD | 検証用のドメイン。デモ用の OU とユーザー（`New-CssDemoAdData.ps1` で作る） |
| エージェントのサーバー | ドメインに参加した Windows Server に、Cloud Sync のプロビジョニング エージェントを入れる |
| Entra ID | 検証用のテナント。Cloud Sync の構成（スコープは OU「CloudSync Pilot」だけ） |
| Entra ID | アプリ登録（パブリック クライアント。リダイレクト URI は `http://localhost`。CloudSyncStaging がブラウザーでサインインする）。`tools/Register-CssApp.ps1` で作れる（リポジトリの [README の「事前準備（アプリ登録）」](../README.md#事前準備アプリ登録)） |
| ツールを動かす PC | PowerShell 7.5 以降、Pode（Web UI を使うとき）。AD に届かなければ、AD のスナップショットを使う |

## 1. AD にデモ用の OU とユーザーを作る

ActiveDirectory モジュールのあるマシン（ドメイン コントローラーなど）で実行します。Windows PowerShell 5.1 でも動きます。

```powershell
.\New-CssDemoAdData.ps1 -WhatIf     # 何を作るかを確かめる
.\New-CssDemoAdData.ps1             # 作る（確認を求める）
```

| OU | ユーザー | デモでの役割 |
| --- | --- | --- |
| CloudSync Pilot | cs-user01〜05 | Cloud Sync のスコープに入るユーザー。cs-user03 は無効、cs-user04 の部署は前後に空白（`Trim` の例）、cs-user05 はメールがない |
| CloudSync Pilot 2 | cs-user06、cs-user07 | 最初はスコープの外。OU を足すと「新規作成」になる |
| CloudSync Pilot 2 | svc-backup | サービス アカウント。スコープフィルターで除く例 |

パスワードはユーザーごとの乱数で、表示も保存もしません。同じ名前のユーザーや OU がすでにあれば、作らずに使います。

## 2. Cloud Sync を構成する

Microsoft Learn の手順（「Microsoft Entra Cloud Sync のインストールと構成」）に沿って、エージェントを入れ、構成を作ります。

- スコープは「選択した組織単位」で、`OU=CloudSync Pilot` だけにする
- 構成を有効にして、1 回同期する（cs-user01〜05 が Entra に作られる）
- デモの前に、同期ジョブを動かしておく（止まっていても、デモの中で止めて、反映や取り消しで再開する）

## 3. アプリ登録を作る

委任のアクセス許可は、Microsoft Graph の Synchronization.ReadWrite.All、Application.Read.All、User.Read.All です。
パブリック クライアント フローを許可し、管理者の同意を与えます。
`spike/New-PermissionTestApp.ps1` を使うと、このアクセス許可だけを要求するアプリ登録を作れます（同意はサインインのときに行います）。

```powershell
../spike/New-PermissionTestApp.ps1 -TenantId <テナント ID> -Scopes Synchronization.ReadWrite.All, Application.Read.All, User.Read.All -UseDeviceCode
```

## 4. デモ

### シナリオ A: 属性の式を変える（CLI）

`Invoke-CssDemo.ps1` は、ステージング開始 → Department の式の変更 → 差分の確認 → 反映 → 取り消し を、段ごとに Enter を待ちながら実行します。
書き込みの前にはツールが確認を求めます。反映と取り消しの後は、次の同期の実行を待って、Entra の値が予測どおりかを表に出します。

```powershell
./Invoke-CssDemo.ps1 -TenantId <テナント ID> -ClientId <アプリ ID>
./Invoke-CssDemo.ps1 -TenantId <ID> -ClientId <ID> -AdSnapshotPath .\ad-snapshot.json   # AD に届かないとき
```

### シナリオ A: 属性の式を変える（Web UI）

```powershell
Import-Module ../src/CloudSyncStaging/CloudSyncStaging.psd1
Start-CssWebUI -TenantId <テナント ID> -ClientId <アプリ ID>
```

1. 「ステージング開始」を押す（現行スキーマを退避し、同期ジョブを一時停止する）
2. 式エディターで Department を選び、式を `Join(" ", Trim([department]), "(staged)")` にする。サンプルのユーザーでの結果がその場で変わる。「変更後のルールに保存」を押す
   - 式ビルダーで作るとき: 「式ビルダー」を押し、関数に Join を選ぶ。source1 を「編集中の式」、source2 を「文字列」で `(staged)` にして、「式を置き換える」を押す
3. 単体テストで cs-user01 を評価する。全体実行でレポートを作る
4. 「反映して再開」を押す。次の同期の実行の後、単体テストで Entra の現在値が変わったことを確かめる
5. 「取り消して再開」を押す。次の実行の後、Entra の値が元に戻ったことを確かめる

### シナリオ B: スコープを広げる、除外の条件を足す（ポータルで編集）

ステージング中はジョブが止まっているので、ポータルで構成を編集しても Entra には流れません。
ツールは、ジョブの現行スキーマが退避したスキーマと違えば、それを変更後として評価します。

1. ステージングを開始する（CLI は `Start-CssStaging`、Web UI は「ステージング開始」）
2. ポータルで構成のスコープに `OU=CloudSync Pilot 2` を足す。スコープフィルターに「sAMAccountName が `^svc-` に一致しない」を足す
3. 全体実行（`Invoke-CssDiff`）でレポートを作る。cs-user06 と cs-user07 が「新規作成」、svc-backup はスコープの外のまま、になる
4. 取り消す（ポータルでの編集を、退避したスキーマに戻す）。反映すれば、そのまま本番に流れる

## スクリーンショットを撮る

`Capture-Screenshots.mjs` は、ヘッドレスの Edge で Web UI を操作し、記事用のスクリーンショット（PNG、2 倍の解像度）を撮ります。
式ビルダーが作る式を、サービスの parseExpression が受け付けるかも確かめます（結果は出力フォルダーの `builder-check.json`）。
Graph には書き込みません（同期ジョブが一時停止していなければ中止します）。撮ったものは [docs/screenshots](../docs/screenshots/README.md) にあります。

```powershell
Start-CssWebUI -WorkspacePath .\staging-shots -AdSnapshotPath .\ad-snapshot.json -Port 18961 -NoBrowser   # Connect-CssGraph の後、別のウィンドウで
node .\Capture-Screenshots.mjs http://127.0.0.1:18961/ .\shots
```

## 5. 後片付け

```powershell
.\New-CssDemoAdData.ps1 -Remove     # このスクリプトが作ったユーザーと、空になった OU を消す（目印のないものには触らない）
```

Entra 側は、Cloud Sync の構成、同期で作られたユーザー、アプリ登録を消します。
ツールの作業フォルダー（`staging-demo` など）には、テナントのスキーマとユーザーの属性値が入っています。要らなくなったら消してください。
