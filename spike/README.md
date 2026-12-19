# 開発ステップ1: parseExpression と同期の制御の検証

Cloud Sync の同期ジョブに対して parseExpression が使えるか、どの権限が要るかを確かめる。
あわせて、ステージングの流れ（一時停止 → ルールの変更 → 反映、または取り消し）を Graph で行えるかを確かめる。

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

[Test-ParseExpression.ps1](Test-ParseExpression.ps1)（読み取りと parseExpression だけ）で次を確認する。
同期の制御（書き込み）は [SyncControl.ps1](SyncControl.ps1) と [Invoke-SyncTest.ps1](Invoke-SyncTest.ps1) で試す（「同期の制御の試験」を参照）。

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

### 同期の制御の試験

**Graph に書き込む**（ジョブの再開・一時停止・restart、スキーマの PUT）。検証用テナントだけで使う。

- 呼べる Graph の API は [SyncControl.ps1](SyncControl.ps1) の許可リストにあるものだけ。読み取りは構成とジョブ、スキーマ、
  テンプレートの parseExpression、`/users` の一覧。書き込みは pause、start、restart（本文は `{"criteria":{}}` だけ）、スキーマの PUT
- スキーマの PUT の前には、必ず現行のスキーマを `out/` に保存する。PUT の後は読み直して、送った式のまま保存されたかを確かめる
- 書き込みの関数は `-WhatIf` と `-Confirm` に対応する（ConfirmImpact は High）。`-Force` で確認を省ける
- AD には書き込まない

```powershell
# 通しの試験（ExtensionAttribute15 を変えて、反映と取り消しを restart で確かめる）
./spike/Invoke-SyncTest.ps1 -TenantId <ID> -ClientId <アプリID>

# Department の末尾に " (staged)" を付けて、反映と取り消しを start だけで確かめる
./spike/Invoke-SyncTest.ps1 -TenantId <ID> -ClientId <アプリID> -Preset Department -Steps Status,Baseline,PutModified,Resume,Pause,Rollback,Resume,Final

# 関数を個別に使う
. ./spike/SyncControl.ps1
Connect-CssGraph -TenantId <ID> -ClientId <アプリID>
Find-CssJob
Get-CssJobStatus
Suspend-CssJob -WhatIf
```

途中で失敗したときは、スクリプトがジョブを一時停止し、スキーマを戻すコマンドを `out/sync-test-log.md` に書く。

Zava には 2026-12-18 にアプリ登録「CloudSyncStaging permission test」（最初の名前は「CloudSyncStaging read-only permission test」）を作った。
MOD Administrator が本人の分だけ同意した（組織の代理としての同意はしていない）。同意済みのスコープは
Synchronization.Read.All、Application.Read.All、Synchronization.ReadWrite.All、User.Read.All（同期の試験のときに追加）。検証が終わったら削除してよい。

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
- ツール全体では、Entra の現在値を読むためのスコープも別に要る。User.Read.All で足りた（6 を参照）

### 2026-12-18 検証テナント Zava（同期の一時停止・再開とスキーマの更新）

[SyncControl.ps1](SyncControl.ps1)（関数群）と [Invoke-SyncTest.ps1](Invoke-SyncTest.ps1)（通しの試験）で、
ステージングの流れを実際のジョブで試した。対象はテスト用 OU の 3 人（cs-user01〜03、cs-user03 は無効）。
ジョブの実行間隔は既定の 20 分（PT20M）。

結果ファイル: `out/sync-test-log.md`（各段のジョブの状態、マッピングの式、Entra の値）、退避したスキーマ `out/schema-*-baseline.json` など（.gitignore 済み）

**6. 同期の制御: どの操作も Graph でできた。停止中にルールを変えても、再開（start）だけで反映され、取り消しもできた**

| 操作 | 結果 |
| --- | --- |
| `POST .../jobs/{id}/start` | 204。1 分ほどで実行が始まり、10〜20 秒で終わる。20 分の間隔は待たない |
| `POST .../jobs/{id}/pause` | 204。status.code と schedule.state が Paused になる |
| `PUT .../jobs/{id}/schema`（停止中） | 204。ジョブは Paused のまま |
| 停止中に変えたルールの反映 | start だけで、再開後の最初の実行で 3 人全員に反映された。restart は要らない |
| 取り消し（退避したスキーマを PUT） | start だけでも、restart でも、Entra の値が元に戻った |
| `POST .../jobs/{id}/restart`、本文 `{"criteria":{}}` | 204。停止中のジョブに対しても実行が始まる（start は要らない） |
| `GET /users?$filter=startswith(userPrincipalName,'cs-user')`（User.Read.All） | 200。department、employeeId、onPremisesExtensionAttributes、onPremisesLastSyncDateTime が読める |

試験の流れ（3 回）:

1. ExtensionAttribute15 を `Trim([extensionAttribute15])` から `Join("-", "css", Trim([employeeID]))` に変えた。
   start、pause、PUT、start、pause、restart、pause、PUT で取り消し、restart、pause の順。
   Entra の値は `css-E1001` などになり、取り消しで空に戻った。予測（parseExpression で評価した値）と一致した
2. Department を `Join(" ", Trim([department]), "(staged)")` に変えた。PUT、start、pause、PUT で取り消し、start、pause。
   **Entra の値は変わらなかった**（下の「マッピングの統合」が原因）
3. 2 と同じ変更を、User 向けの object mapping 2 つの両方に入れて、同じ順で試した。
   start だけで `営業部 (staged)` などになり（予測と一致）、取り消しの後の start だけで元に戻った

**マッピングの統合: Entra のユーザーを作る object mapping は 2 つあり、両方を同じ式にする必要がある**

- 同期ルールには、ターゲットが User の object mapping が 2 つある。`Provision Active Directory users`（user → User）と
  `Provision Active Directory inetOrgPersons`（inetOrgPerson → User）。どちらも 137 件のマッピングを持ち、式はすべて同じ
- users 側だけを変えて PUT すると、サービスは同じターゲット属性の 2 つの式を `Coalesce(inetOrgPersons 側の式, users 側の式)` にまとめ、
  その式を両方に書き戻した（PUT の後の GET で確認）。元の式に値があれば元の値が使われるので、変更が効かない
- 1 回目（ExtensionAttribute15）がうまくいったように見えたのは、AD に extensionAttribute15 がなく（Exchange のスキーマ拡張がない）、
  元の式が空になって Coalesce の 2 番目が使われたため
- 両方を同じ式にして PUT すると、送ったとおりに保存された（読み直して、全マッピングの式が送ったものと一致した）
- ポータルの属性マッピングの画面はユーザーを 1 つの一覧で扱うので、ポータルは両方を同じように変えていると見られる（未確認）

**そのほか気づいたこと**

- 構成を作った直後の schedule.state は Disabled だった。pause の後は Paused になり、Disabled には戻らない
- restart の直後の 1 分ほどは、status の最後の実行が state Failed、timeEnded `0001-01-01T00:00:00Z` になる。
  リセットされた印で、実際の失敗ではない。画面に出すときは失敗と扱わない
- 最初の start では、最初の実行が一度 Failed になり、約 20 秒後の再実行で成功して 3 人が作られた（原因は未調査）
- スキーマを PUT した後の最初の実行では、値を変えていないオブジェクトも含めて全員が処理された（onPremisesLastSyncDateTime が更新された）。
  スキーマを変えると、次の実行で全件が評価し直されると見られる。大きな環境では、反映後の最初の実行に時間がかかるはず
- PUT するスキーマは GET したものから `@odata.*` のキーを除いたもの（id、version、synchronizationRules、directories）。
  version は GET したときの値のまま送って通った。PUT のたびに version は新しい値になる
- 停止したままにすると、その間の AD の変更（ルールと関係ないものも）は Entra に流れない。
  停止からの経過時間を画面に出すという設計（CLAUDE.md）は、この点からも要る

### 2026-12-18 検証テナント Zava（評価できない式、並列化、ポータルでの編集）

**7. IIF の空の引数: 2 番目でも 3 番目でも受け付けない。目印の文字列に置き換えれば評価できる**

| 式 | 入力 | 結果 |
| --- | --- | --- |
| 既定の LastPasswordChangeTimestamp（`IIF(IsPresent([pwdLastSet]), FormatDateTime(…), )`） | pwdLastSet あり | `ExpressionInvalid: A required parameter is missing. Position 0, value: 'IIF'` |
| `IIF(IsPresent([x]), , "b")` | x あり | 同じエラー |
| `Join(",", "a", )` | なし | `a`（Join の空の引数は受け付ける） |
| LastPasswordChangeTimestamp の最後の引数を `"__CSS_NO_VALUE__"` にしたもの | pwdLastSet あり | `20251218104000.0Z` |
| 同じ | pwdLastSet なし | `__CSS_NO_VALUE__` |

ツールは、IIF の空の引数を目印の文字列にして送り、結果が目印なら値なしとして扱う。目印がほかの値とつながった結果（Join の中の IIF など）は評価できないとする。

**8. テンプレートのスキーマにない属性: 入力に渡せば評価できる**

`[csCustomAttr1]`、`Join("|", [csCustomAttr1], "x")`、`Trim([extension_0123456789abcdef0123456789abcdef_costCenter])`、
`ToUpper([msDS-cloudExtensionAttribute1])`、`Join("|", [cs-Custom-Attr], "x")` は、どれも入力に渡した値で評価できた。
値を渡さなければ IsPresent は偽になる。ジョブ側だけにある属性（ディレクトリ拡張など）を参照する式も、テンプレートのエンドポイントで評価できる。
なお、関数名は `ToUpper`（`Upper` は `The name of the function was not recognized`）。

**9. 並列化: ユーザー 1 人のすべてのマッピング（API 61 回）で、1 本 112.1 秒、4 本 24.9 秒、8 本 10.5 秒**

キャッシュなしで `Test-CssUser -AllMappings` を `-ThrottleLimit` 1、4、8 で実行した。結果はどれも同じで、429 は出なかった。
呼び出し 1 回あたりの時間（呼び出しごとの時間の合計を回数で割ったもの）は、1 本で 1.8 秒、4 本で 1.5 秒、8 本で 1.1 秒。
並列にしても 1 回ごとの時間は延びなかった。

**10. ポータルでの編集: users と inetOrgPersons の両方が同じ式に変わる**

ジョブを一時停止したまま、ポータルの属性マッピング（「ユーザーまたは InetOrgPersons」の一覧）で Department の式を
`Join(" ", Trim([department]), "(portal)")` に変えて保存した。スキーマを GET すると、users と inetOrgPersons の Department がどちらもこの式になり、
contacts は変わらなかった。ジョブは停止のままだった。

- 保存したスキーマでは、directories の AD の属性の一覧も増えていた（user の属性が 146 件から 389 件）。ポータルが属性マッピングを開いたときに、
  AD の属性を取り直すとみられる。式やスコープの変更ではない
- ツールの式エディターは、この変更を「ジョブのスキーマがステージング開始の後に変わった」として出し、取り込めた。
  その後、取り消し（再開しない）で退避したスキーマを PUT し、元に戻した

### ツールの設計への反映

- parseExpression は `templates/AD2AADProvisioning/schema/parseExpression` を使う。ジョブ用は使わない
- サービスプリンシパルは `applicationTemplateId` で探す
- 要求する委任スコープは Synchronization.ReadWrite.All、Application.Read.All、User.Read.All
- `%DomainFQDN%`、`%DomainNetBios%` はローカルで置き換えてから送る
- 呼び出し回数が多いので、キャッシュと並列度の制御（429 が出たら待つ）を入れる（`-ThrottleLimit`、既定 4）
- IIF の空の引数は目印の文字列に置き換えて送り、結果が目印なら値なしとする
- ユーザーのマッピングを変えるときは、ターゲットが User の object mapping（users と inetOrgPersons）すべてを同じ式にする。
  式エディターでは 1 つのマッピングとして見せる
- 変更後のスキーマを JSON で読み込んだとき、users と inetOrgPersons で式が違えば警告する。
  差分の評価では、サービスと同じく `Coalesce(inetOrgPersons 側, users 側)` を実際の式として扱う
- PUT の後は必ずスキーマを GET し直し、送った式のまま保存されたかを確かめる（`Set-CssSchema` が行う）
- 反映は「PUT → start」で足りる。restart は選べるようにしてもよいが必須ではない
- 取り消しは「退避したスキーマを PUT → start」。退避したスキーマは、PUT の前に毎回ファイルに保存する
