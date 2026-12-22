# dashboard から通知の failed / uncertain を確認して再試行する

## いまの状態

- api-hub には `GET /notifications/{id}` と `POST /notifications/{id}/retry` があるが、一覧を返す API はない。
- Gateway の `api-hub.internal.qroksera.com` は読み取りの経路（`/health`、`/s3/...`）だけを通し、
  `/notifications` は公開していない（`manifests/apps/api-hub/access.yaml`）。
- api-hub のブラウザー制限（`src/server/guard.rs`）は dashboard の Origin からの更新を
  `browser` を付けた経路だけに許し、CORS は `/s3/` にだけ返す。
- dashboard の「失敗の管理」はメディアの取得失敗の画面で、Slack への通知（failed / uncertain）は
  `docs/notification-state.md` のとおり Slack を確認してから手で `POST /notifications/{id}/retry` する。

## 段階

1. api-hub に一覧 API を足す
   - `GET /notifications?state=failed,uncertain&limit=...&before=...`（または `state` は 1 つずつ）を追加する。
     返すのは id、producer、event_id、channel、state、attempts、created_at、updated_at、last_error、slack_ts、
     slack_file_id、本文のプレビュー（payload の text）。Secret や認証情報は含めない。
   - 件数が増えても引けるよう、必要なら migration で `state` と `updated_at` の部分インデックスを足す。
   - `openapi.json`、`README.md`、`docs/notification-state.md` を更新する。
   - ブラウザー制限: `/notifications` の GET と、`POST /notifications/{id}/retry` を dashboard の Origin に限って許可する。
     CORS を `/notifications` にも返す。他人の Origin と `Origin: null` は拒否することをテストで確かめる。
2. Gateway に経路を足す
   - `manifests/apps/api-hub/access.yaml` に、`GET /notifications`（Exact）と、
     `GET /notifications/`・`POST /notifications/`（PathPrefix、retry のため）を足す。
     `POST /notifications`（新規作成）は PathPrefix `/notifications/` に一致しないので公開されない。
   - 経路の一覧を `docs/access.md` に反映する。
3. dashboard に「通知」セクションを足す
   - `src/sections.ts` に `notifications`（`/notifications`）を追加し、`App.tsx` と画面を作る。
   - failed / uncertain の一覧（時刻、producer、channel、state、attempts、last_error、本文のプレビュー）と、
     1 件ごとの「再試行」ボタン（Slack に届いていないことを確認してから押す旨の確認ダイアログ付き）を置く。
     一括で再送する操作は作らない。
   - `docs/ui.md`、README、`scripts/smoke.sh`、ブラウザーテスト（例: `scripts/test-notifications-browser.mjs`）を足す。
4. 文書をそろえる
   - `docs/observability.md` の「アプリのキュー」の「最初に見るところ」に dashboard の「通知」を追記する。
   - `docs/apps.md` の dashboard と api-hub の記述を更新する。

## 検証

- api-hub: `cargo test --locked`、DB を使うテスト（`TEST_DATABASE_URL` を指定した `--ignored`）で一覧の絞り込みと再試行を確かめる
- dashboard: `pnpm typecheck`、`pnpm test`、`pnpm build`、Playwright のブラウザーテスト
- `automation/scripts/ci/validate.sh`
- クラスタに反映後、実際の failed / uncertain を画面から 1 件再試行して Slack に届くこと
