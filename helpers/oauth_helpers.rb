# frozen_string_literal: true

# OAuth 認可フローと、保存済みトークンへのアクセスまわりのヘルパ。
module OAuthHelpers
  # 本番では APP_BASE_URL を固定値として使い、Host ヘッダ汚染の影響を排除する。
  # 未設定（主に開発）の場合はリクエストから組み立てる。
  def base_url
    ENV.fetch("APP_BASE_URL") { "#{request.scheme}://#{request.host_with_port}" }
  end

  def google_redirect_uri
    "#{base_url}/auth/google/callback"
  end

  def microsoft_redirect_uri
    "#{base_url}/auth/microsoft/callback"
  end

  # 認可リクエストに付与する state と PKCE を生成し、セッションに退避する。
  # 返り値は authorize_url にそのまま渡すパラメータ。
  def begin_oauth!
    state = SecureRandom.urlsafe_base64(32)
    verifier = SecureRandom.urlsafe_base64(64)
    session[:oauth_state] = state
    session[:oauth_verifier] = verifier
    challenge = Base64.urlsafe_encode64(Digest::SHA256.digest(verifier), padding: false)
    { state: state, code_challenge: challenge, code_challenge_method: "S256" }
  end

  # コールバックの state を検証し（CSRF 対策）、PKCE の code_verifier を返す。
  # 不正・欠落時は中断する。state/verifier は一度きりで破棄する。
  def oauth_verifier!
    expected = session.delete(:oauth_state)
    verifier = session.delete(:oauth_verifier)
    valid = expected && params[:state] && Rack::Utils.secure_compare(expected, params[:state].to_s)
    halt 400, "認可リクエストが無効です。お手数ですが最初からやり直してください。" unless valid

    verifier
  end

  # Google 側でもトークンを失効させる（解除時）。失敗してもローカル削除は続行する。
  # タイムアウトは他の外部 API 呼び出し（OAuthClients）と同じ上限に揃え、Google 無応答時に
  # 解除の管理操作が長時間ブロックしないようにする（Net::HTTP の既定は 60 秒）。
  def revoke_google_token
    hash = TokenStore.load
    token = hash && (hash["refresh_token"] || hash["access_token"])
    return if token.to_s.empty?

    uri = URI("https://oauth2.googleapis.com/revoke")
    request = Net::HTTP::Post.new(uri)
    request.set_form_data("token" => token)
    Net::HTTP.start(uri.host, uri.port, use_ssl: true,
                                        open_timeout: OAuthClients::OPEN_TIMEOUT,
                                        read_timeout: OAuthClients::READ_TIMEOUT) { |http| http.request(request) }
  rescue StandardError
    nil
  end

  # Google トークンは全利用者で共有するためファイルに保存する（公開ページ用）。
  def google_connected?
    !TokenStore.load.nil?
  end

  def google_token
    load_oauth_token(:google, OAuthClients.google)
  end

  # 予約・連携の変更は BOOKING_LOCK → Google のトークンロックの順に取得する。
  def change_google_connection(&)
    BOOKING_LOCK.synchronize { TokenStore.with_lock(:google, &) }
  end

  # 日程調整の受付開始前から保存されている連携にも、一度だけ識別子を割り当てる。
  # 再連携で識別子が変わるため、同じメールアドレスでも旧依頼から新しい連携先には送れない。
  def scheduling_google_connection
    saved_google_connection&.values_at("scheduling_connection_id", "admin_email")
  rescue StandardError => e
    warn "[oauth] 日程調整の Google 連携情報を読み込めません: #{e.class}"
    [:unavailable, nil]
  end

  # access、連携 ID、主催者メールは同じ保存内容から取る。refresh 待ちの間に再連携したら取り直しを促す。
  def booking_google_connection
    saved = saved_google_connection
    return [nil, nil] unless saved

    connection_id = saved.fetch("scheduling_connection_id")
    reload = lambda do |provider|
      current = TokenStore.load!(provider)
      current if current && current["scheduling_connection_id"] == connection_id
    end
    access = access_from_saved_token(:google, OAuthClients.google, saved, reload: reload)
    [access, connection_id, saved["admin_email"]]
  rescue StandardError => e
    warn "[oauth] 予約の Google 連携情報を読み込めません: #{e.class}"
    [nil, nil]
  end

  # Google 連携の変更と同じ予約ロックを取った後、実際に使う接続を再確認する。
  def booking_google_connection_current?(connection_id)
    !connection_id.to_s.empty? && TokenStore.load!(:google)&.fetch("scheduling_connection_id", nil) == connection_id
  rescue StandardError => e
    warn "[oauth] 予約時に Google 連携を確認できません: #{e.class}"
    false
  end

  def saved_google_connection
    TokenStore.with_lock(:google) do
      saved = TokenStore.load!(:google)
      next unless saved
      next saved unless saved["scheduling_connection_id"].to_s.empty?

      updated = saved.merge("scheduling_connection_id" => SecureRandom.uuid)
      TokenStore.save(updated, :google)
      updated
    end
  end

  # userinfo のアカウント ID は再連携時に同じ実カレンダーを判定するために保存する。
  def google_account_attributes(access_token)
    response = access_token.get("https://www.googleapis.com/oauth2/v2/userinfo")
    account = JSON.parse(response.body)
    { "admin_email" => account["email"], "google_account_id" => account["id"] }.compact
  rescue StandardError
    {}
  end

  # Microsoft トークン（Outlook 同期用）も暗号化ファイルに保存し、再起動後も保持する。
  def microsoft_connected?
    !TokenStore.load(:microsoft).nil?
  end

  def microsoft_token
    load_oauth_token(:microsoft, OAuthClients.microsoft)
  end

  # 保存済みトークンを読み、期限切れなら refresh して保存し直す。
  # 期限内ならロックを取らず即返し（ホットパス）、期限切れ時のみ refresh_oauth_token で更新する。
  #
  # refresh 失敗（invalid_grant＝連携取り消し・API 障害・通信エラー等）は 500 にせず nil（未連携扱い）を
  # 返す。一時障害と恒久失効を区別できないため保存トークンは消さない（恒久失効は再連携で復旧する）。
  def load_oauth_token(provider, client)
    access_from_saved_token(provider, client, TokenStore.load(provider))
  end

  def access_from_saved_token(provider, client, hash, reload: TokenStore.method(:load))
    return nil if hash.nil?

    token = OAuth2::AccessToken.from_hash(client, hash)
    return token unless token.expired? && token.refresh_token

    refresh_oauth_token(provider, client, reload: reload)
  rescue OAuth2::Error, Faraday::Error => e
    warn "[oauth] トークン更新失敗 (provider=#{provider}): #{e.class}（未連携として扱います）"
    nil
  end

  # プロバイダ別ロック内で再読込→再判定→refresh→save を行い、並行 refresh や保存競合を防ぐ
  # （ダブルチェックロック）。保存は文字列キーに揃えてマージし、トークン項目だけ更新して
  # 追加キー（admin_email 等）を保つ。
  def refresh_oauth_token(provider, client, reload:)
    TokenStore.with_lock(provider) do
      hash = reload.call(provider)
      next nil if hash.nil?

      token = OAuth2::AccessToken.from_hash(client, hash)
      if token.expired? && token.refresh_token
        token = token.refresh!
        TokenStore.save(hash.merge(token.to_hash.transform_keys(&:to_s)), provider)
      end
      token
    end
  end
end
