# RSSHub の upstream 同期で衝突を減らす

## いまの状態

- upstream 同期は `.github/workflows/upstream-sync.yml` が週 1 回（月曜 05:00 JST）に PR を作り、
  衝突すると issue #128 にコメントして止める。
- #141 で、前回取り込んだ upstream の commit を `.github/upstream-synced` に記録し、
  squash マージで切れた祖先関係を空の merge commit で戻すようにした。
  全ファイルが衝突する状態は解消し、最新の実行では十数ファイルの衝突が残っている。
- 残る衝突は、fork が upstream の共有ファイルを直接変えているもの:
  `.dockerignore`、`.github/dependabot.yml`、`.pre-commit-config.yml`、`lib/middleware/{logger,cache,parameter}.ts`、
  自作ルートの `namespace.ts` や upstream ルートへの修正、`package.json`、`pnpm-lock.yaml` など。
- issue #128 は開いたまま。

## 段階

1. 基準の確認
   - #141 の仕組みで衝突が「fork が変えたファイル」に限られていることを確かめ、issue #128 の扱いを決める
     （定常の手順に移して閉じるか、既知の衝突だけを issue で追うか）。
2. fork 差分の棚卸し
   - `.github/upstream-synced` の commit から HEAD までで upstream のファイルに加えた変更を一覧し、分類する。
   - 自作ルートの `namespace.ts`: 衝突したら upstream を取り、自作ルートのメタデータだけを入れ直す。
     この規則を `AGENTS.md` に書く。
   - コアの変更（`logger.ts`、`cache.ts`、`parameter.ts`、`app.test.ts`）: 本当に要るか見直し、
     設定や fork 専用ファイルで済むものは upstream のファイルから出す。
   - `package.json` / `pnpm-lock.yaml`: fork 独自のスクリプトは別ファイルに寄せ、lockfile は手でマージせず
     `pnpm install` で作り直す手順にする。
   - `.dockerignore`、`.pre-commit-config.yml`、`dependabot.yml` など: 削除か upstream に合わせる。
3. 同期の手順をまとめる
   - 衝突を解消する手順（どのファイルをどう扱うか、確認するコマンド、CUSTOM_RSS.md の更新）を
     `AGENTS.md` か `docs/upstream-sync.md` にまとめる。
   - 必要なら、既知の衝突ファイルを PR の本文に示して解消を助ける（workflow の小さな変更）。
4. 任意の検討
   - 自作ルートを別ディレクトリに置き、ビルド時に読み込ませる案を検討する。
     RSSHub の route 読み込み・metadata 生成に手を入れる必要があり、upstream の変更に追従するコストと比べてから決める。

## 検証

- `bash -n .github/scripts/sync-upstream.sh`
- 次回の同期（または手元での `git merge upstream/master`）で、衝突が減り既知のファイルだけになること
- `pnpm run format:check`、`pnpm run build:routes`、`pnpm run typecheck`、対象の vitest と CI の publish smoke
- `CUSTOM_RSS.md` と実装が一致していること
