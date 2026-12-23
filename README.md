# SUKESAN

SUKESAN（スケジュール管理ツール）は、Google カレンダーと連携したスケジュール調整ツールです。管理者が発行するワンタイム URL から、依頼者が空き時間を選んで予定を登録できます（1 件の登録のほか、最大 5 件の仮押さえにも対応）。補助機能として、Outlook 側にのみある予定を Google へ反映する Outlook 同期があります。

トップページ（`/`）は利用案内のみ。ワンタイム URL の発行・一覧・無効化は `/tickets`、カレンダー連携や調整時間の設定は `/settings`、Outlook 同期は `/sync` で行います（いずれも管理者専用。`/admin` が導線ハブ）。管理者は `ADMIN_PASSWORD_DIGEST` によるパスワードログイン、依頼者は有効なワンタイム URL のみでアクセスします（ログイン不要）。

## スケジュール登録（ワンタイム URL）

- 管理者が `/tickets` で発行する（要 Google 連携）。有効期限は発行時に 24 時間（既定）・72 時間・7 日から選び、1 回の登録で使用済みになる。一覧でステータス・有効期限を確認でき、コピー・手動無効化ができる。
- 依頼者は期間と必要時間を入力すると、営業時間・曜日・昼休憩の設定に基づく 30 分刻みの空き候補から枠を選んで登録できる。空き枠・入力値はサーバ側で再検証し、同一枠の二重予約は直列化と再確認で防ぐ。
- 任意項目: 参加者メールアドレス（主催者は自動追加）、ビデオ会議 URL、Google Meet 発行（URL 指定と併用不可）。会議リンクは登録した本人のブラウザにのみ表示される。
- 参加者への招待メールは既定では送らず、「参加者に招待メールを送る」をチェックしたときだけ Google の標準招待メールが届く。
- 「予定を非公開にする」をチェックすると `visibility: private` で登録され、カレンダーの共有相手には「予定あり」とだけ表示される（仮押さえでは作成時に指定し、決定後も維持される）。
- `SLACK_WEBHOOK_URL` を設定すると、予約・仮押さえ・決定・全取りやめを管理者の Slack へ通知する（通知が失敗しても操作自体は成功する）。
- `SLACK_MENTION` で通知にメンションを付けられる。`channel`（@channel）/ `here`（@here）/ メンバー ID（U… または W…）を指定でき、未設定・不正値ならメンションなし。

## 複数スケジュール仮押さえ

- 調整画面のタブから最大 5 件の日程を「[仮ブロック]」として仮押さえできる。仮押さえ後は同じ URL に 7 日間アクセスでき、1 件に決定すると残りは自動削除される（参加者・招待メール・会議 URL・Meet は決定時に指定）。
- ゲストによる決定・削除と内容の閲覧は、仮押さえを行ったブラウザのみ可能。Cookie を失った場合は管理者が無効化して再発行する。
- 期限（7 日）を過ぎた仮押さえは `/tickets` の一覧から無効化できる。元の Google 連携が使える場合は、無効化時に残りの `[仮ブロック]` の削除を試みる。
- 仮押さえの作成中に無効化した場合は、作成の完了を待ってからチケットを無効化し、作られた予定を削除する。

## 設定（`/settings`）

- 営業時間・調整可能な曜日・昼休憩（時間帯と確保分数。0 分で無効）を設定する。時刻はすべて `APP_TIMEZONE`（既定 `Asia/Tokyo`）で解釈する。

## Outlook 同期

- Google・Outlook の両方を連携し、Outlook 側にのみある予定（突き合わせは「件名 + 開始 + 終了」）を選択して Google へ一方向で反映する。
- 取得範囲は日数（最大 180）か日付範囲で指定する。テストモードでは差分表示のみで反映しない。

## 他システム向け API

同一マシン上の別システム（チャットベースの AI エージェント等）から、空き時間の検索・予定の登録と取消・仮押さえ・ワンタイム URL の発行ができる JSON API があります。

`/settings` で用途に合ったキーを発行すると、その API が有効になります。クライアントは同じマシンの loopback に接続します。Web 画面をリバースプロキシ経由で公開する場合は、公開側の転送対象から `/api/` 配下を除外してください。認証・エンドポイント・使い方は [外部連携 API リファレンス](docs/api.md) を参照してください。

## ローカル MCP

同じマシンの MCP クライアントから、日程調整専用キーで空き候補と予約結果を照会できます。「火曜の午後か木曜の午前」のように複数の希望時間帯を指定して候補を絞れます。管理画面で自動確定を許可すると、秘書が依頼者の選んだ候補または任された時間帯から1件を確定します。参加者の追加・招待は別に委任できます。[ローカル MCP のセットアップ](docs/mcp-setup.md)

連携クライアントは、会話用 API または MCP を使って、提示した候補を送信順に記録し、後日の返信を元の案件に結び付けて予約できます。依頼時の指定期間外を予約する場合は、所有者が管理画面でその1枠を承認します。[会話用 API と MCP](docs/scheduling-conversations.md)

## Slack の DM で日程調整

所有者が相手の Slack メンバー ID・件名・所要時間・期間を指定すると、Bot が相手に候補を送り、同じ DM スレッドで再提案や確定日時の連絡まで進めます。所有者はローカル MCP またはコマンドから返信待ちの案件を確認し、期限までに返事がなければ一度だけ連絡するよう指定できます。確定後に相手が日程変更や取消を希望すると、秘書が委任範囲内で手配し、結果をSlackで共有します。判断が必要な依頼は管理画面で確認できます。[Slack の設定と使い方](docs/slack-scheduling.md)

## セットアップ

```bash
bundle install
cp .env.example .env   # 各項目の説明は .env.example 内のコメント参照
```

- Ruby: `.ruby-version` に書かれた版を入れてから `bundle install` する（rbenv なら `rbenv install`）。`Gemfile` が版を完全一致で指定しているため、違う版では `bundle install` が通らない。
- Google OAuth（必須）: Google Cloud Console で Calendar API を有効化し、OAuth クライアント ID（ウェブ）を作成。リダイレクト URI に `http://localhost:3000/auth/google/callback` を登録。スコープは `calendar.events` と `userinfo.email`。
- Microsoft（Outlook 同期を使う場合のみ）: Azure でアプリ登録し、リダイレクト URI `http://localhost:3000/auth/microsoft/callback` を登録。委任アクセス許可 `Calendars.Read` と `offline_access` を付与。
- 管理者パスワードは `bin/admin_password_digest` で bcrypt ダイジェストを生成し、`ADMIN_PASSWORD_DIGEST` に設定する（値は必ずシングルクォートで囲む）。ログインが通らないときは `bin/check_admin_password` で入力とダイジェストのどちらが食い違っているかを診断できる（平文は表示しない）。
- `TOKEN_ENCRYPTION_KEY` は保存トークン・チケット・日程調整の会話記録の暗号鍵。既存データの復号には保存時と同じ鍵が必要です。

## 起動・運用

```bash
bin/server start|stop|restart|status   # run はサービス管理用のフォアグラウンド起動
bin/server install|uninstall           # macOS: ログイン時の自動起動を有効化 / 解除
```

- ブラウザで <http://localhost:3000>（ポートは `PORT` で変更可）。
- macOS で常駐させるには `bin/server install`。`deploy/com.sukesan.server.plist` をパス置換して `~/Library/LaunchAgents/` に設置し、launchd に登録する（ログイン時に自動起動・落ちたら再起動）。以後 `start` / `stop` / `restart` / `status` は launchctl に委譲され、未設置なら従来どおり PID ファイルで管理する。解除は `bin/server uninstall`。
- `log/` のアクセス・監査・サーバログは週次ローテーション。サーバログは stdout/stderr の両方が `LOG_FILE`（既定 `log/server.log`）を指す場合に切り替える。アクセスログはトークン・OAuth code をマスクし、監査ログは操作を 1 行 JSON で記録する。`LOG_TO_STDOUT=true` でアクセス・監査ログを stdout へ切替（コンテナ向け）。
- OS サービス登録用テンプレートは `deploy/`（macOS は `com.sukesan.server.plist`＝`bin/server install` が使う、Linux は systemd の `sukesan.service`。どちらも `bin/server run` を起動コマンドにする）。
- `APP_ENV=production` で本番ハードニング（HTTPS 必須リダイレクト・Secure Cookie・HSTS 等）が有効になる。HTTPS は前段プロキシで終端し、`APP_TRUST_PROXY=true` を設定する。

## データストア（file / firestore）

`STORE_BACKEND` で永続化の実装を切り替える。どちらもトークン・チケットは `TOKEN_ENCRYPTION_KEY` で暗号化して保存する。

- `file`（既定）: `data/` 配下のローカルファイル（0600・Atomic 書き込み）。保存の直後に OS が突然止まっても内容が残るよう、置き換えのたびにディスクへの同期を待つ。単一ホスト前提で、開発・VM 運用向け。チケットは約 6 週で削除（発行のたびに古い週を消す）。保存先は `TICKETS_DIR` で変更できる（既定 `data/tickets`）。
- `firestore`: Cloud Run など向け。チケットの状態遷移はトランザクションで処理し、物理削除は `purge_at` の TTL ポリシーに委ねる（設定しないと期限切れのチケットが残る）。単一インスタンス運用（`max-instances=1`）が前提。プロジェクト ID は `FIRESTORE_PROJECT_ID` → `GOOGLE_CLOUD_PROJECT` → `GCLOUD_PROJECT` の順に解決する。

どちらの保存先でも、Slack で確定した予約の変更・取消について、結果の確認や連絡が残っているチケットは、上の期限を過ぎても解決まで残ります。

日程調整の会話記録はチケットと別に保存し、案件の終了後も残ります。[会話記録の保存先](docs/scheduling-conversations.md#会話記録の保存先)

## Cloud Run デプロイ

1. Firestore（Native モード）を有効化し、`tickets` コレクションの `purge_at` に TTL ポリシーを設定する。
2. 秘密情報（`SESSION_SECRET` / `TOKEN_ENCRYPTION_KEY` / `ADMIN_PASSWORD_DIGEST` / `GOOGLE_CLIENT_SECRET` / `MS_CLIENT_SECRET`）を Secret Manager に登録する（クライアント ID は秘密でないので環境変数で渡す）。`TOKEN_ENCRYPTION_KEY` はデプロイをまたいで固定し、別途バックアップする。
3. sukesan 専用のサービスアカウント（例: `sukesan-runtime`）を作り、Firestore（`roles/datastore.user`）と登録したシークレット（`roles/secretmanager.secretAccessor`）の権限だけを付ける。既定の Compute サービスアカウントは使わない。
4. デプロイ:

   ```bash
   gcloud run deploy sukesan \
     --source . \
     --region asia-northeast1 \
     --allow-unauthenticated \
     --max-instances 1 \
     --service-account sukesan-runtime@YOUR_PROJECT_ID.iam.gserviceaccount.com \
     --set-env-vars APP_ENV=production,STORE_BACKEND=firestore,APP_TRUST_PROXY=true,GOOGLE_CLOUD_PROJECT=YOUR_PROJECT_ID,APP_BASE_URL=https://YOUR_DOMAIN,APP_TIMEZONE=Asia/Tokyo,LOG_TO_STDOUT=true,GOOGLE_CLIENT_ID=YOUR_GOOGLE_CLIENT_ID,MS_CLIENT_ID=YOUR_MS_CLIENT_ID,MS_TENANT_ID=common \
     --set-secrets SESSION_SECRET=SESSION_SECRET:latest,TOKEN_ENCRYPTION_KEY=TOKEN_ENCRYPTION_KEY:latest,ADMIN_PASSWORD_DIGEST=ADMIN_PASSWORD_DIGEST:latest,GOOGLE_CLIENT_SECRET=GOOGLE_CLIENT_SECRET:latest,MS_CLIENT_SECRET=MS_CLIENT_SECRET:latest
   ```

5. 独自ドメインはロードバランサを使わず Cloud Run のドメインマッピングで割り当て、`APP_BASE_URL` と OAuth の redirect_uri を本番ドメインに合わせる。Firestore では同一枠の二重予約防止と OAuth の更新・解除・再連携の排他が同一インスタンス内で行われるため、`--max-instances 1` が前提。

## バージョン・変更履歴

リリースごとに `vX.Y.Z` のタグと [GitHub Releases](https://github.com/namikawa/sukesan/releases) を作ります。各版の変更は [CHANGELOG.md](CHANGELOG.md)、リリース手順は [docs/release.md](docs/release.md) を参照してください。

## 開発

```bash
bundle exec rspec          # テスト
bundle exec rubocop        # Lint（-a で自動修正）
```

- テストは `.env` を読み込まず、ダミーの環境変数と一時保存先を使う。実データに触れていないかは、`data/`・`log/`・`.env` へのアクセスを例外にするガードを先に読み込む `bundle exec ruby -r ./spec/support/protected_file_guard.rb -S rspec` で確かめられる。
- `firestore` タグ付きの spec（ストアと HTTP リクエスト）はエミュレータ（`FIRESTORE_EMULATOR_HOST`）がある場合のみ実行される。CI と同じ対象は `bundle exec rspec --tag firestore` で実行する。`docker compose up --build` でアプリ＋エミュレータの本番相当も起動できる。
- CSP 維持のため、ERB に inline `<script>` や inline イベントハンドラは書かず、JavaScript は `public/*.js` に分離して読み込む。
- 構成: 起動設定と共通フィルタは `app.rb`、ルートは `routes/`、Web ヘルパは `helpers/`、ドメインロジックは `lib/`、ビューは `views/`、テストは `spec/`。

## 注意・制約

- ワンタイム URL を知る人は期限内・未使用なら登録できるため、共有先に注意する。
- 反映先は Google の `primary` カレンダー。本番は HTTPS 必須。
