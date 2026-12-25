# 動画

検証テナントで撮った操作の動画です（1280×720、音声なし。2026 年 12 月 19 日と 25 日に撮影）。画面は日本語の表示です。
GitHub のファイルの画面では再生できません。ファイルを開いて「View raw」を押すと、ダウンロードして再生できます。

待ち時間は短くしていて、短くした所には秒数を出しています。テナント ID、アプリ ID、同期ジョブの ID、管理者の UPN、テナントのドメインは塗りつぶしています。

| ファイル | 長さ | 内容 |
| --- | --- | --- |
| [01-start.mp4](01-start.mp4) | 38 秒 | ステージングを始める（スキーマの退避と、同期ジョブの一時停止） |
| [02-edit.mp4](02-edit.mp4) | 54 秒 | 式エディターと式ビルダーで、Department の式を変える |
| [03-unit.mp4](03-unit.mp4) | 18 秒 | 単体テスト（ユーザー 1 人） |
| [04-run.mp4](04-run.mp4) | 38 秒 | 全体実行とレポート |
| [05-publish.mp4](05-publish.mp4) | 1 分 5 秒 | 反映して再開し、Entra の値が予測どおりに変わったことを確かめる |
| [06-undo.mp4](06-undo.mp4) | 1 分 4 秒 | 取り消して再開し、元の値に戻ったことを確かめる |
| [07-portal.mp4](07-portal.mp4) | 1 分 3 秒 | ポータルで変えたルールを取り込む |
| [08-unit-all.mp4](08-unit-all.mp4) | 45 秒 | 単体テストで、すべてのマッピングを評価する |
| [09-prep-script.mp4](09-prep-script.mp4) | 1 分 34 秒 | `Register-CssApp.ps1` で、アプリ登録を作る場面と、登録済みのものを直す場面 |
| [10-cli.mp4](10-cli.mp4) | 2 分 39 秒 | CLI でのステージング開始から取り消しまで |
| [11-eval-mode.mp4](11-eval-mode.mp4) | 1 分 2 秒 | 全体実行の「評価のしかた」を選ぶ |
| [12-check.mp4](12-check.mp4) | 51 秒 | スコープと上限の点検 |
| [13-migration.mp4](13-migration.mp4) | 1 分 30 秒 | 移行前の突き合わせ |
| [14-group.mp4](14-group.mp4) | 1 分 27 秒 | グループの式の変更、単体テスト、全体実行 |
| [15-connect.mp4](15-connect.mp4) | 1 分 45 秒 | Connect Sync の同期規則から移行ルールを作る |
| [all.mp4](all.mp4) | 4 分 27 秒 | 01〜06 をまとめたもの |

Videos of the tool in use, recorded in a test tenant (1280×720, no audio, Japanese UI). GitHub cannot play them on the file page: open a file and select "View raw" to download it.
Waiting times are shortened. The tenant ID, app IDs, sync job ID, administrator UPN, and tenant domain are masked.
Files 01 to 06 cover the staging steps (start, edit, unit test, full run, publish, undo), and `all.mp4` combines them. 07: importing rules changed in the portal. 08: evaluating all mappings for one user.
09: the app registration script. 10: the CLI. 11: evaluation modes. 12: scope and limits checks. 13: pre-migration comparison. 14: groups. 15: creating migration rules from Connect Sync rules.
