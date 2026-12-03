# 外部連携 API リファレンス（/api/v1）

同一マシン上の別システム（チャットベースの AI エージェント等）から SUKESAN を操作するための JSON API です。この文書は連携先を実装するための完全なリファレンスです。SUKESAN 本体の機能・セットアップは [README](../README.md) を参照してください。

## 概要

この API でできることは次のとおりです。

- 空き候補の検索（管理者カレンダーの空き時間を、営業時間・曜日・祝日・昼休憩の設定に従って算出する）
- 予定の直接登録と取消（相手との調整が済んだ枠を管理者カレンダーへ登録する／登録した予定を取り消す）
- 仮押さえ（複数候補を `[仮ブロック]` として確保し、あとで 1 件に決定する）
- ワンタイム URL（チケット）の発行と無効化（依頼者に枠を選んでもらう場合）
- チケットの参照（発行済み URL・予約・仮押さえの状態確認）
- 日程調整専用キーによる秘書の空き検索・予約・結果照会と、相手との調整案件の記録・再開

予約・仮押さえ・ワンタイム URL はすべて内部的に同じ「チケット」で表現されます。API 経由で登録した予約も管理画面 `/tickets` に並び、無効化・取消で巻き戻せます。

ベース URL は `http://127.0.0.1:<PORT>`（`PORT` の既定は 3000）です。パスにバージョン（`v1`）を含み、バージョン交渉の仕組みはありません。

各版の変更は [CHANGELOG](../CHANGELOG.md) に記載し、この API に互換性のない変更を入れるときは「変更」の先頭に書きます。レスポンスの JSON にはフィールドが追加されることがあるため、連携先は未知のフィールドを無視してください。

## 有効化と接続

- `/settings` で用途に合ったキーを発行すると、そのキーに対応する API が有効になります。通常の API には参照・書き込みキーを、秘書の日程調整には日程調整専用キーを使います。MCP クライアントから利用する場合は [ローカル MCP のセットアップ](mcp-setup.md) を参照してください。
- SUKESAN は直接接続してきた相手の `REMOTE_ADDR` を確認します。loopback（`127.0.0.1` / `::1`）以外は 403 `forbidden` になります。`X-Forwarded-For` はこの判定に使いません。
- 同じマシンのリバースプロキシが loopback に転送すると、外部からのリクエストでも SUKESAN にはプロキシの loopback アドレスが見えます。Web 画面を公開する場合は、公開側で `/api/` 配下を転送対象から除外し、API クライアントにはローカル専用の接続先を設定してください。

## 認証と権限

認証は `Authorization: Bearer <キー>` ヘッダのみです。クエリ・ボディでキーを渡すことはできません。

```
Authorization: Bearer 0123456789abcdef...（64 文字）
```

### キーの発行と失効

参照・書き込みキーと日程調整専用キーは、管理画面 `/settings` で個別に発行・失効できます。

| 項目 | 内容 |
|---|---|
| システム名（ラベル） | 必須・50 文字以内・`:` を含められない・同じ用途内で重複不可。監査ログに記録します。参照・書き込みキーではレート制限と冪等キーの単位にも使います |
| 権限（スコープ） | 参照・書き込みキーは `read` / `write` から選ぶ（既定 `read`）。日程調整専用キーは日程調整専用の操作に使います |
| キー本体 | サーバが生成する 64 文字の 16 進文字列 |
| 登録数 | 参照・書き込みキーと日程調整専用キーでそれぞれ最大 20 件 |

サーバには SHA-256 ダイジェストのみを保存し、キー本体は発行直後の画面で一度だけ表示します（再表示不可）。紛失した場合は削除して再発行してください。`/settings` でキーを削除すると即座に認証不可になります。

照合はダイジェスト同士の定数時間比較です。一致するキーが無い・ヘッダが無い場合は 401 `unauthorized` を返し、監査ログに `api_auth_failed` を記録します。

### スコープ

| スコープ | できること |
|---|---|
| `read` | 参照系（GET）のみ |
| `write` | 参照系に加えて書き込み系（POST）も可能。`read` を包含する |
| 日程調整専用 | `/api/v1/scheduling/` の空き検索・結果照会・予約と、発行したキーに紐付く会話の操作 |

通常の API で POST するには `write` キーが必要です。スコープ導入前に発行されたキーは `read` として扱います。日程調整専用キーで使える操作はエンドポイント表に記載しています。権限不足の場合は 403 `insufficient_scope` を返し、監査ログに `api_scope_denied` を記録します。

`write` キーは管理者相当の権限を持ちます。詳細は「制約・運用上の注意」を参照してください。

### 日程調整の委任設定

日程調整専用キーによる予約は、`/settings` の「日程調整の委任設定」で許可します。設定はすべての専用キーに適用されます。

| 設定 | 既定値 | 作用 |
|---|---|---|
| 秘書による自動確定を許可する | オフ | オンにすると新規予約が可能。空き検索と結果照会はオフでも利用できる |
| 参加者追加・招待を秘書に任せる | オフ | 依頼者と合意した参加者の追加と招待を許可する |
| 自動確定を許す所要時間（分） | 空欄（追加制限なし） | 15 分の正の倍数で指定した所要時間だけを自動確定の対象にする |
| 昼休憩を守る | オン | 昼休憩の警告が付く枠を検索・予約の候補から除く |
| 午前を優先する | オフ | 正午までに終了する候補を提示・予約の両方で優先する |
| 終日休暇とみなす追加の表記 | 空欄 | 既定の休暇表記に加え、指定した表記を含む終日予定の日を候補から除く |

自動確定には再起動後も使える固定の暗号鍵が必要です。本番では `TOKEN_ENCRYPTION_KEY` を維持します。開発環境では同変数が未設定の場合、固定の `SESSION_SECRET` から導出できます。

### チェックの順序

エラーの切り分けのため、判定は次の順に行われます。

1. 対象の用途で発行済みのキーが 0 件 → 404 `not_found`
2. 接続元が loopback でない → 403 `forbidden`
3. キーが一致しない → 401 `unauthorized`
4. 参照・書き込み共通のレート制限を超過 → 429 `rate_limited`
5. キーの用途で許可されていない書き込み → 403 `insufficient_scope`
6. 書き込みの POST の追加レート制限を超過 → 429 `rate_limited`
7. 各エンドポイントの入力検証 → 400
8. Google カレンダー未連携 → 503（空き検索など、連携を必要とする操作。日程調整の予約・結果照会は各エンドポイントの応答を参照）

## 共通仕様

### リクエスト

- 書き込み系（POST）のボディは JSON オブジェクトで、`Content-Type: application/json` を付けます。フォーム形式（`application/x-www-form-urlencoded`）は JSON として解釈できないため 400 `invalid_params` になります。
- ボディの上限は 64KB（65,536 バイト）です。超過は 400 `invalid_params`。
- 空のボディは `{}`（すべて既定値）として扱います。トップレベルが配列などオブジェクト以外の場合は 400 `invalid_params`。
- CSRF トークンは不要です（`/api/` 配下は検証対象外。Cookie・セッションを認証に使わないため CSRF が成立しない）。
- `POST /api/v1/bookings` の冪等キーは `Idempotency-Key` ヘッダで渡します。日程調整専用の予約では検索時に発行された `request_id` を使います。

### レスポンス

- 成功・エラーとも `Content-Type: application/json` と `Cache-Control: no-store`（および `Pragma: no-cache`）が付きます。
- エラーは常に次のエンベロープです。`message` は日本語の説明文で、内容は将来変わり得ます。分岐は `code` と HTTP ステータスで行ってください。

```json
{"error": {"code": "invalid_params", "message": "title は 100 文字以内の文字列で指定してください（必須）。"}}
```

- 例外的に、想定外のサーバエラー（500）だけは JSON エンベロープではなくプレーンテキストを返します。パースに失敗し得るため、ステータスコードで判定してください。

### 日時の扱い

- 日時は ISO8601、時間帯は `{"starts_at": ..., "ends_at": ...}` のオブジェクトで統一しています。
- サーバのタイムゾーンは `APP_TIMEZONE`（既定 `Asia/Tokyo`）に固定されています。応答の日時はこのタイムゾーンのオフセット付き（例 `2026-08-04T10:00:00+09:00`）です。ただし保存済みの日時（`created_at` / `used_at` / `slot` / `holds` など）は保存時の表記をそのまま返します。
- 入力の日時にはオフセットまたは `Z`（UTC）を指定できます。日程調整専用の予約ではこの指定が必須です。通常の API で省略すると `APP_TIMEZONE` のローカル時刻として解釈されます。時間帯は同じ瞬間を指す値で照合します。`slot_starts_at` は文字列の完全一致で照合するため、応答で返った `starts_at` をそのまま送り返してください。
- 日付のみのパラメータ（`date` / `start_date` / `end_date`）は `YYYY-MM-DD` 形式です。

### チケット識別子

- API 上のチケット識別子（パスの `:id`）は `~xxxxxxxx` 形式の短縮 ID です。トークンの HMAC-SHA256 の先頭 8 桁（16 進）で、アクセスログ・監査ログに現れる ID と同一なので運用時に相関できます。
- 短縮 ID から生トークンは復元できません。生トークン（ワンタイム URL）を返すのは次の 2 か所だけです。
  - `POST /api/v1/tickets` の応答（依頼者へ渡すため）
  - `GET /api/v1/tickets/:id` の応答（`write` キーかつ状態が `active` のときのみ）
- 短縮 ID で参照・操作できるのは、直近 30 日に発行された通常の一覧対象です。短縮 ID の衝突判定には、結果照会の有効期間内にある日程調整の元の試行（未確認・確定済み・取消済み）も含めます。
- Firestore で短縮 ID から対象を特定する際は、TTL で削除される前のものを含め、保存中のチケットをすべて読みます。日程調整の結果照会期間はチケット本文の日時で判定し、参照・操作できるかは一覧に使う日時も確認します。
- 複数が一致した場合は 409 `ambiguous_id`、判定に必要な記録を読み取れない場合は 503 `ticket_lookup_unavailable` で中止します。一致がなく、または一致が 1 件でその記録が一覧の対象外なら 404 `not_found` です。
- 日程調整専用 API の `request_id` は空き検索で発行される依頼 ID です。結果の照会には、発行時と同じ有効な専用キーを使います。確定した予約を通常の API から参照・取消するときは、結果に含まれる短縮 ID `booking_id` を使います。

### レート制限

| 対象 | 上限 | 単位 |
|---|---|---|
| 参照・書き込みキーのリクエスト | 60 回 / 60 秒 | API キーのシステム名（ラベル）ごと |
| 日程調整専用キーのリクエスト | 60 回 / 60 秒 | 発行した専用キーごと |
| 参照・書き込みキーの POST | 追加で 10 回 / 60 秒 | API キーのシステム名ごと |
| 日程調整専用キーの予約・会話の開始・会話の進行操作 | 追加で 10 回 / 60 秒 | 発行した専用キーごと |

- 数え方は 60 秒のスライディングウィンドウです。GET、希望時間帯の POST 検索、返信から会話を特定する POST、Slack 案件を一括照会する POST は、参照・書き込み共通の枠だけを消費します。
- IP ではなくキー単位で数えるため、キーを分けると枠も分かれます。
- 超過は 429 `rate_limited`。`Retry-After` は付かないため、60 秒待って再試行してください。
- カウンタはプロセス内メモリに保持します（再起動でリセット）。

## 使い方の例

空き候補を探して登録し、あとで取り消す流れ:

```bash
KEY="発行した API キー"; BASE=http://127.0.0.1:3000; AUTH="Authorization: Bearer $KEY"

curl -H "$AUTH" "$BASE/api/v1/availability?start_date=2026-08-04&end_date=2026-08-08&duration_minutes=30"

# Idempotency-Key を付けると、タイムアウト後に再送しても二重登録にならない
curl -X POST -H "$AUTH" -H "Content-Type: application/json" -H "Idempotency-Key: yamada-0804" \
  -d '{"slot": {"starts_at": "2026-08-04T10:00:00+09:00", "ends_at": "2026-08-04T10:30:00+09:00"},
       "requester": "山田様", "title": "打ち合わせ",
       "attendees": ["yamada@example.com"], "send_invites": true}' \
  "$BASE/api/v1/bookings"
# => {"id":"~a1b2c3d4","status":"used","slot":{...},"meet_link":null}

curl -X POST -H "$AUTH" -H "Content-Type: application/json" \
  -d '{"notify_attendees": true}' "$BASE/api/v1/bookings/~a1b2c3d4/cancel"
```

依頼者に選んでもらうワンタイム URL の発行と、候補を押さえてから決める仮押さえ:

```bash
curl -X POST -H "$AUTH" -H "Content-Type: application/json" \
  -d '{"ttl_hours": 72}' "$BASE/api/v1/tickets"
# => {"id":"~...","url":"http://127.0.0.1:3000/t/<token>","status":"active",...}

curl -X POST -H "$AUTH" -H "Content-Type: application/json" \
  -d '{"slots": [{"starts_at": "2026-08-04T10:00:00+09:00", "ends_at": "2026-08-04T10:30:00+09:00"},
                 {"starts_at": "2026-08-05T14:00:00+09:00", "ends_at": "2026-08-05T14:30:00+09:00"}],
       "requester": "山田様", "title": "打ち合わせ"}' "$BASE/api/v1/holds"

curl -X POST -H "$AUTH" -H "Content-Type: application/json" \
  -d '{"slot_starts_at": "2026-08-04T10:00:00+09:00"}' "$BASE/api/v1/holds/~a1b2c3d4/confirm"
```

日程調整専用キーで空き候補を取得し、依頼者が選んだ時刻を予約する例です。日付と `request_id` は実際の検索条件と応答に合わせてください。

```bash
BASE=http://127.0.0.1:3000
SCHEDULING_AUTH="Authorization: Bearer <日程調整専用キー>"

curl -H "$SCHEDULING_AUTH" \
  "$BASE/api/v1/scheduling/availability?start_date=2027-02-03&end_date=2027-02-03&duration_minutes=30"

curl -X POST -H "$SCHEDULING_AUTH" -H "Content-Type: application/json" \
  -d '{"request_id": "availability_87d6579d-d4ec-455c-aa97-51e50f8f67b6",
       "requester_name": "山田様", "title": "打ち合わせ",
       "selected_starts": ["2027-02-03T10:00:00+09:00"]}' \
  "$BASE/api/v1/scheduling/bookings"

curl -H "$SCHEDULING_AUTH" \
  "$BASE/api/v1/scheduling/requests/availability_87d6579d-d4ec-455c-aa97-51e50f8f67b6"
```

照会で予約が確認できた場合の応答例です。

```json
{
  "request_id": "availability_87d6579d-d4ec-455c-aa97-51e50f8f67b6",
  "status": "confirmed",
  "booking_id": "~a1b2c3d4",
  "starts_at": "2027-02-03T10:00:00+09:00",
  "ends_at": "2027-02-03T10:30:00+09:00"
}
```

## チケットの状態と操作の対応

チケットは次の状態を取ります。`status` は保存値と時刻から導出され、`expires_at` は期限を持つ状態（`active` / `held`）のときだけ値が入ります。

| status | 意味 | 期限 |
|---|---|---|
| `active` | 発行済み・未使用。ワンタイム URL として利用できる | `created_at` + `ttl_hours`（24 / 72 / 168 時間） |
| `held` | 仮押さえ中。`[仮ブロック]` の予定がカレンダーに存在する | `held_at` + 7 日 |
| `used` | 予約が確定している（直接予約・仮押さえからの決定・依頼者による登録） | なし（終端） |
| `cancelled` | 予約の取消、または仮押さえの全取りやめで終了した | なし（終端） |
| `revoked` | 管理者・API が無効化した | なし（終端） |
| `expired` | `active` / `held` のまま期限を過ぎた | なし |
| `unconfirmed` | 予約・仮押さえの作成または決定の結果を確認できていない | なし |

遷移は次のとおりです。

```
（発行）        → active
active + 予約   → used          POST /api/v1/bookings（内部で 1 枚発行して即消費）/ 依頼者の登録
active + 仮押さえ → held         POST /api/v1/holds（同上）/ 依頼者の仮押さえ
active/held + 無効化 → revoked   POST /api/v1/tickets/:id/revoke（held のまま期限を過ぎた expired も可）
held + 決定     → used          POST /api/v1/holds/:id/confirm
held + 全取りやめ → cancelled    POST /api/v1/holds/:id/cancel
held + 最後の候補を削除 → cancelled  POST /api/v1/holds/:id/slots/delete
used + 取消     → cancelled     POST /api/v1/bookings/:id/cancel
active/held + 時間経過 → expired
```

状態ごとに受け付ける操作は次のとおりです。条件に合わない状態への操作は通常 409 `invalid_state` です。`unconfirmed` の予約取消や仮押さえの決定・候補削除・取りやめ、または確認できていない直接予約の同じキーでの再送は 503 `calendar_operation_unconfirmed` です。元の Google カレンダーで予定を確認してください。

| 操作 | 受け付ける状態 |
|---|---|
| `GET /api/v1/tickets/:id` | すべて（`url` を含めるのは `active` かつ `write` キーのときだけ） |
| `POST /api/v1/tickets/:id/revoke` | `active` / `held`、および仮押さえ中に期限を過ぎた `expired` |
| `POST /api/v1/bookings/:id/cancel` | `used` かつイベント ID を保存しており、秘書による変更・取消の結果確認のために保護されていない予約 |
| `POST /api/v1/holds/:id/confirm` | `held` かつ選んだ候補が、秘書による変更・取消の結果確認のために保護している時間帯と重ならないこと |
| `POST /api/v1/holds/:id/slots/delete` | `held` |
| `POST /api/v1/holds/:id/cancel` | `held` |

保存データが破損・改ざんされて未知の状態値を持つチケットは `invalid` として扱い、いずれの操作も受け付けません（fail-closed）。`invalid` は一覧の `status` 絞り込みでは指定できません。

## エンドポイント

日程調整専用キーを使う操作と、通常の参照・書き込みキーを使う操作があります。

| メソッド | パス | 権限 | 説明 |
|---|---|---|---|
| GET | [`/api/v1/calendars/google/events`](#get-apiv1calendarsgoogleevents) | read | 指定日（`date`・既定は当日）のイベント一覧 |
| GET | [`/api/v1/availability`](#get-apiv1availability) | read | 空き候補の検索（`start_date` / `end_date` / `duration_minutes`） |
| GET | [`/api/v1/scheduling/availability`](#get-apiv1schedulingavailability) | 日程調整専用 | 秘書が提示できる空き候補を検索 |
| POST | [`/api/v1/scheduling/availability`](#post-apiv1schedulingavailability) | 日程調整専用 | 希望時間帯に絞って空き候補を検索 |
| GET | [`/api/v1/scheduling/requests/:id`](#get-apiv1schedulingrequestsid) | 日程調整専用 | 元の依頼 ID で予約結果を照会 |
| POST | [`/api/v1/scheduling/bookings`](#post-apiv1schedulingbookings) | 日程調整専用 | 依頼者が許可した日時の中から 1 枠を予約 |
| POST | [`/api/v1/scheduling/conversations`](scheduling-conversations.md) | 日程調整専用 | 所有者が任せた相手との調整を開始 |
| POST | [`/api/v1/scheduling/conversations/:id/booking-change`](scheduling-conversations.md) | 日程調整専用 | 確定後の依頼・候補・同意を照合し、変更・取消と結果連絡を進める |
| GET | [`/api/v1/scheduling/conversations/:id`](scheduling-conversations.md) | 日程調整専用 | 会話の状況と提示した候補を照会 |
| POST | [`/api/v1/scheduling/conversations/resolve`](scheduling-conversations.md) | 日程調整専用 | 窓口から届いた返信の情報で会話を特定 |
| POST | [`/api/v1/scheduling/conversations/followup_cases`](#post-apiv1schedulingconversationsfollowup_cases) | 日程調整専用 | 指定の Slack Bot の案件を最大 10 件まとめて照会 |
| POST | [`/api/v1/scheduling/conversations/:id/actions`](scheduling-conversations.md) | 日程調整専用 | 提示・送信・返信に基づく予約・結果照会を進める |
| GET | [`/api/v1/tickets`](#get-apiv1tickets) | read | チケット一覧（`status` / `page` / `per` で絞り込み） |
| GET | [`/api/v1/tickets/:id`](#get-apiv1ticketsid) | read | チケット 1 件（write かつ未使用ならワンタイム URL も返す） |
| POST | [`/api/v1/tickets`](#post-apiv1tickets) | write | ワンタイム URL の発行（`ttl_hours`） |
| POST | [`/api/v1/tickets/:id/revoke`](#post-apiv1ticketsidrevoke) | write | チケットの無効化（仮押さえ中なら予定も削除） |
| POST | [`/api/v1/bookings`](#post-apiv1bookings) | write | 確定した枠をカレンダーへ直接登録 |
| POST | [`/api/v1/bookings/:id/cancel`](#post-apiv1bookingsidcancel) | write | 登録済み予約の取消（`notify_attendees`） |
| POST | [`/api/v1/holds`](#post-apiv1holds) | write | 候補を最大 5 件 `[仮ブロック]` として確保 |
| POST | [`/api/v1/holds/:id/confirm`](#post-apiv1holdsidconfirm) | write | 仮押さえから 1 件に決定し、他の候補を削除 |
| POST | [`/api/v1/holds/:id/slots/delete`](#post-apiv1holdsidslotsdelete) | write | 仮押さえの候補を 1 件だけ取り下げる |
| POST | [`/api/v1/holds/:id/cancel`](#post-apiv1holdsidcancel) | write | 仮押さえの全取りやめ |

以下、パラメータ表の「必須」は必須項目、それ以外は任意項目です。

### GET /api/v1/calendars/google/events

必要な権限: `read`。指定日の Google カレンダー（`primary`）のイベント一覧を返します。

| 名前 | 型 | 必須 | 制約・既定値 |
|---|---|---|---|
| `date` | string（クエリ） | | `YYYY-MM-DD`。省略時は `APP_TIMEZONE` での今日 |

対象期間はその日の 0:00 から翌日 0:00（ローカルタイム）です。繰り返し予定は個別の予定へ展開され、ページネーションは内部で辿ります。

成功（200）:

```json
{
  "date": "2026-08-04",
  "events": [
    {
      "id": "abc123def456",
      "title": "朝会",
      "starts_at": "2026-08-04T10:00:00+09:00",
      "ends_at": "2026-08-04T11:00:00+09:00",
      "location": "会議室 A",
      "all_day": false
    }
  ]
}
```

| フィールド | 説明 |
|---|---|
| `date` | 対象日（リクエストの `date`、省略時は当日） |
| `events[].id` | Google カレンダーのイベント ID |
| `events[].title` | 件名。Google 側に件名が無ければ null |
| `events[].starts_at` / `ends_at` | 開始・終了。終日予定はその日の 0:00 になる |
| `events[].location` | 場所。未設定なら null |
| `events[].all_day` | 終日予定か |

エラー:

| code | HTTP | 条件 |
|---|---|---|
| `invalid_date` | 400 | `date` が `YYYY-MM-DD` として解釈できない（このエンドポイントのみ `invalid_params` ではなく `invalid_date`） |
| `provider_not_connected` | 503 | Google カレンダーが未連携、またはトークンの更新に失敗している |
| `upstream_error` | 502 | Google API 呼び出しが失敗した |

### GET /api/v1/availability

必要な権限: `read`。指定期間・所要時間の空き候補を返します。依頼者向け画面の検索と同じロジック・制約です。

| 名前 | 型 | 必須 | 制約・既定値 |
|---|---|---|---|
| `start_date` | string（クエリ） | 必須 | `YYYY-MM-DD` |
| `end_date` | string（クエリ） | 必須 | `YYYY-MM-DD` |
| `duration_minutes` | integer（クエリ） | 必須 | 15 分単位の正の整数（15 / 30 / 45 …） |

算出のルール:

- 対象は営業日（`/settings` の調整可能な曜日に一致し、かつ日本の祝日でない日）のみ。
- 期間内の営業日が 5 日を超える場合は先頭 5 日で打ち切り、`capped` を `true` にします。期間の走査自体も最大 366 日で止まります。
- 候補は営業時間内・30 分刻みで、既存の予定と重ならない枠だけを返します。終日予定は時間を専有しないものとして扱い、候補を塞ぎません。
- 同じ Google 連携先で結果を確認できていない予約・仮押さえの枠も候補から除きます。
- 現在時刻 + 5 分より手前に始まる枠（過去・直前）は除外します。
- 営業日が 1 日も無い期間は `days` が空配列（`capped` は `false`）になります。

成功（200）:

```json
{
  "duration_minutes": 30,
  "capped": false,
  "days": [
    {
      "date": "2026-08-04",
      "slots": [
        {"starts_at": "2026-08-04T09:00:00+09:00", "ends_at": "2026-08-04T09:30:00+09:00", "lunch_warning": false},
        {"starts_at": "2026-08-04T12:00:00+09:00", "ends_at": "2026-08-04T12:30:00+09:00", "lunch_warning": true}
      ]
    }
  ]
}
```

| フィールド | 説明 |
|---|---|
| `duration_minutes` | リクエストの所要時間（分） |
| `capped` | 営業日 5 日で打ち切ったか |
| `days[].date` | 日付 |
| `days[].slots[]` | その日の空き候補（開始時刻順） |
| `slots[].lunch_warning` | その枠を取ると昼休憩の連続確保（`/settings` の時間帯・分数）が崩れることを示す印。候補自体は選択できる |

候補はスナップショットです。予約・仮押さえの時点でサーバが空きを取り直して再検証するため、間に別の予定が入れば 409 `slot_taken` になります。

エラー:

| code | HTTP | 条件 |
|---|---|---|
| `invalid_params` | 400 | `start_date` / `end_date` の欠落・形式不正、`duration_minutes` の欠落・非数値・15 分の倍数でない・0 以下 |
| `provider_not_connected` | 503 | Google カレンダーが未連携 |
| `upstream_error` | 502 | Google の予定を取得できない、または結果未確認の予約枠を読み取れない |

### GET /api/v1/scheduling/availability

日程調整専用キーで、Google プライマリカレンダーの空き候補を検索します。`start_date` と `end_date`（`YYYY-MM-DD`）および `duration_minutes`（15 分の正の倍数）を指定します。範囲は両端を含み、終了日は開始日以降です。

候補は営業開始から 30 分刻みで、設定の営業時間・営業日（設定曜日で日本の祝日以外）に収まり、開始が現在時刻の 5 分後以降の枠です。時間指定の予定、同じ Google 連携先で結果未確認の予約・仮押さえの枠、「予定あり」の終日予定や終日の休暇は候補を塞ぎます。終日の休暇は「空き」表示でも対象です。「昼休憩を守る」がオンの場合は昼休憩の警告が付く枠も除きます。

候補は開始日時順です。「午前を優先する」がオンの場合は正午までに終了する枠を先に並べます。`priority` はこの順序で付く 1 始まりの番号です。

検索は先頭 5 営業日までで、日付の走査は最大 366 日です。`slots` が空なら、調べた範囲に条件に合う候補がありません。上限で未検索の日が残る場合は `unsearched_period` に両端を含む日付範囲が入り、調べ終わった場合は `null` です。

成功時は HTTP 200 です。たとえば自動確定の条件を満たす場合は次のような結果になります。

```json
{
  "request_id": "availability_87d6579d-d4ec-455c-aa97-51e50f8f67b6",
  "query_only": false,
  "reason": null,
  "duration_minutes": 30,
  "slots": [
    {"starts_at": "2027-02-03T10:00:00+09:00", "ends_at": "2027-02-03T10:30:00+09:00", "priority": 1}
  ],
  "unsearched_period": null
}
```

`query_only: true` のとき、`reason` は `booking_unavailable`（自動確定がオフ、固定の暗号鍵がない、または予約に必要な記録を読み書きできない）か `duration_not_allowed`（所要時間が許可リスト外）です。記録を読み取れない場合の候補は、Google から取得できた予定で計算します。実際の確定時には最新の設定と空きを再確認します。

固定の暗号鍵がないときや、予約に必要な記録を読み書きできないときは、照会専用の `request_id` を返します。この ID は保存されず、復旧後も予約・結果照会は 404 `not_found` になります。

入力不正は 400 `invalid_params`、Google の未連携や認証情報の更新失敗は 503 `provider_not_connected`、検索に必要な予定の取得失敗は 502 `upstream_error` です。

### POST /api/v1/scheduling/availability

日程調整専用キーで、希望時間帯を指定して空き候補を検索します。JSON ボディの必須項目は `start_date`、`end_date`、`duration_minutes`、`windows` です。日付の形式と所要時間の条件は GET と共通で、`duration_minutes` は JSON の整数で指定します。

```json
{
  "start_date": "2027-02-02",
  "end_date": "2027-02-04",
  "duration_minutes": 30,
  "windows": [
    {"starts_at": "2027-02-02T13:00:00+09:00", "ends_at": "2027-02-02T17:00:00+09:00"},
    {"starts_at": "2027-02-04T09:00:00+09:00", "ends_at": "2027-02-04T12:00:00+09:00"}
  ]
}
```

`windows` は 1〜100 件の配列です。各要素には秒と時差付きの `starts_at` と、それより後の `ends_at` を指定します。時差は `+09:00` や `Z` の形式です。候補の全体が、指定の日付範囲（アプリのタイムゾーン）といずれか一つの時間帯に収まる必要があります。

日付範囲のうち、希望時間帯と重なる日を最大 366 日走査し、先頭 5 営業日まで検索します。上限に達した場合の `unsearched_period` は、未検索の初日と対象範囲の末日を示します。応答の形式、候補の優先順、エラーは GET と共通です。GET や結果照会と同じ毎分 60 回の枠を使います。時間帯を指定せずに検索する場合は GET を使います。

### GET /api/v1/scheduling/requests/:id

元の空き検索で発行した `request_id` をパスの `:id` に入れ、検索時と同じ有効な日程調整専用キーで予約結果を照会します。結果は 200 で、下の[予約結果の表](#日程調整の予約結果)に従います。結果が未確定なら、元の連携先の予定を確認できたときに状態を更新します。Slack で確定した予約の変更・取消の結果が分からない間は `unknown` を返し、この照会では更新しません。ワーカーの照合か、管理画面での結果の記録で更新されます。この照会による予定の作成や招待の送信は発生しません。

検索で発行した未使用の依頼 ID の有効期間は 24 時間です。予約の試行を記録した依頼は最初の試行の記録から 30 日間照会できます。自動確定を停止した後も、照会には同じキーと有効期間を使います。無効な形式、存在しない ID、別のキーで発行された ID、期限切れの ID は 404 `not_found` です。

### POST /api/v1/scheduling/bookings

日程調整専用キーを使い、依頼者が確定を許可した条件から 1 枠を予約します。`selected_starts` と `windows` のどちらか一方を指定します。

| 名前 | 型 | 必須 | 制約・既定値 |
|---|---|---|---|
| `request_id` | string | 必須 | 同じキーで行った空き検索の応答で得た依頼 ID。新規予約に使えるのは発行から 24 時間以内 |
| `requester_name` | string | 必須 | 依頼者名。前後の空白を除いて 1〜100 文字 |
| `title` | string | 必須 | 予定名。前後の空白を除いて 1〜100 文字 |
| `selected_starts` | array of strings | いずれか必須 | 依頼者が選んだ、検索時に提示された開始日時の配列（1〜100 件） |
| `windows` | array of objects | いずれか必須 | 依頼者が確定を許可した時間帯の配列（1〜100 件）。各要素は `starts_at` とそれより後の `ends_at` を持つ |
| `attendees` | array of strings | | 合意した参加者の確認済みメールアドレス。空要素と大文字・小文字を区別しない重複を除いて最大 50 件。省略時は空配列 |
| `send_invites` | boolean | | `true` で参加者全員に Google の招待メールを送る。`attendees` に 1 件以上必要。既定は `false` |

日時は `YYYY-MM-DDTHH:MM:SS+09:00` のように秒と時差を付けます。`Z` も指定できます。元の検索の日付・希望時間帯と、今回の確定を許可された日時の共通部分を最新のカレンダーで調べ、優先順で選びます。`windows` を使う場合は、候補の全体が確定を許可された一つの時間帯に収まる必要があります。検索時に希望時間帯を指定していた場合は、同じ枠の全体が検索時のいずれか一つの時間帯にも収まる必要があります。許可された日時に空きがなくなった場合は `rejected` になります。

参加者の指定には所有者の「参加者追加・招待を秘書に任せる」設定が必要です。連携時に取得できた所有者のメールアドレスは参加者に加わります。予約条件の項目は表のとおりです。非公開・会議 URL などの指定を追加すると 400 `invalid_params` を返します。

新規予約の成立時は 201 `confirmed`、保存済みの結果や予約の成否を示すその他の結果は 200 です。入力不正は 400 `invalid_params`、依頼 ID が無効または期限切れの場合は 404 `not_found` です。有効な依頼 ID を取得できていれば、応答を受け取れなかったときはまず結果照会を使います。

#### 日程調整の予約結果

指定した `request_id` と結果の `status` を返します。`confirmed` と `cancelled` には `booking_id`、`starts_at`、`ends_at` が入り、取消結果には `google_deleted` も入ります。予約の再検索が上限に達した場合、確定・取消・空きなしの結果には `unsearched_period` が含まれることがあります。

| `status` | 意味 |
|---|---|
| `no_record` | 結果照会時のみ。有効な依頼 ID を発行済みで、予約の試行記録がまだない |
| `confirmed` | Google カレンダーへの登録を確認した。`booking_id` を使い、通常の API でチケットの照会（`read` / `write`）や予約の取消（`write`）ができる |
| `cancelled` | SUKESAN で取消済み。`google_deleted: true` は Google 側に予定がないことを記録済み。`false` は削除の確認を保存できていない状態 |
| `rejected` | 予約を登録できなかった。`reason` に理由を返す |
| `unknown` | 予約の作成・確定後の変更・取消の成否を確認できていない、または保存済みの依頼を読み取れない。同じ予約を指す依頼 ID には同じ未確認状態を返す。元の依頼 ID で照会する。結果が分からない場合は自動登録を止め、管理画面または元のカレンダーで確認する |
| `conflict` | 予約 POST で試行済みの依頼 ID に異なる内容を送った（`reason: content_mismatch`）、または元の試行の枠が今回の検索範囲に収まらない（`reason: original_outside_search`）。自動登録を止め、元の依頼 ID で結果を照会する。元の ID が分からなければ、管理画面か元の Google カレンダーで照合する |

`rejected` の `reason` は `booking_disabled`（自動確定が無効）、`calendar_changed`（元の Google 連携を変更または解除済み）、`duration_not_allowed`、`attendees_not_allowed`（参加者追加が委任範囲外）、`unoffered_slot`（提示していない開始日時を指定）、`no_available_slot`（空きがない、または選定枠の開始まで 5 分未満）、`upstream_rejected`（Google が登録を拒否）、`upstream_error`（Google の認証情報や空きの取得に失敗）、`request_expired`（予約処理中に期限切れ）のいずれかです。

新規予約の準備中に一時的な認証情報の読み込みや空きの取得に失敗すると `upstream_error` を返し、依頼は未使用のままです。また、記録を保存している間に依頼 ID の期限や選定枠のリードタイムを過ぎた場合は、Google へ送信せず `rejected` を記録します。

試行を記録した依頼 ID に同じ内容を送ると、保存された結果を返すか、元の Google 連携先で結果を照合します。日時の時差表記や配列の順序が異なっても、同じ内容として扱います。予定・招待・通知を再作成しません。

先行する予約の結果が未確認だった間に、有効な依頼 ID に予約の試行がまだ記録されていなければ、その ID で同じ内容を送ったときに元の試行に結び付けます。照合にはキー・Google 連携・所要時間・正規化した依頼内容を使います。元の枠全体が今回の検索の日付範囲と希望時間帯（指定した場合）に収まれば、元の依頼が先に確定していてもその結果を返します。範囲外なら新しい ID の予約・結果照会で `original_outside_search` を返します。元の予約が確定してから行った検索は、通常どおり別の依頼として扱います。

新しい ID には元の試行と同じ有効期限を適用します。同じ内容を初めて送る時点で元の試行の記録から 30 日が経過していれば、その予約 POST と以後の結果照会は 404 `not_found` です。初回の予約 POST で、旧形式の記録から元の試行の日時を確認できない場合は `unknown` を返します。

### POST /api/v1/scheduling/conversations/followup_cases

日程調整専用キーで、指定した Slack Bot の案件を一括照会します。Slack の認証結果から得た `team_id` と `user_id` を `account` に指定してください。

| 名前 | 型 | 必須 | 制約 |
|---|---|---|---|
| `account` | 文字列 | 必須 | `slack:<team_id>:<user_id>` 形式 |
| `ids` | 文字列の配列 | 必須 | 0〜10 件。各 ID は `conversation_` に続く 64 桁の小文字の16進数 |

HTTP 200 で `cases` 配列を返します。各要素は `id`、`account`、`peer`（相手の Slack ユーザー ID）、`title`、`status`、記録があれば `thread_id` と `offer_message_id` を含みます。投稿前など、記録のない項目は `null` または省略になります。

認証したキーの発行 ID と Bot がともに一致する案件を、入力順に重複を除いて返します。該当しない ID は配列に含まれません。`ids` が空でも認証を行い、有効なキーで結果が0件の場合は `{"cases":[]}` を返します。キーの失効や読み取りの失敗は HTTP エラーで返します。

### GET /api/v1/tickets

必要な権限: `read`。チケットの一覧を新しい順（発行日時の降順）で返します。管理画面 `/tickets` の API 版で、予約・仮押さえも内部チケットとしてここに並びます。対象は直近 30 日に発行されたものだけです。

| 名前 | 型 | 必須 | 制約・既定値 |
|---|---|---|---|
| `status` | string（クエリ） | | `active` / `held` / `used` / `revoked` / `cancelled` / `expired` / `unconfirmed` のいずれか。省略時は絞り込みなし |
| `page` | integer（クエリ） | | 既定 1。1 未満・範囲外は端へクランプする |
| `per` | integer（クエリ） | | `10` / `20` / `50` / `100` のみ。許可外・省略は 10 |

成功（200）:

```json
{
  "tickets": [
    {
      "id": "~a1b2c3d4",
      "status": "used",
      "created_at": "2026-08-04T09:00:00+09:00",
      "expires_at": null,
      "ttl_hours": 24,
      "requester": "山田様",
      "title": "打ち合わせ",
      "slot": {"starts_at": "2026-08-05T10:00:00+09:00", "ends_at": "2026-08-05T10:30:00+09:00"},
      "used_at": "2026-08-04T09:05:00+09:00",
      "holds": null
    }
  ],
  "page": 1,
  "total_pages": 1
}
```

| フィールド | 説明（null になる条件） |
|---|---|
| `id` | 短縮 ID |
| `status` | 上表のいずれか |
| `created_at` | 発行日時 |
| `expires_at` | 有効期限。`active` は `created_at` + `ttl_hours`、`held` は `held_at` + 7 日。その他の状態は null |
| `ttl_hours` | 発行時に選んだ有効期間（24 / 72 / 168）。未保存の古いチケットは 24 として扱う |
| `requester` | 依頼者名。予約・仮押さえの内容が未登録なら null |
| `title` | 予定名。同上 |
| `slot` | 確定した時間帯（`{starts_at, ends_at}`）。未確定（`active` / `held` / `unconfirmed` / 仮押さえの全取りやめ後）は null |
| `used_at` | 予約が確定した日時。未確定なら null |
| `holds` | 仮押さえ中の候補（`[{starts_at, ends_at}]`・開始時刻順）。`held` 以外は null |

生トークン・ワンタイム URL・仮押さえの Google イベント ID・holder_key は含めません。`total_pages` は最小 1 で、該当が無い場合 `tickets` は空配列です。

エラー:

| code | HTTP | 条件 |
|---|---|---|
| `invalid_params` | 400 | `status` が許可値以外 |

### GET /api/v1/tickets/:id

必要な権限: `read`。チケット 1 件の詳細を返します。フィールドは一覧の各要素と同じです。

| 名前 | 型 | 必須 | 制約・既定値 |
|---|---|---|---|
| `:id` | string（パス） | 必須 | 短縮 ID（`~xxxxxxxx`） |

`write` キーかつ状態が `active` のときだけ、ワンタイム URL を `url` フィールドで追加します（依頼者へ URL を渡し直すユースケース向け）。`read` キー、または `active` 以外の状態では `url` キー自体が存在しません。

成功（200）:

```json
{
  "id": "~a1b2c3d4",
  "status": "active",
  "created_at": "2026-08-04T09:00:00+09:00",
  "expires_at": "2026-08-05T09:00:00+09:00",
  "ttl_hours": 24,
  "requester": null,
  "title": null,
  "slot": null,
  "used_at": null,
  "holds": null,
  "url": "http://127.0.0.1:3000/t/xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx"
}
```

エラー:

| code | HTTP | 条件 |
|---|---|---|
| `not_found` | 404 | 該当する短縮 ID のチケットが無い（直近 30 日の範囲外を含む） |

### POST /api/v1/tickets

必要な権限: `write`。ワンタイム URL を発行します。生トークンを含む URL を返すのはこの応答と、`write` キーでの詳細取得（`active` のときのみ）だけです。

| 名前 | 型 | 必須 | 制約・既定値 |
|---|---|---|---|
| `ttl_hours` | integer | | `24` / `72` / `168` のみ（数値文字列も可）。省略・null・許可外はすべて 24 に落とす（fail-closed） |

成功（201）:

```json
{
  "id": "~a1b2c3d4",
  "url": "http://127.0.0.1:3000/t/xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx",
  "status": "active",
  "ttl_hours": 72,
  "created_at": "2026-08-04T09:00:00+09:00",
  "expires_at": "2026-08-07T09:00:00+09:00"
}
```

URL のホスト部は `APP_BASE_URL`（本番は必須。未設定の開発環境ではリクエストから組み立てる）に従います。監査ログに `ticket_create` を記録します（Slack 通知はありません）。

エラー:

| code | HTTP | 条件 |
|---|---|---|
| `invalid_params` | 400 | ボディが JSON オブジェクトでない・64KB 超過 |
| `insufficient_scope` | 403 | `read` キー |
| `rate_limited` | 429 | レート制限超過 |

### POST /api/v1/tickets/:id/revoke

必要な権限: `write`。発行済みチケットを無効化します（URL の漏えい・放置時の kill switch）。仮押さえ中だった場合は残っている `[仮ブロック]` の予定も削除します。仮押さえ中に期限を過ぎたチケット（`status` は `expired`）も無効化でき、カレンダーに残っている `[仮ブロック]` の予定を削除します。

| 名前 | 型 | 必須 | 制約・既定値 |
|---|---|---|---|
| `:id` | string（パス） | 必須 | 短縮 ID |

リクエストボディは不要です（送っても読みません）。

成功（200）:

```json
{"id": "~a1b2c3d4", "status": "revoked", "failed_deletes": 0}
```

| フィールド | 説明 |
|---|---|
| `failed_deletes` | 削除できなかった `[仮ブロック]` の件数。仮押さえ中（期限を過ぎたものを含む）でなければ 0。Google 未連携の場合は候補の全件が失敗として数えられる（無効化自体は成立する） |

エラー:

| code | HTTP | 条件 |
|---|---|---|
| `not_found` | 404 | 該当する短縮 ID のチケットが無い |
| `invalid_state` | 409 | 状態が `active` / `held` 以外（使用済み・取消済み・無効化済み・未使用のまま期限切れ・破損）。仮押さえ中に期限を過ぎた `expired` は受け付ける |
| `insufficient_scope` | 403 | `read` キー |

監査ログに `ticket_revoke` を記録します（Slack 通知はありません）。

### POST /api/v1/bookings

必要な権限: `write`。確定済みの枠を管理者カレンダーへ直接登録します。内部でチケットを 1 枚発行して即消費するため、登録した予約はチケット一覧に `used` で並び、`POST /api/v1/bookings/:id/cancel` で取り消せます。

| 名前 | 型 | 必須 | 制約・既定値 |
|---|---|---|---|
| `slot` | object | 必須 | `{"starts_at": ISO8601, "ends_at": ISO8601}` |
| `requester` | string | 必須 | 依頼者名。前後の空白を除いて 1〜100 文字 |
| `title` | string | 必須 | 予定名。前後の空白を除いて 1〜100 文字 |
| `attendees` | `array<string>` | | 参加者メールアドレス。最大 50 件。空要素と重複は除去する。主催者（連携時に取得した管理者のメール）は自動で先頭に加わる |
| `video_url` | string | | ビデオ会議 URL。`http://` / `https://` で始まる 2048 文字以内。`request_meet` との同時指定は不可。説明欄に載せ、チケットには保存しない |
| `request_meet` | boolean | | 既定 false。true で Google Meet のリンクを発行する |
| `send_invites` | boolean | | 既定 false。true のときだけ参加者へ Google の標準招待メールを送る（`sendUpdates=all`） |
| `private_event` | boolean | | 既定 false。true で `visibility: private` を付ける（カレンダーの共有相手には「予定あり」とだけ表示される） |
| `Idempotency-Key` | string（ヘッダ） | | ASCII の英数字・記号で 128 文字以内。詳細は「冪等性」を参照 |

真偽値の項目は JSON の `true` / `false` だけを受け付けます。`"1"` や `"true"` などの文字列は 400 です。

登録される予定は次の内容になります。

- 件名: `<title> - <requester> (from 調整ツール)`
- 説明: `依頼者: <requester>`（`video_url` を指定した場合は改行して `ビデオ会議: <video_url>`）
- カレンダー: `primary`

枠の妥当性（営業日・営業時間・30 分刻みの候補との一致・所要時間が 15 分の倍数・現在時刻 + 5 分以降・他の予定と重ならないこと）は、ロック内で空きを取り直して再検証します。クライアントが提示した値をそのまま信用しません。

成功（201）:

```json
{
  "id": "~a1b2c3d4",
  "status": "used",
  "slot": {"starts_at": "2026-08-05T10:00:00+09:00", "ends_at": "2026-08-05T10:30:00+09:00"},
  "meet_link": "https://meet.google.com/abc-defg-hij"
}
```

| フィールド | 説明 |
|---|---|
| `id` | 発行された内部チケットの短縮 ID。取消・参照に使う |
| `status` | 常に `used` |
| `slot` | 登録した時間帯 |
| `meet_link` | 発行された Google Meet の URL。`request_meet` を指定しなかった場合・Google が返さなかった場合・冪等キーによるリプレイ応答では null。チケットには永続化しないため、この応答でしか取得できない |

エラー:

| code | HTTP | 条件 |
|---|---|---|
| `invalid_params` | 400 | ボディの形式、各項目の欠落・型・上限違反、参加者の形式・件数、URL の形式、`request_meet` との排他、`Idempotency-Key` の長さ超過・使えない文字 |
| `insufficient_scope` | 403 | `read` キー |
| `slot_taken` | 409 | 再検証で枠が使えない（他の予定と衝突・営業日/営業時間外・過去や直前・候補に一致しない） |
| `idempotency_conflict` | 409 | 過去に同じ `Idempotency-Key` で登録し、取り消した予約がある（「冪等性」参照） |
| `upstream_error` | 502 | Google への登録が失敗した |
| `provider_not_connected` | 503 | Google カレンダーが未連携 |
| `calendar_operation_unconfirmed` | 503 | 予約結果や同じキーでの既存予約を確認できない。元の Google カレンダーで予定を確認する |
| `rate_limited` | 429 | レート制限超過 |

入力検証エラー・未連携ではチケットを発行しません。登録が失敗したと確認できた場合、内部チケットを無効化します。結果を確認できない記録は `unconfirmed` として参照できます。監査ログは成功時 `booking_created` / 登録失敗時 `booking_failed`、Slack 通知は成功時のみです。

### POST /api/v1/bookings/:id/cancel

必要な権限: `write`。確定済みの予約（`used`）を取り消し、Google の予定を削除します（`used` → `cancelled`）。削除対象のイベント ID はチケットに保存した値だけを使い、クライアントからは受け取りません。

| 名前 | 型 | 必須 | 制約・既定値 |
|---|---|---|---|
| `:id` | string（パス） | 必須 | 短縮 ID |
| `notify_attendees` | boolean | | 既定 false。true で Google から参加者へキャンセル通知を送る（`sendUpdates=all`）。招待メールを送った予約を取り消すときに指定する |

成功（200）:

```json
{"id": "~a1b2c3d4", "status": "cancelled", "event_deleted": true}
```

| フィールド | 説明 |
|---|---|
| `event_deleted` | 元の Google カレンダーで予定の削除または不在（404 / 410）を確認できれば `true`。作成時の連携情報がない旧予約、再連携で連携先を確認できない予約、削除を確認できなかった予約では `false`。SUKESAN での取消は成立する |
| `message` | `event_deleted: false` のときに返る案内。元の Google カレンダーで予定を確認し、残っていれば手動で削除する |
| `deletion_recorded` | 日程調整で確定した予約の削除確認を保存できなかった場合だけ `false` を追加する。応答は 200 で `status: cancelled` と `event_deleted: true` を返し、後の結果照会では `google_deleted: false` になることがある |

作成時の連携先を確認できない旧予約や再連携後の予約は、チケットの取消まで進め、Google への削除や参加者への取消通知は行いません。

取消後もチケットには登録内容（`requester` / `title` / `slot`）が残るため、一覧では `cancelled` として内容付きで参照できます（仮押さえの全取りやめによる `cancelled` は `slot` を持ちません）。

エラー:

| code | HTTP | 条件 |
|---|---|---|
| `not_found` | 404 | 該当する短縮 ID のチケットが無い |
| `invalid_params` | 400 | ボディの形式、`notify_attendees` が真偽値でない |
| `invalid_state` | 409 | `used` でない（未使用・仮押さえ中・既に取消済み・無効化済み）、イベント ID を保存していない古い予約、または秘書による変更・取消の結果確認のために保護している予約 |
| `provider_not_connected` | 503 | 作成時の連携が記録されている予約で、現在の連携が解除されているか、元の連携のトークン更新が失敗した |
| `calendar_read_unavailable` | 503 | 取消前に元の Google 連携の情報を読み取れない。取消状態と Google の予定はそのままなので、同じ予約 ID で再試行する |
| `cancellation_unconfirmed` | 503 | SUKESAN で取消状態を保存できたか確認できない。Google への削除と参加者への取消通知は未実行 |
| `calendar_operation_unconfirmed` | 503 | 元の登録結果を確認できていない。元の Google カレンダーで予定を確認する |
| `insufficient_scope` | 403 | `read` キー |

`cancellation_unconfirmed` の場合は予約の状態を照会します。確定済みなら同じ予約 ID で再試行し、取消済みなら元の Google カレンダーで予定を確認してください。この場合は監査ログに `booking_cancellation_unconfirmed` を記録し、管理者への Slack 通知にも未実行の操作と確認手順を添えます。

取消の保存を確認できた場合は監査ログに `booking_cancelled` を記録し、Slack へ通知します。削除に失敗した場合は手動削除を促し、削除確認の保存に失敗した場合はその旨を監査ログと通知に添えます。

### POST /api/v1/holds

必要な権限: `write`。複数の候補を `[仮ブロック]` として確保します。内部でチケットを 1 枚発行して `held` にするため、決定・取りやめ・無効化はチケットの短縮 ID で行います。

| 名前 | 型 | 必須 | 制約・既定値 |
|---|---|---|---|
| `slots` | `array<object>` | 必須 | `{"starts_at", "ends_at"}` の配列。1〜5 件。時間帯が互いに重なるものは不可 |
| `requester` | string | 必須 | 依頼者名。前後の空白を除いて 1〜100 文字 |
| `title` | string | 必須 | 予定名。前後の空白を除いて 1〜100 文字 |
| `private_event` | boolean | | 既定 false。true で候補の全件を `visibility: private` で作成する。決定後も維持される |

参加者・招待メール・ビデオ会議 URL・Meet は仮押さえ時には指定できません（決定時に指定します）。各候補の枠は作成時にロック内で再検証します（`POST /api/v1/bookings` と同じ条件）。

作成される予定は次の内容です。

- 件名: `[仮ブロック] <title> - <requester> (from 調整ツール)`
- 説明: 依頼者名と、決定期限（仮押さえから 7 日）の案内

成功（201）:

```json
{
  "id": "~a1b2c3d4",
  "status": "held",
  "expires_at": "2026-08-11T09:00:00+09:00",
  "slots": [
    {"starts_at": "2026-08-05T10:00:00+09:00", "ends_at": "2026-08-05T10:30:00+09:00"},
    {"starts_at": "2026-08-06T14:00:00+09:00", "ends_at": "2026-08-06T14:30:00+09:00"}
  ]
}
```

| フィールド | 説明 |
|---|---|
| `expires_at` | 仮押さえの期限（仮押さえ実行から 7 日）。チケットの `ttl_hours` ではない |
| `slots` | 確保した候補（開始時刻順）。決定・個別削除で使う `slot_starts_at` はここで返る `starts_at` をそのまま渡す |

エラー:

| code | HTTP | 条件 |
|---|---|---|
| `invalid_params` | 400 | `slots` の欠落・非配列・0 件・6 件以上・要素の形式不正・日時形式不正・時間帯の重複、`requester` / `title` / `private_event` の不正 |
| `insufficient_scope` | 403 | `read` キー |
| `slot_taken` | 409 | いずれかの候補が確保できない（再検証で不可） |
| `upstream_error` | 502 | `[仮ブロック]` の作成が失敗した（途中まで作成した予定は削除して巻き戻す） |
| `provider_not_connected` | 503 | Google カレンダーが未連携 |
| `calendar_operation_unconfirmed` | 503 | 仮押さえの作成結果または失敗時の後処理を確認できない。元の Google カレンダーで予定を確認する |
| `rate_limited` | 429 | レート制限超過 |

失敗を確認できた場合は内部チケットを無効化します。作成に成功した場合は監査ログに `hold_created` を記録し、Slack へ通知します。

### POST /api/v1/holds/:id/confirm

必要な権限: `write`。仮押さえから 1 件を決定します（`held` → `used`）。選んだ予定は件名の `[仮ブロック] ` を外して確定形へ更新し、他の候補は削除します。

| 名前 | 型 | 必須 | 制約・既定値 |
|---|---|---|---|
| `:id` | string（パス） | 必須 | 短縮 ID |
| `slot_starts_at` | string | 必須 | 決定する候補の開始時刻。応答の `slots[].starts_at` と完全一致する文字列を渡す（文字列一致で照合するため表記を変えてはいけない） |
| `attendees` | `array<string>` | | `POST /api/v1/bookings` と同じ（最大 50 件・主催者を自動追加） |
| `video_url` | string | | 同じ（`request_meet` と排他） |
| `request_meet` | boolean | | 既定 false |
| `send_invites` | boolean | | 既定 false |

`private_event` はここでは指定できません（仮押さえの作成時に指定した設定が維持されます）。決定時は仮押さえの予定が既に枠を専有しています。選んだ候補の `[仮ブロック]` が同じ日時に残っていることと、秘書による変更・取消の結果確認のために保護している時間帯と重ならないことを確かめてから決定します。

成功（200）:

```json
{
  "id": "~a1b2c3d4",
  "status": "used",
  "slot": {"starts_at": "2026-08-05T10:00:00+09:00", "ends_at": "2026-08-05T10:30:00+09:00"},
  "meet_link": null,
  "patch_failed": false,
  "failed_deletes": 0
}
```

| フィールド | 説明 |
|---|---|
| `slot` | 決定した時間帯 |
| `meet_link` | `request_meet` 指定時に発行された URL（それ以外は null）。永続化しないためこの応答でしか取得できない |
| `patch_failed` | 決定した予定の更新（件名の `[仮ブロック]` 除去・参加者追加など）に失敗したか。true でも決定自体は成立しており、件名が `[仮ブロック]` のまま残る |
| `failed_deletes` | 削除できなかった他候補の件数。残った予定は件名の prefix で手動掃除できる |

エラー:

| code | HTTP | 条件 |
|---|---|---|
| `not_found` | 404 | 短縮 ID が不明、または `slot_starts_at` がチケットの保存候補に無い |
| `invalid_state` | 409 | 対象が `held` でない（未使用・決定済み・取りやめ済み・期限切れ）。決定の直前に他経路で状態が変わった場合も含む |
| `calendar_connection_mismatch` | 409 | 仮押さえを作成した Google 連携先を確認できない。元の Google カレンダーで予定を確認する |
| `slot_taken` | 409 | 選んだ候補の `[仮ブロック]` が見つからない、時間帯が変わっている、または保護中の時間帯と重なる。チケットは `held` のまま |
| `upstream_error` | 502 | 選んだ候補の予定または保護中の時間帯を確認できない。チケットは `held` のまま |
| `invalid_params` | 400 | ボディの形式、`slot_starts_at` の欠落・型不正、任意項目の不正 |
| `provider_not_connected` | 503 | Google カレンダーが未連携 |
| `calendar_operation_unconfirmed` | 503 | 仮押さえの作成・決定の結果を確認できない。元の Google カレンダーで予定を確認する |
| `insufficient_scope` | 403 | `read` キー |

部分失敗（件名更新・他候補の削除）は 502 ではなく 200 + フラグで伝えます。監査ログに `hold_confirmed`、Slack へ通知します。

### POST /api/v1/holds/:id/slots/delete

必要な権限: `write`。仮押さえから候補を 1 件だけ取り下げ、対応する `[仮ブロック]` の予定を削除します。最後の 1 件を取り下げるとチケットは `cancelled` で終了します。

| 名前 | 型 | 必須 | 制約・既定値 |
|---|---|---|---|
| `:id` | string（パス） | 必須 | 短縮 ID |
| `slot_starts_at` | string | 必須 | 取り下げる候補の開始時刻（応答の `starts_at` と完全一致する文字列） |

成功（200）:

```json
{
  "id": "~a1b2c3d4",
  "status": "held",
  "slots": [{"starts_at": "2026-08-06T14:00:00+09:00", "ends_at": "2026-08-06T14:30:00+09:00"}],
  "failed_deletes": 0
}
```

| フィールド | 説明 |
|---|---|
| `status` | 候補が残っていれば `held`、最後の 1 件を取り下げたら `cancelled` |
| `slots` | 残っている候補（開始時刻順）。終了した場合は空配列 |
| `failed_deletes` | 削除できなかった予定の件数。候補からは外れるが、カレンダーには `[仮ブロック]` のまま残る |

エラー:

| code | HTTP | 条件 |
|---|---|---|
| `not_found` | 404 | 短縮 ID が不明、または `slot_starts_at` が保存候補に無い |
| `invalid_state` | 409 | 対象が `held` でない |
| `invalid_params` | 400 | ボディの形式、`slot_starts_at` の欠落・型不正 |
| `provider_not_connected` | 503 | Google カレンダーが未連携 |
| `insufficient_scope` | 403 | `read` キー |

監査ログに `hold_deleted` を記録します。調整途中の操作のため Slack 通知はしません（依頼者の画面からの個別削除と同じ扱い）。

### POST /api/v1/holds/:id/cancel

必要な権限: `write`。仮押さえをすべて取りやめてチケットを終了します（`held` → `cancelled`）。`[仮ブロック]` の予定も全件削除します。

| 名前 | 型 | 必須 | 制約・既定値 |
|---|---|---|---|
| `:id` | string（パス） | 必須 | 短縮 ID |

リクエストボディは不要です（送っても読みません）。

成功（200）:

```json
{"id": "~a1b2c3d4", "status": "cancelled", "failed_deletes": 0}
```

`failed_deletes` は削除できなかった `[仮ブロック]` の件数です（取りやめ自体は成立します）。

エラー:

| code | HTTP | 条件 |
|---|---|---|
| `not_found` | 404 | 短縮 ID が不明 |
| `invalid_state` | 409 | 対象が `held` でない（二重の取りやめを含む） |
| `provider_not_connected` | 503 | Google カレンダーが未連携 |
| `insufficient_scope` | 403 | `read` キー |

監査ログに `hold_cancelled`、Slack へ通知します。

## 冪等性（Idempotency-Key）

`POST /api/v1/bookings` は任意ヘッダ `Idempotency-Key` に対応します。タイムアウト後の再送で予定が二重に登録されるのを防ぐための仕組みです。

```
Idempotency-Key: yamada-20260805-1000
```

### 意味論

- スコープ: キーは API キーのシステム名（ラベル）ごとに分かれます。別システムが偶然同じキー文字列を使っても、他システムの予約のリプレイ応答を受け取ることはありません。
- 長さと文字: ASCII の英数字・記号（空白を含む印字可能文字）で 128 文字以内です。超過や、日本語などそれ以外の文字を含むキーは 400 です。前後の空白は除かれ、空文字は未指定と同じ扱いです。
- リプレイの対象: 同じキーで登録され、状態が `used` のチケットだけです。見つかった場合は新規登録せず、保存内容から 200（201 ではない）で応答します。このとき監査ログ・Slack 通知は行いません。
- リプレイ応答の `meet_link` は常に null です。会議 URL はチケットに永続化しないため、初回の応答でしか取得できません。
- 内容の一致は検証しません。同じキーで違う `slot` や `title` を送っても、最初に登録した内容がそのまま返ります。キーは 1 回の登録操作に 1 つ割り当ててください。
- 失敗したキーは再利用できます。登録が 502 で終わった内部チケットは無効化されるためリプレイ対象にならず、同じキーでの再試行がそのまま新規登録として通ります。
- 取消済みの予約とのキー再利用は不可です。Google は削除した予定の ID を再利用できないため、取り消した予約と同じキーで登録すると 409 `idempotency_conflict` になります（予定が無いのに成功を返さないための設計）。取消後に同じ枠を登録し直す場合は新しいキーを指定してください。
- 同じキーを同時に送った場合も、先に登録が確定すれば残りは保存された結果を返します。結果未確認の予約がある場合の再送は 503 `calendar_operation_unconfirmed` です。

### 応答を受け取れなかった場合

ネットワークのタイムアウトなどで応答を受け取れなくても、Google 側では予定が作成されていることがあります。この場合サーバは失敗と決める前に予定の存在を 1 回だけ確認し、次の両方を満たすときだけ登録成功（201）として扱います。

- 予定が生きている（削除されていない）
- 時間帯がリクエストの `slot` と一致する

条件を満たさない・確認自体が失敗した場合は 502 を返します。その後同じキーで再試行すると、前回の試行で予定が作られていれば、その時間帯が埋まっているため 409 `slot_taken` になります（作られていなければ通常どおり登録されます）。

### キーを指定しない場合

毎回新規の予約として登録します（リトライ保護なし）。この場合の Google イベント ID はチケットのトークン由来で、同じチケットの再試行でしか衝突せず、Google の 409 は既存の予定が生きていて時間帯が `slot` と一致する場合だけ「前回の試行で作成済み」＝成功として扱われます。

## エラーリファレンス

| code | HTTP | 意味 | 主な発生箇所 |
|---|---|---|---|
| `invalid_params` | 400 | 入力検証エラー（`message` に具体的な理由） | 全エンドポイントのパラメータ・ボディ検証 |
| `invalid_date` | 400 | `date` の形式が不正 | `GET /api/v1/calendars/google/events` のみ |
| `unauthorized` | 401 | `Authorization: Bearer` が無い・一致するキーが無い | 全エンドポイント（監査ログ `api_auth_failed`） |
| `forbidden` | 403 | 接続元が loopback でない | 全エンドポイント |
| `insufficient_scope` | 403 | キーにその操作を許可していない | 参照キーでの POST など（監査ログ `api_scope_denied`） |
| `not_found` | 404 | API キーが未発行、短縮 ID・依頼 ID が不明、会話 ID や返信元に該当する案件が無い、`slot_starts_at` が保存候補に無い、未定義のパス・メソッド | 全エンドポイント |
| `ambiguous_id` | 409 | 同じ短縮 ID に複数のチケットが一致し、対象を特定できない | パスでチケットの短縮 ID を受け取る操作 |
| `slot_taken` | 409 | 空き再検証で枠が使えない、または決定する候補の `[仮ブロック]` が削除・移動されている | `POST /api/v1/bookings`、`POST /api/v1/holds`、`POST /api/v1/holds/:id/confirm` |
| `invalid_state` | 409 | チケットの状態が操作と合わない | `revoke`、`bookings/:id/cancel`、`holds/:id/*` |
| `calendar_connection_mismatch` | 409 | 仮押さえを作成した Google 連携先を確認できない | `POST /api/v1/holds/:id/confirm` |
| `idempotency_conflict` | 409 | 過去の予約で使った `Idempotency-Key` | `POST /api/v1/bookings` |
| `conversation_conflict` | 409 | 会話の状態・バージョン・操作 ID または返信元が記録と一致しない | 日程調整の会話の開始・進行 |
| `booking_not_delegated` | 409 | 現在の委任設定で自動確定または指定の所要時間が許可されていない | 会話からの予約 |
| `invalid_offer` | 409 | 提示した候補・日時・検索時の Google 連携を確認できないなど、操作の前提を満たさない | 日程調整の会話の進行 |
| `booking_change_conflict` | 409 | 確定後の変更・取消の現在の状態や、確定投稿・依頼の根拠が要求と一致しない | `POST /api/v1/scheduling/conversations/:id/booking-change` |
| `rate_limited` | 429 | レート制限超過（60 回/分、書き込みの POST は追加で 10 回/分） | 全エンドポイント |
| `upstream_error` | 502 | Google API 呼び出しに失敗した、または空きの確認に必要な記録を読み取れない（詳細は応答に出さない） | events / availability / scheduling/availability / bookings / holds |
| `provider_not_connected` | 503 | Google カレンダーが未連携、またはトークン更新に失敗している | events / availability / scheduling/availability / bookings / holds など連携を必要とする操作 |
| `ticket_lookup_unavailable` | 503 | 短縮 ID の判定に必要な記録を読み取れない | パスでチケットの短縮 ID を受け取る操作 |
| `calendar_read_unavailable` | 503 | Google 連携の情報を読み取れない、または操作の直前に連携が変わった | 予約・仮押さえの作成、予約の取消 |
| `cancellation_unconfirmed` | 503 | 取消状態を保存できたか確認できない | `POST /api/v1/bookings/:id/cancel` |
| `calendar_operation_unconfirmed` | 503 | カレンダー操作の結果を確認できない | 予約の作成・再送・取消、仮押さえの作成・決定・候補削除・取りやめ |
| `conversation_unavailable` | 503 | 会話の保存・読み取り、または予約状況の確認に失敗した | 日程調整の会話の開始・照会・進行 |
| `booking_change_unavailable` | 503 | 確定後の変更・取消の保存状態を確認できない | `POST /api/v1/scheduling/conversations/:id/booking-change` |

想定外のサーバエラー（500）だけは JSON エンベロープではなくプレーンテキストを返します。

## 制約・運用上の注意

- 通常の API で短縮 ID を使って参照・取消できるのは直近 30 日に発行されたチケットです。日程調整専用 API の結果照会には [依頼 ID の有効期間](#get-apiv1schedulingrequestsid)が適用されます。
- 削除できるのは SUKESAN 経由で作成した予定だけです。イベント ID はクライアントから受け取らず、チケットに保存した値のみを使うため、任意の予定を API から消すことはできません。
- `write` キーは管理者相当の権限を持ちます。依頼者がブラウザで作った仮押さえも、holder（仮押さえを行ったブラウザ）の照合なしに API から決定・削除できます。API はセッションを持たないためこの照合ができない、という前提での設計です。
- 部分失敗は成功応答のフィールドで伝えます。カレンダー操作が一部失敗しても、チケットの遷移（決定・取消・取りやめ）は成立させたうえで次のフィールドで通知します。
  - `patch_failed`: 決定した予定の更新に失敗（件名が `[仮ブロック]` のまま残る）
  - `failed_deletes`: 削除できなかった `[仮ブロック]` の件数
  - `event_deleted`: 取消した予約の予定を削除できたか
  - いずれの場合も残った予定は管理者が手動で削除します。`[仮ブロック]` の prefix で探せます。
- 書き込み操作は監査ログに 1 行 JSON で記録します（`ticket_create` / `ticket_revoke` / `booking_created` / `booking_failed` / `booking_cancelled` / `hold_created` / `hold_confirmed` / `hold_deleted` / `hold_cancelled`）。対象はチケットの短縮 ID とキーのシステム名（`via=api:<システム名>`）で、依頼者名・予定名などは記録しません。
- 日程調整専用 API は、予約試行の結果と、結果照会で初めて確定した結果を `scheduling_booking` として記録します。短縮 ID、キーのシステム名、結果の `status` が記録されます。
- 会話の開始と実際に反映した進行操作は、監査ログの `scheduling_conversation` に会話 ID・キーのシステム名・操作名・状態を記録します。管理画面での承認は同じログに会話 ID と `action=approve` を記録します。
- Slack で確定した予約の変更・取消は、ワーカーの操作で手配の状態が変わったときに、監査ログの `scheduling_booking_change` に会話 ID・キーのシステム名・操作名・状態を記録します。管理画面での承認と結果の記録は、同じイベントに会話 ID と操作名を記録します。
- `SLACK_WEBHOOK_URL` を設定している場合、予約の登録・予約の取消・仮押さえの作成・決定・全取りやめを管理者の Slack へ通知します（文面に「API 経由: `<システム名>`」が付きます）。チケットの発行・無効化と候補の個別削除、冪等キーによるリプレイ応答は通知しません。通知はベストエフォートで、失敗しても操作自体は成功します。
- 反映先は Google の `primary` カレンダーです。時刻はすべて `APP_TIMEZONE`（既定 `Asia/Tokyo`）で解釈します。
- 同一枠の二重予約防止は単一インスタンス運用を前提にしたロックで実現しています。レート制限のカウンタもプロセス内メモリです。
