# 開発ステップ1: parseExpression の検証

Cloud Sync の同期ジョブに対して parseExpression が使えるか、どの権限が要るかを確かめる。

## ドキュメントで分かったこと（2026-12-18 時点）

出典: [synchronizationSchema: parseExpression](https://learn.microsoft.com/graph/api/synchronization-synchronizationschema-parseexpression?view=graph-rest-1.0)、
[Get synchronizationSchema](https://learn.microsoft.com/graph/api/synchronization-synchronizationschema-get?view=graph-rest-1.0)、
[List synchronization jobs](https://learn.microsoft.com/graph/api/synchronization-synchronization-list-jobs?view=graph-rest-1.0)、
[Understand the Microsoft Entra schema（Cloud Sync）](https://learn.microsoft.com/entra/identity/hybrid/cloud-sync/concept-attributes#view-the-synchronization-schema)

| 操作 | 委任の最小権限 | アプリケーションの最小権限 |
| --- | --- | --- |
| サービスプリンシパルの一覧 | Application.Read.All | Application.Read.All |
| GET synchronization/jobs | Synchronization.Read.All | Application.ReadWrite.OwnedBy |
| GET synchronization/jobs/{id}/schema | Synchronization.Read.All | CustomSecAttributeProvisioning.Read.All |
| POST .../schema/parseExpression | **Synchronization.ReadWrite.All** | Application.ReadWrite.OwnedBy |

- parseExpression の委任権限には読み取り系の選択肢がない。書き込みをしない API だが、トークンには
  Synchronization.ReadWrite.All が要る（アプリケーション権限の Application.ReadWrite.OwnedBy は、
  アプリが所有するサービスプリンシパルにしか効かないため、Cloud Sync の構成には使えない見込み）
- サインインするユーザーのロールは Hybrid Identity Administrator で足りる（ドキュメント上の最小ロール）
- エンドポイントはジョブ用とテンプレート用の2つがある
  （`jobs/{id}/schema/parseExpression`、`templates/{id}/schema/parseExpression`）。
  **Cloud Sync で使えるのはテンプレート用だけ**（実機の結果を参照）
- Cloud Sync 構成のサービスプリンシパルは、表示名・appDisplayName とも AD のドメイン名（例: `ad.murasamelabo.net`）になる。
  見分けるには `applicationTemplateId` が `1a4721b3-e57f-4451-ae87-ef078703ec94` かどうかを見る。
  ジョブの templateId は `AD2AADProvisioning`（ほかに `AD2AADPasswordHash` のジョブもある）。
  ドキュメントにある「Active Directory to Azure Active Directory Provisioning」という名前では見つからなかった
- servicePrincipals の `appDisplayName` は `$filter` に使えない（`Request_UnsupportedQuery` を確認済み）。
  スクリプトでは一覧を取得してクライアント側で絞り込む

ツールへの影響: 「読み取り系の権限だけで動く」は成り立たない見込み。書き込みをしないことは、
トークンの権限ではなくツール側の呼び出し制限（許可リスト）で担保する設計にする。

## 実機で確かめること

[Test-ParseExpression.ps1](Test-ParseExpression.ps1) で次を確認する。

1. 権限: Synchronization.ReadWrite.All で通るか。読み取り系だけ（Synchronization.Read.All）で拒否されるか
2. 基本動作: 属性参照、任意の関数（Join、IIF）、構文エラー、存在しない属性、複数値属性（proxyAddresses）
3. testInputObject.definition と targetAttributeDefinition を渡したときに結果が変わるか
4. 現行スキーマのユーザーマッピング全件を、AD の属性名のサンプルユーザーで評価できるか
5. 連続で呼んだときの所要時間と、429（スロットリング）が出るか

### 安全策

- 呼び出す API は許可リストで制限する。GET は servicePrincipals、jobs、jobs の schema、templates の一覧のみ。
  POST はジョブとテンプレートの parseExpression のみ。
  スキーマの PUT、ジョブの start / restart、provisionOnDemand は送信前に拒否する
- 結果ファイルにトークンやサインインしたアカウント名は書かない（トークンのスコープ、テナント ID、クライアント ID は書く）
- 出力先の `spike/out/` は .gitignore 済み（テナント固有のスキーマを含むため）

### 実行方法

```powershell
# Synchronization.ReadWrite.All で実行（初回は Microsoft Graph Command Line Tools への同意を求められる）
./spike/Test-ParseExpression.ps1 -TenantId <検証テナントのID>

# 別の端末のブラウザでサインインする場合
./spike/Test-ParseExpression.ps1 -TenantId <検証テナントのID> -UseDeviceCode
```

スコープを絞って試すには、試したいスコープだけを要求するアプリ登録（パブリッククライアント）を用意し、
`-ClientId` と `-Scopes` を指定する。
Microsoft Graph Command Line Tools は過去に同意したスコープもトークンに含めるため、そのままでは試せない。

[New-PermissionTestApp.ps1](New-PermissionTestApp.ps1) がこのアプリ登録を作る。既にあれば、要求するスコープを書き換える
（テナントに書き込む準備用のスクリプト。シークレットは作らず、同意もしない。サインインの同意画面で、サインインする管理者が判断する）。
要求するスコープを減らしても、同意済みのスコープは取り消されず、トークンに残る。

```powershell
# 読み取り系だけ
./spike/New-PermissionTestApp.ps1 -TenantId <ID> -Scopes Synchronization.Read.All, Application.Read.All -UseDeviceCode
./spike/Test-ParseExpression.ps1 -TenantId <ID> -ClientId <アプリID> -Scopes Synchronization.Read.All, Application.Read.All -UseDeviceCode

# ツールが要る最小の組み合わせ（スクリプトの既定）
./spike/New-PermissionTestApp.ps1 -TenantId <ID> -AppId <アプリID> -UseDeviceCode
./spike/Test-ParseExpression.ps1 -TenantId <ID> -ClientId <アプリID> -Scopes Synchronization.ReadWrite.All, Application.Read.All -UseDeviceCode
```

Zava には 2026-12-18 にアプリ登録「CloudSyncStaging permission test」（最初の名前は「CloudSyncStaging read-only permission test」）を作った。
MOD Administrator が本人の分だけ同意した（組織の代理としての同意はしていない）。同意済みのスコープは
Synchronization.Read.All、Application.Read.All、Synchronization.ReadWrite.All。検証が終わったら削除してよい。

## 実機の結果

### 2026-12-18 検証テナント Zava（parseExpression は未到達）

- サインイン: Microsoft Graph Command Line Tools でデバイスコードサインインに成功
  - トークンのスコープは、要求した2つ（Application.Read.All、Synchronization.ReadWrite.All）のほかに、
    Directory.ReadWrite.All、Application.ReadWrite.All、User.ReadWrite.All など、過去に同意したものがすべて入った。
    配布するツールでは、必要なスコープだけを同意した専用のアプリ登録を使う手順を README に書く
  - `Connect-MgGraph -UseDeviceCode` はサインインを120秒しか待たず、`-ClientTimeout`（HTTP のタイムアウト）では延ばせない。
    別の端末からサインインすると間に合わないため、スクリプトではデバイスコードフローを直接行い、有効期限（約15分）まで待つようにした
- Cloud Sync の構成: **Zava にはない**
  - サービスプリンシパル 362 件のうち、appDisplayName が「Active Directory to Azure Active Directory Provisioning」のものは 0 件
  - 名前の近いものは `ConnectSyncProvisioning_EC01_*`、`ConnectSyncProvisioning_EC02_*`（Entra Connect Sync のサーバー用と見られる）など6件で、
    どれも templateId が AD2AADProvisioning の同期ジョブを持たない
  - Zava は Entra Connect Sync（EC01、EC02）で同期している状態と見られ、移行前の環境としては記事の題材に合う
- parseExpression の検証には、Cloud Sync の構成（サービスプリンシパルと AD2AADProvisioning のジョブ）が必要

### 検証環境の準備（Zava に Cloud Sync の構成を作る）

方針: ポータルで構成を作り、**有効にしない**。有効にしなければ同期は動かず、Entra Connect Sync（EC01、EC02）とぶつからない。
手順の出典: [Install your synchronization tool](https://learn.microsoft.com/entra/identity/hybrid/install)、
[Provision Active Directory to Microsoft Entra ID - Configuration](https://learn.microsoft.com/entra/identity/hybrid/cloud-sync/how-to-configure)

1. Zava の AD に参加しているサーバー（Entra Connect のサーバー以外が望ましい）に、Entra 管理センターの
   **Entra ID > Entra Connect > Cloud sync > Agent** からプロビジョニングエージェントを入れる。サービスアカウントは gMSA
2. **Cloud sync > New configuration > AD to Microsoft Entra ID sync** でドメインを選んで作成する。パスワードハッシュ同期のチェックは外す
3. スコープフィルターを **Selected organizational units** にして、テスト用の OU（数人のテストユーザーだけが入ったもの）を指定して保存する
4. **Enable は押さない**
5. `Test-ParseExpression.ps1` を実行し直す

2026-12-18 に実施した内容（ラボの作業記録は C:\lab 側）:

- エージェント: ラボの新しい VM（CS01、Windows Server 2025）に Provisioning Agent 1.1.2509.0 を入れ、gMSA で登録
- テスト用 OU: `OU=CloudSync Pilot,DC=ad,DC=murasamelabo,DC=net` にテストユーザー3人（1人は無効）。Entra Connect Sync の同期対象外
- 構成: `ad.murasamelabo.net`、パスワードハッシュ同期なし、スコープは上の OU だけ、状態は**無効**（ジョブは2つとも Paused）
- 現行スキーマでは、OU のスコープは `synchronizationRules[].containerFilter.includedContainers` に、
  既定の除外条件（`isCriticalSystemObject` IS FALSE、`adminDescription` NOT REGEX MATCH `^User_` など）は
  ユーザーのオブジェクトマッピングの `scope.inputFilterGroups` に入る。開発ステップ2のスコープ判定はこの2つを再現する

### 2026-12-18 検証テナント Zava（Cloud Sync の構成を作った後）

結果ファイル: `out/summary-20261218-082925.md`、`out/results-20261218-082925.json`（どちらも .gitignore 済み）

**1. エンドポイント: ジョブ用は使えない。テンプレート用なら使える**

| エンドポイント | 結果 |
| --- | --- |
| `POST /v1.0/servicePrincipals/{id}/synchronization/jobs/{jobId}/schema/parseExpression` | 404 |
| `POST /beta/servicePrincipals/{id}/synchronization/jobs/{jobId}/schema/parseExpression` | 404 |
| `POST /v1.0/servicePrincipals/{id}/synchronization/templates/AD2AADProvisioning/schema/parseExpression` | **200** |

- ジョブ用の 404 は Graph ではなく同期サービス（syncfabric）から返る。本文は
  `No HTTP resource was found that matches the request URI '.../jobs('AD2AADProvisioning...')/schema/microsoft.synchronization.parseExpression?api-version=2.0'`。
  Cloud Sync のジョブにはこのルートがない
- テンプレートの一覧（`GET .../synchronization/templates`）は `AAD2ADExchangeHybridWriteback`、`AD2AADDeviceSync`、
  `AD2AADPasswordHash`、`AD2AADProvisioning`（既定）の4つ。ジョブと同じ `AD2AADProvisioning` を使う。
  一覧の先頭（Exchange ハイブリッドの書き戻し）でも 200 になるため、テンプレートを取り違えないこと
- 式は呼び出し側が渡すので、ジョブのスキーマを変えた後の式もテンプレートのエンドポイントで評価できる。
  ただし評価の文脈はテンプレートのスキーマなので、ジョブ側だけにある属性（ディレクトリ拡張など）の扱いは未確認

**2. 基本動作: 期待どおり**

| ケース | 式 | 結果 |
| --- | --- | --- |
| 属性参照 | `[displayName]` | `Yamada Taro` |
| 関数 | `Join("@", [sAMAccountName], "contoso.example")` | `taro.yamada@contoso.example` |
| 構文エラー | `Join("@", [sAMAccountName]` | parsingSucceeded = false、`ExpressionInvalid: Some unclosed braces remain. Position 26` |
| 存在しない属性 | `[thisAttributeDoesNotExist]` | エラーにならず空 |
| 複数値 | `[proxyAddresses]` | 2値のまま返る |
| 日本語の比較 | `IIF([department]="営業部", "Sales", "Other")` | `Sales` |

- definition と targetAttributeDefinition の有無で結果は変わらなかった（UPN のマッピングで比較）

**3. 現行スキーマのユーザーマッピング: 137 件中 134 件を評価できた**

評価できなかった3件:

| ターゲット属性 | 式 | エラー |
| --- | --- | --- |
| DnsDomainName | `%DomainFQDN%` | ExpressionErrorDuringExecution |
| NetBiosName | `%DomainNetBios%` | ExpressionErrorDuringExecution |
| LastPasswordChangeTimestamp | `IIF(IsPresent([pwdLastSet]), FormatDateTime(DateFromNum([pwdLastSet]), "RoundtripKind", , "yyyyMMddHHmmss.0Z"), )` | ExpressionInvalid: A required parameter is missing |

- `%DomainFQDN%`、`%DomainNetBios%` はエージェント側で決まる変数で、parseExpression では値がない。
  ツールでは送る前にドメイン名へ置き換える（UPN の式のように、IIF で使われない分岐にあるだけならエラーにならない）
- 空の引数を含む既定の式は parseExpression の構文チェックを通らない。このような式はツール側で「評価できない」と表示するか、
  空の引数を `""` に置き換えて評価するかを決める必要がある

**4. 連続呼び出し: 20回とも 200、平均 600 ms（最小 529、最大 852）、429 は出なかった**

- 1 件 0.6 秒とすると、ユーザー1人のマッピング全件（137 件）で約80秒かかる。
  全体実行では「式＋入力値」のキャッシュと、変更したマッピングだけを評価する工夫が要る

**5. 権限: Synchronization.ReadWrite.All と Application.Read.All で足りる（読み取り系だけでは 401）**

上の 1〜4 は Graph Command Line Tools のトークンで、ほかにも多くのスコープを含んでいた。
スコープを絞ったトークンは、専用のアプリ登録（`New-PermissionTestApp.ps1` で作成）で試した。

| 呼び出し | 読み取り系だけ（Synchronization.Read.All、Application.Read.All） | 最小の組み合わせ（Synchronization.ReadWrite.All、Application.Read.All） |
| --- | --- | --- |
| GET servicePrincipals（構成の検索） | 未確認（-ServicePrincipalId を指定した） | 200 |
| GET jobs、GET jobs/{id}/schema、GET templates | 200 | 200 |
| POST jobs/{id}/schema/parseExpression（v1.0、beta） | 404 | 404（ルートがない） |
| POST templates/{id}/schema/parseExpression | **401**（v1.0、beta、4テンプレートすべて。本文なし） | **200** |
| ユーザーマッピング全件 | — | 137 件すべて HTTP 200、評価成功 134 件。結果は 1〜4 と 1 件も違わない |
| 連続 20 回 | — | 200×20、平均 607 ms（最小 528、最大 835）、429 なし |

結果ファイル: 読み取り系だけ `out/summary-20261218-083703.md`、最小の組み合わせ `out/summary-20261218-084728.md`

- 最小の組み合わせのトークンに入っていたスコープ: Synchronization.ReadWrite.All、Application.Read.All、
  Synchronization.Read.All（先に同意した分が残っていた。Synchronization.ReadWrite.All に含まれる範囲）、openid、profile、email。
  Directory.* や Application.ReadWrite.* は入っていない
- 拒否は 403 ではなく 401 で返る。ツールでは 401 を「権限不足（Synchronization.ReadWrite.All が要る）」として案内する
- ドキュメントどおり、読み取り系の権限だけでは動かない。書き込みをしないことは、ツール側の許可リストで担保する
- ツール全体では、Entra の現在値を読むためのスコープ（User.Read.All など）も別に要る。ここでは試していない

### ツールの設計への反映

- parseExpression は `templates/AD2AADProvisioning/schema/parseExpression` を使う。ジョブ用は使わない
- サービスプリンシパルは `applicationTemplateId` で探す
- 要求する委任スコープは Synchronization.ReadWrite.All と Application.Read.All（それに Entra の現在値を読むスコープ）
- `%DomainFQDN%`、`%DomainNetBios%` はローカルで置き換えてから送る
- 呼び出し回数が多いので、キャッシュと並列度の制御（429 が出たら待つ）を入れる
