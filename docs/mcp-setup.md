# ローカル MCP のセットアップ

SUKESAN と同じマシンで動く MCP クライアントから、Google プライマリカレンダーの空きを検索できます。ツールは空きの照会専用です。会話は MCP クライアントが担当し、SUKESAN からモデル API を呼び出すことはありません。

## SUKESAN を準備する

1. SUKESAN のチェックアウトで `bundle install` を実行します。`ruby -rrbconfig -e 'puts RbConfig.ruby'` で使用中の Ruby 実行ファイルの絶対パスを確認します。
2. SUKESAN を同じマシンで起動し、管理画面で Google カレンダーを連携します。
3. `/settings` の「日程調整専用キー」で「システム名」を入力して「発行」を押します。表示されたキーを「コピー」で控えます。
4. キーをリポジトリ外の所有者だけが読めるファイルに保存します。Bash または Zsh で以下を実行し、コピーしたキーを貼り付けます。

   ```sh
   (
     umask 077
     mkdir -p "$HOME/.config/sukesan"
     printf '日程調整専用キーを貼り付けて Enter: ' >&2
     IFS= read -rs sukesan_mcp_key
     printf '\n' >&2
     set -C
     printf '%s\n' "$sukesan_mcp_key" > "$HOME/.config/sukesan/scheduling-key"
   )
   ```

   既存のファイルがある場合、このコマンドは上書きせずに終了します。保存したファイルに `chmod 600 "$HOME/.config/sukesan/scheduling-key"` を実行してください。

## MCP クライアントに登録する

起動方式は stdio です。MCP クライアントに Ruby 実行ファイル、`bin/sukesan-mcp`、キーファイルの絶対パスを設定します。Ruby とスクリプトを絶対パスで指定すると、どのディレクトリからでも起動できます。

```json
{
  "mcpServers": {
    "sukesan": {
      "command": "/absolute/path/to/ruby",
      "args": ["/absolute/path/to/sukesan/bin/sukesan-mcp"],
      "env": {
        "SUKESAN_MCP_KEY_FILE": "/absolute/path/to/.config/sukesan/scheduling-key"
      }
    }
  }
}
```

Claude Code で登録する場合は、利用するプロジェクトのディレクトリで以下を実行します。[Claude Code の stdio サーバー登録手順](https://code.claude.com/docs/en/mcp#option-3-add-a-local-stdio-server)

```sh
claude mcp add --scope local \
  --env "SUKESAN_MCP_KEY_FILE=$HOME/.config/sukesan/scheduling-key" \
  --transport stdio sukesan -- /absolute/path/to/ruby /absolute/path/to/sukesan/bin/sukesan-mcp
```

SUKESAN API への接続先は既定で `http://127.0.0.1:3000` です。待ち受けポートを変えた場合は `SUKESAN_MCP_API_PORT` を設定します。HTTPS で待ち受ける構成では `SUKESAN_MCP_API_SCHEME=https` と接続先のポートを設定します。証明書には IP アドレス `127.0.0.1` が必要です。Ruby の OpenSSL が信頼する CA の証明書を使うか、信頼する CA 証明書を `SSL_CERT_FILE` で指定します。HTTP が HTTPS への転送を返す構成では、HTTPS の接続先を直接設定します。

Web 画面をリバースプロキシで公開する構成では、公開側の転送対象から `/api/` 配下を除外し、MCP にはローカル専用の待ち受けポートを指定します。公開側で `/api/v1/scheduling/availability` がプロキシで拒否され、SUKESAN のアクセスログに届かないことを確認してください。ローカル側の動作は次の手順で確認できます。

## 確認する

MCP クライアントのツール一覧で `search_availability` を確認します。入力は開始日と終了日（両端を含む `YYYY-MM-DD`）、所要時間（15 分の正の倍数）です。たとえば、依頼文は「12月1日から4日まで、30分の空き時間を教えてください」です。

結果には各候補の開始と終了、所要時間と優先順が含まれます。検索上限で調べていない日が残った場合は、その日付範囲が返ります。候補が空の場合は調べた期間に空きがなかったことを示します。照会 ID はこの検索を識別するために発行されます。

照会に失敗すると、ツールが理由と対処を返します。専用キーの案内が出たら管理画面の発行状況とキーファイルを確認します。利用回数の上限や Google からの予定取得失敗は時間をおいて再試行します。Google 連携を確認するよう表示された場合は、再試行後も続くときに管理画面の連携状態を確認してください。

SUKESAN API の応答の読み取り待ちは、既定で 30 秒です。タイムアウトした場合、空き状況は未確認です。混雑時や広い期間の検索で繰り返す場合は、MCP クライアントの環境変数 `SUKESAN_MCP_READ_TIMEOUT` に待機秒数（1〜3600 の整数）を設定して再接続してください。

テスト用の API と stdio で接続を確認するには、SUKESAN のチェックアウトで以下を実行します。このテストは一時ポートを使い、Google カレンダーとの連携は不要です。

```sh
RUBYOPT='-r./spec/support/protected_file_guard' bundle exec rspec spec/scheduling_mcp_spec.rb
```

## キーを失効・更新する

`/settings` の「日程調整専用キー」で該当キーの「削除」を押すと失効します。更新する場合は、新しく発行したキーで所有者だけが読めるファイルを作り、そのパスを MCP クライアントに設定して再接続します。
