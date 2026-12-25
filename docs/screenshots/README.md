# スクリーンショット

検証テナントで `demo/Capture-Screenshots.mjs` を使って撮った Web UI の画面です（2026-12-19、1280×800 の 2 倍の解像度）。
このフォルダーは日本語の表示、`en` フォルダーは英語の表示（環境変数 `CSS_SHOT_LANG=en` で撮った。ファイル名は同じ）です。
サンプルのユーザーは cs-user01、変更は Department の式を `Trim([department])` から `Join(" ", Trim([department]), "(staged)")` にしたもの。

| ファイル | 画面 |
| --- | --- |
| 01-top.png | 起動した直後。同期ジョブは一時停止、ステージングはしていない |
| 02-start-dialog.png | ステージング開始の確認ダイアログ |
| 03-staging.png | ステージング中。上の帯に停止からの経過時間 |
| 04-builder.png | 式ビルダー。Join の source1 に編集中の式、source2 に文字列 |
| 05-builder-applied.png | 式ビルダーの式を入れた後。編集中の式の結果が「営業部 (staged)」 |
| 05c-builder-iif.png | 式ビルダーの IIF と比較（`<>`） |
| 06-saved.png | 保存した後。変更後のルールの変更点 |
| 07-unit.png | 単体テスト（cs-user01） |
| 08-run.png | 全体実行。分類ごとの件数とルールの変更 |
| 09-report.png | 全体実行のレポート（属性ごとの件数、ユーザーの一覧） |
| 10-publish-dialog.png | 反映の確認ダイアログ（式の前後、再開の方法） |
| 11-undo-dialog.png | 取り消しの確認ダイアログ |

画面には、検証テナントの構成名（ドメイン名）が出ています。ダイアログに出る同期ジョブの ID は、テナント ID を含むので塗りつぶしています。
撮り直したときは、公開する前に同じように隠してください。

Screenshots of the Web UI taken with `demo/Capture-Screenshots.mjs` in a test tenant. This folder has the Japanese UI, and the `en` folder has the English UI (taken with the environment variable `CSS_SHOT_LANG=en`; the file names are the same). The sync job ID in the dialogs contains the tenant ID, so it is masked.
