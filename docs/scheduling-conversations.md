# 相手との会話で日程を決める

日程調整を始めた連携クライアントは、提示した候補、どのメッセージに相手が返事をしたか、予約の結果を SUKESAN に保存できます。相手は普段の窓口に返信します。窓口の送受信と返事の読解は連携クライアント、候補の照合・空きの再確認・Google カレンダーへの登録は SUKESAN が担当します。

## 接続

MCP を使う場合は、通常の設定に加えて、MCP プロセスの環境変数に `SUKESAN_MCP_CONVERSATIONS=1` を設定し、クライアントを再接続します。HTTP API を直接使う場合も、同じマシンから日程調整専用キーで認証します。[ローカル MCP の設定](mcp-setup.md) / [API の認証と権限](api.md#認証と権限)

メールやチャットを受信したときに調整を再開するには、窓口側で着信を受けて連携クライアントを起動します。既存の所有者向け Slack 通知は送信専用です。Slack で相手と直接やり取りする場合は、Bot を設定して専用ワーカーを起動します。[Slack の設定と使い方](slack-scheduling.md)

| MCP ツール | 専用 API（`/api/v1/scheduling` 配下） | 使い方 |
| --- | --- | --- |
| `start_scheduling_conversation` | `POST /conversations` | `operation_id`、送信用の `account`、相手の `peer`、`requester_name`、`title`、`duration_minutes` を指定する。 |
| `get_scheduling_conversation` | `GET /conversations/:id` または `POST /conversations/resolve` | 案件の `id` で進行状況を取得する。返信から探す場合は `account, peer, thread_id, in_reply_to` を指定する。同じ専用キーで送信を記録し、現在その提示への返信を待っている案件が対象。 |
| `advance_scheduling_conversation` | `POST /conversations/:id/actions` | MCP では `id` と `operation` を渡す。HTTP では `operation` の中身を JSON ボディで送る。 |

確定後の返信を受け付けるワーカーは、`GET /conversations/:id?booking_change_intake=1` で元の予約を照合できます。追加される `booking_change_intake.status` は、受付可能なら `eligible`、期限を過ぎたら `expired`、元の予約を照合できない場合は `unavailable` です。元の予約と現在のGoogle連携が異なる場合も依頼を受け付け、手配はせず所有者に相談します（`calendar_changed`）。`eligible` のときは受付期限の `expires_at` も返ります。この照合には保存済みの記録を使います。同じ応答の `booking_change` から現在の手配と宛先別の配信状況を取得できます。所有者が元の予定を手動で確認した変更では `actual_slot` に確定した実日時が入ります。その後、結果を相手に伝える前に同じ予定の再移動を検出すると、`observed_slot` に再取得した日時が入ります。

Slackワーカーは同じ専用キーで `POST /conversations/:id/booking-change` を呼びます。操作は `observe`（本人の依頼と投稿の版を記録）、`offer_sent`・`select`（提示と選択を関連付ける）、`execute`・`reconcile`（予定を手配・照合）、`begin_result`・`result_sent`・`hold_result`（相手への連絡を記録）です。予定IDと日時は元の予約と保存した候補から決まります。管理者は管理画面から、委任期間外の個別承認と、元カレンダーで確認した結果の記録を行えます。[確定後の手配と通知](slack-scheduling.md#確定後の依頼を確認する)

会話の開始は所有者が相手と目的を指定して手配を任せた時点で行います。送信と着信の記録には窓口が確認したアカウント・相手・スレッド・メッセージの識別子を使います。同名の相手や転送文に書かれた宛先は、これらの識別子の代わりには使えません。

所要時間は15〜1440分の15分単位です。`operation_id` は1〜128文字、送受信の識別子は1〜512文字です。どちらも空白を含まない印字可能な ASCII 文字を使います。開始要求の結果が届かなければ、同じ専用キー・同じ操作 ID・同じ内容で再送すると、元の案件を取得できます。

開始時に `start_date` と `end_date` を一緒に渡すと、所有者が自動確定を許す期間を指定できます。SUKESAN は依頼を受け付けたときの `APP_TIMEZONE` で開始日の午前0時から終了日の翌日の午前0時までを記録します。その後にタイムゾーン設定を変更しても、その案件には受付時の期間が適用されます。両方を省略した会話にはこの期間制限はありません。最初に候補を準備した際の Google 連携先は、その会話が終わるまで固定されます。

## 候補を送り、返事を受け取る

開始・照会・進行の応答には会話の `id`、`status`、`version` が含まれます。進行操作には毎回 `action`、その操作に固有の `operation_id`、直前に得た会話の `version` を `expected_version` として渡します。今回の進行操作で状態を更新した場合は `applied: true` が返ります。

1. `search_availability` または日程調整専用の空き検索 API で空きを検索します。相手が希望する時間帯が分かっていれば `windows` を指定します。`prepare_offer` に `request_id` と提示したい順の `selected_starts`（1〜3枠）を渡します。
2. `begin_send` の応答が `applied: true` かつ `offer_sending` の場合、返された `offer.slots` の日時をその順番で相手に送ります。連携クライアントが送信に成功したことを確認したら `record_sent` に `account, peer, thread_id, message_id, send_operation_id` を渡します。`send_operation_id` は送信を開始した操作の ID です。
3. 返信が届いたら、窓口から取得した `account, peer, thread_id, in_reply_to` で元の提示を照会します。`receive_reply` には同じ4項目と、届いた返信自身の `message_id` を渡します。相手が「2つ目で」と選んだら `selected_position: 2`、「木曜午後ならどこでも取ってください」と任せたら、その時間帯を `windows` に指定します。
4. 「木曜午後は空いていますか？」なら `reply_kind: "inquiry"` に希望時間帯を添え、改めて候補を出します。どの枠か判別できないときは `clarification` として聞き返し、辞退なら `declined` で案件を閉じます。選ばれた枠が埋まっていれば、`needs_offer` から直近の希望時間帯（`search_windows`）で再提案します。
5. 予約が `confirmed` になったら、確定連絡にも `begin_send` を使います。`applied: true` かつ `confirmation_sending` の場合に、予約結果の日時を同じ窓口に送り、送信結果を `record_sent` で記録します。`completed` は先方への確定連絡を記録した状態です。所有者はカレンダーと会話の照会で結果を確認できます。既存の管理者向け Slack 通知も設定に従って届きます。

## 指定期間外の予約

相手が期間外の候補を選んだ場合や、任された時間帯のうち指定期間内に空きがなく期間外に予約できる枠がある場合は、`owner_approval_pending` になります。`approval.starts_at` と `approval.ends_at` が、所有者に確認する1枠です。所有者は SUKESAN の `/admin/scheduling/conversations/案件ID/approval` を開き、管理者としてログインして承認します。

承認時にも、自動確定とその所要時間が現在の委任設定で許可されていることを確認します。承認後は同じ案件が `booking_pending` に進みます。連携クライアントは相手の追伸を確認してから予約を再開します。承認時の再検索で対象枠が既に埋まっていれば `needs_offer` に戻ります。

## 再送と期限

会話 ID は検索のたびに発行される予約用の依頼 ID と独立しています。予約の途中で停止した場合は、まず `lookup_booking` で元の依頼を照会します。`unknown` なら確定連絡を保留し、同じ ID で再照会します。同じ結果を読むだけの照会はバージョンも操作履歴も増やしません。`no_record` で相手の追伸がなければ `resume_booking` を使います。依頼の期限（24時間）後も、未試行の元記録を確認できれば、同意した枠や時間帯に絞って検索し直します。

再提案や未試行の予約の前に追伸を受け取ったときは、`supersede_reply` に、実際に送った候補の `in_reply_to` と、`receive_reply` と同じ形式で追伸の識別子を渡します。受け付ける `reply_kind` は `inquiry`、`clarification`、`declined` です。`offer_sending` では窓口の保存記録で再提案が未投稿と確認できたときだけ、元の `send_operation_id` を添えて使います。予約を試した可能性がある間は先に元の結果を照会します。

元の投稿を読み直して保存済みの同意と日時が一致しなかった場合は、同じ投稿の `message_id` と `in_reply_to` を使い、新しい操作 ID で `supersede_reply` の `clarification` を送れます。所有者の承認待ち、または未試行と確認できた予約が対象です。取り下げた同意に由来する時間帯は再提案の検索条件から外れます。それ以前に確認して記録した希望時間帯があれば、その条件に戻ります。`awaiting_reply` に戻ったことを確かめ、相手に現在の候補番号か希望時間帯を改めて尋ねてください。

同じ受信や操作の再配信では、元の識別子を維持します。送信開始を再試行した結果が `applied: false` の場合、先に窓口の送信履歴を照合します。送信が未確認なら保留し、送信済みと確認できた場合だけ証跡を記録します。競合（409）の場合は最新の会話を取得します。保存や結果照会ができなかった場合（503）も、成功を伝える前に同じ会話を照会します。

窓口で未送信と確認できた場合は、`check_send` に元の `send_operation_id` を指定します。元の送信中状態と操作 ID が一致し、現在も提示・確定連絡が有効な場合に限り投稿できます。期限を過ぎた候補は `needs_offer` から検索し直し、取り消された予約の確定連絡は終了します。

自動確定または指定の所要時間が許可されていない場合、会話の予約操作は HTTP 409 と `booking_not_delegated` を返します。候補の提示を続けることはできます。元の予約依頼の記録が見つからず試行の有無を判断できない場合、`lookup_booking` は `booking.status: "conflict"`、`booking.reason: "request_unverifiable"` を返します。所有者が元のカレンダーで登録状況を確認してください。

案件の手配を中止するには `stop` を使います。開始直後、候補の準備・再提案・返信待ち、所有者の承認待ちの案件を終了できます。送信中・予約処理中は先に元の操作の結果を照合してください。Slack の案件を停止したときは、ワーカーがすでに最終確認を終えたフォローが1通届く可能性を所有者に伝えてください。

## 会話記録の保存先

会話の保存先は file では既定でチケット保存先と同じ親ディレクトリの `scheduling_conversations/`（`SCHEDULING_CONVERSATIONS_DIR` で変更可）、Firestore では `scheduling_conversations` コレクションです。会話は暗号化して保存します。会話の自動削除はなく、専用キーを失効させるとそのキーによる照会は終了します。
