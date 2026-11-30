# encoding: utf-8
# frozen_string_literal: true

# Workato Developer API Gateway (Skill) — Skill の Start workflow trigger が提供する
# context.user_email を、各アクションの caller_email として API Gateway に渡す並行版。
# 既存の Workato Developer API Gateway (User) は変更しない。
# caller_email はレシピの入力項目には公開せず、Skill の認証済みコンテキストからだけマッピングする。
# API Gateway 側は `skill-*` の追加エンドポイントでこの値を受け、既存の Authorize / executor
# 部品を使って権限判定する。サービス接続の API token は接続設定で入力し、ファイルには保存しない。
# 環境ごとの API リクエスト先 base URL（末尾スラッシュ必須。skill-* パスを相対で連結する）
api_base_uri = lambda do |connection|
  {
    'dev'  => 'https://apim.trial.workato.com/ryotarok0/workato-gateway/',
    'prod' => 'https://apim.trial.workato.com/ryotarok0/workato-gateway/'
  }[connection['environment'].presence || 'dev']
end
{
  title: 'Workato Developer API Gateway (Skill)',

  connection: {
    fields: [
      {
        name: 'api_token',
        label: 'API Gateway サービス トークン',
        type: 'string',
        control_type: 'password',
        optional: false,
        hint: 'Skill から追加 API エンドポイントを呼ぶためのサービス認証情報。値はローカル JSON に保存しない。'
      },      {
        name: 'environment',
        label: '環境',
        control_type: 'select',
        pick_list: [
          ['Development', 'dev'],
          ['Production', 'prod']
        ],
        default: 'dev',
        optional: false,
        hint: 'リクエスト先環境を選択します。dev / prod で base_uri が切り替わります。'
      }
    ],

    authorization: {
      type: 'custom_auth',

      apply: lambda do |connection, _auth_type|
        headers(Authorization: "Bearer #{connection['api_token']}")
      end
    },
    base_uri: lambda do |connection|
      api_base_uri.call(connection)
    end
  },

  # 接続テストは、接続設定にサービス・トークンがあることだけを確認する。
  # Skill の caller_email は各アクション実行時に context.user_email から渡す。
  test: lambda do |connection|
    error('API Gateway サービス トークンを入力してください。') if connection['api_token'].to_s.strip.empty?
    true
  end,
  methods: {
    # 非 2xx の固定エラー文。ステータスコードだけを含み、応答の本文・ヘッダー・トークンは含めない。
    api_error_message: lambda do |code|
      if code.to_i == 401
        'Workato Ops API: 認可が必要か、認可の有効期限が切れています（HTTP 401）。接続を再認可してください。'
      else
        "Workato Ops API: リクエストが失敗しました（HTTP #{code.to_i}）。"
      end
    end,

    # 共通のリクエスト用メソッド。base_uri（環境で切替）に対して、相対パスで実行する。
    #   http_method: 'get' / 'post' / 'put' / 'patch' / 'delete'
    #   path:        base_uri からの相対パス（例: 'deploy/status'）。先頭の '/' は除く
    #   query:       クエリ文字列用の Hash（無ければ nil）
    #   body:        JSON 本文用の Hash（無ければ nil。GET は不可）
    # 応答の本文はそのまま返す（allowed / reason などの解釈はツール側）。
    # 非 2xx は固定エラー文で error にする（本文・ヘッダー・トークンを含めない）。
    # 自動で再送しない（このメソッドは 1 回だけリクエストを送る。トークン更新後の 1 回の再送は
    # `refresh_on: [401]` による、SDK／プラットフォームの動作）。
    call_api: lambda do |http_method, path, query, body, caller_email|
      # Bearer を載せるので、base_uri 以外のホストへ飛ばない・上位へ抜けないパスだけを許可する。
      # 先頭の '/' を外すのは、'/' 始まりだと base_uri のパス（/hqa0/workato-gateway/ など）が捨てられるため。
      relative_path = path.to_s.sub(%r{\A/+}, '')
      unless relative_path =~ %r{\A[A-Za-z0-9_\-./]+\z} && !relative_path.split('/').include?('..')
        error('Workato Ops: リクエストパスが不正です。')
      end

      verb = http_method.to_s.downcase
      caller = caller_email.to_s
      error('Workato Ops Skill: caller_email is required.') if caller.strip.empty?
      if verb == 'get'
        query = (query || {}).dup
        query[:caller_email] = caller
      else
        body = (body || {}).dup
        body[:caller_email] = caller
      end
      error('Workato Ops: GET に本文は指定できません。') if verb == 'get' && body.present?

      request =
        case verb
        when 'get'    then get(relative_path)
        when 'post'   then post(relative_path)
        when 'put'    then put(relative_path)
        when 'patch'  then patch(relative_path)
        when 'delete' then delete(relative_path)
        else error('Workato Ops: 未対応の HTTP メソッドです。')
        end

      request = request.params(query) if query.present?
      request = request.payload(body) if body.present?

      request.after_error_response(/.*/) do |code, _body, _headers, _message|
        error(call(:api_error_message, code))
      end
    end
  },

  actions: {
    # GET api/deploy-status（hq-admin のエンドポイント。読み取り専用）。
    # 入力: deployment_id（正の整数を文字列で）、target_environment・target_workspace（任意。操作対象。ADR-0018。
    # デプロイの記録を読む対象＝起点の対象。指定されたものだけをクエリの `environment`・`workspace` に載せる）。
    # 形式の検証はエンドポイント側（validate_request と Authorize）が行うので、ここでは加工も検証もしない。
    # 出力: 応答の本文（HTTP 200）の項目。許可された場合は allowed=true＋デプロイの各項目、
    # 拒否・不存在・確認失敗の場合は allowed=false＋reason だけ（他の項目は空）。本文はそのまま返す。
    # `retry_on_*` は書かない（再送しない方針。ファイル先頭の説明を参照）。
    get_deploy_status: {
      title: 'デプロイの状態を取得',
      subtitle: 'デプロイ ID を指定して、デプロイの状態を取得（読み取り専用）',
      description: lambda do |_input, _picklist_label|
        '呼び出し元本人の Workato 権限を確認したうえで、指定したデプロイの <span class="provider">状態</span> を取得します（読み取り専用）。'
      end,
      help: {
        body: '権限が確認できない場合・デプロイが存在しない場合は、allowed が false で、reason に固定の文言が入ります（エラーにはなりません）。' \
              '認可の有効期限切れ・通信の失敗などは、固定文言のエラーになります。'
      },

      input_fields: lambda do |_object_definitions|
        [
          { name: 'caller_email',
            label: '認証済みユーザーのメールアドレス',
            type: 'string', control_type: 'text',
            optional: false,
            hint: 'Skill の Start workflow trigger の context.user_email をマッピングする内部項目。会話入力や任意のユーザー入力から設定しない。' },
          { name: 'deployment_id',
            label: 'デプロイ ID',
            type: 'string', control_type: 'text',
            optional: false,
            hint: 'デプロイの ID（デプロイを実行したときに返る id など）。正の整数を文字列で指定します。' },
          { name: 'target_environment',
            label: '操作対象の環境',
            type: 'string', control_type: 'text',
            optional: true,
            hint: 'デプロイの記録を読む対象（起点）の環境（例: dev）。操作対象の workspace と組で指定します（指定できる組は list_workspaces で確かめられます）。' \
                  '空のとき、ゲートウェイは既定の対象で補わず拒否します。接続の「環境」（どのゲートウェイ・Okta を使うか）とは別の、操作対象の環境です。' },
          { name: 'target_workspace',
            label: '操作対象の workspace',
            type: 'string', control_type: 'text',
            optional: true,
            hint: 'デプロイの記録を読む対象（起点）の workspace（list_workspaces で返る workspace のラベル）。操作対象の環境と組で、指定できる対象のどれかに完全一致する必要があります。' \
                  '空のとき、ゲートウェイは既定の対象で補わず拒否します。接続の「環境」とは別です。' }
        ]
      end,

      execute: lambda do |_connection, input|
        query = { deployment_id: input['deployment_id'] }
        # 操作対象（起点）。ゲートウェイのクエリ名は `environment`・`workspace`。指定されたものだけ、値はそのまま送る（検証はゲートウェイ側）。
        query[:environment] = input['target_environment'] if input['target_environment'].present?
        query[:workspace] = input['target_workspace'] if input['target_workspace'].present?
        call(:call_api, 'get', 'skill-deploy-status', query, nil)
      end,

      output_fields: lambda do |_object_definitions|
        [
          { name: 'allowed', label: 'Allowed',
            type: 'boolean', control_type: 'checkbox',
            parse_output: 'boolean_conversion',
            optional: false,
            hint: '権限が確認でき、状態を取得できたときだけ true。' },
          { name: 'reason', label: 'Reason',
            type: 'string', control_type: 'text', optional: true,
            hint: 'allowed が false のときの固定の文言。' },
          { name: 'id', label: 'Deployment ID',
            type: 'integer', control_type: 'integer',
            parse_output: 'integer_conversion', optional: true },
          { name: 'state', label: 'State', type: 'string', control_type: 'text', optional: true },
          { name: 'detailed_state', label: 'Detailed state', type: 'string', control_type: 'text', optional: true },
          { name: 'environment_type', label: 'Environment type', type: 'string', control_type: 'text', optional: true },
          { name: 'title', label: 'Title', type: 'string', control_type: 'text', optional: true },
          { name: 'description', label: 'Description', type: 'string', control_type: 'text', optional: true },
          { name: 'created_at', label: 'Created at', type: 'string', control_type: 'text', optional: true },
          { name: 'performed_by_name', label: 'Performed by name', type: 'string', control_type: 'text', optional: true },
          { name: 'environment', label: 'Environment',
            type: 'string', control_type: 'text', optional: true,
            hint: '実際に使われた操作対象の環境（ゲートウェイの応答のまま。入力値ではない）。許可のとき（失敗・結果不明・例外を含む）に返ります。権限確認での拒否では空です。' },
          { name: 'workspace', label: 'Workspace',
            type: 'string', control_type: 'text', optional: true,
            hint: '実際に使われた操作対象の workspace（ゲートウェイの応答のまま。入力値ではない）。許可のとき（失敗・結果不明・例外を含む）に返ります。権限確認での拒否では空です。' }
        ]
      end,

      sample_output: lambda do |_connection, _input|
        {
          allowed: true,
          environment: 'dev',
          workspace: 'default',
          id: 123_456,
          state: 'success',
          detailed_state: 'success',
          environment_type: 'dev',
          title: 'Sample deployment',
          description: 'Sample description',
          created_at: '2026-01-01T00:00:00.000+09:00',
          performed_by_name: 'Sample User'
        }
      end
    },

    # GET api/deploy-list（hq-admin のエンドポイント。読み取り専用）。
    # 入力: project_id（必須）、environment_type・state・limit・target_environment・target_workspace（任意）。すべて文字列。
    # 形式・範囲の検証はエンドポイント側が行うので、ここでは加工も検証もしない。任意項目は、指定されたものだけをクエリに載せる
    # （未指定・空文字は載せない。`environment_type=` のような空のクエリを送らない）。
    # environment_type は、デプロイ先（到達先）の環境で一覧を絞る任意の引数。**操作対象ではない**。操作対象（project_id がある
    # 起点の対象。デプロイの記録を読む対象。ADR-0018）は target_environment・target_workspace で、クエリの `environment`・`workspace` に載せる。
    # 出力: 応答の本文（HTTP 200）の項目。許可された場合は allowed=true＋count＋items_json（JSON 配列の文字列）、
    # 拒否・確認失敗・一覧の取得失敗の場合は allowed=false＋reason だけ。本文はそのまま返す。
    # `retry_on_*` は書かない（再送しない方針。ファイル先頭の説明を参照）。
    list_deploys: {
      title: 'デプロイの一覧を取得',
      subtitle: 'プロジェクト ID を指定して、デプロイの一覧を取得（読み取り専用）',
      description: lambda do |_input, _picklist_label|
        '呼び出し元本人の Workato 権限を確認したうえで、指定したプロジェクトの <span class="provider">デプロイ一覧</span> を取得します（読み取り専用）。'
      end,
      help: {
        body: '権限が確認できない場合・一覧を取得できなかった場合は、allowed が false で、reason に固定の文言が入ります（エラーにはなりません）。' \
              '認可の有効期限切れ・通信の失敗などは、固定文言のエラーになります。'
      },

      input_fields: lambda do |_object_definitions|
        [
          { name: 'caller_email',
            label: '認証済みユーザーのメールアドレス',
            type: 'string', control_type: 'text',
            optional: false,
            hint: 'Skill の Start workflow trigger の context.user_email をマッピングする内部項目。会話入力や任意のユーザー入力から設定しない。' },
          { name: 'project_id',
            label: 'プロジェクト ID',
            type: 'string', control_type: 'text',
            optional: false,
            hint: '対象（起点）プロジェクトの ID。target_workspace・target_environment で指定した対象（起点）にあるプロジェクト。' },
          { name: 'environment_type',
            label: 'デプロイ先環境',
            type: 'string', control_type: 'text',
            optional: true,
            hint: 'デプロイ先（到達先）の環境で絞り込みます（任意。例: test）。操作対象（起点）の環境ではありません（それは target_environment）。' },
          { name: 'state',
            label: '状態',
            type: 'string', control_type: 'text',
            optional: true,
            hint: '状態で絞り込みます（任意。pending / success / failed）。' },
          { name: 'limit',
            label: '最大件数',
            type: 'string', control_type: 'text',
            optional: true,
            hint: '返却する最大件数（任意。1〜50、既定 20）。文字列で指定します。' },
          { name: 'target_environment',
            label: '操作対象の環境',
            type: 'string', control_type: 'text',
            optional: true,
            hint: 'デプロイの記録を読む対象（起点）の環境（例: dev）。操作対象の workspace と組で指定します（指定できる組は list_workspaces で確かめられます）。' \
                  '空のとき、ゲートウェイは既定の対象で補わず拒否します。接続の「環境」（どのゲートウェイ・Okta を使うか）とも、デプロイ先環境で絞る environment_type とも別です。' },
          { name: 'target_workspace',
            label: '操作対象の workspace',
            type: 'string', control_type: 'text',
            optional: true,
            hint: 'デプロイの記録を読む対象（起点）の workspace（list_workspaces で返る workspace のラベル）。操作対象の環境と組で、指定できる対象のどれかに完全一致する必要があります。' \
                  '空のとき、ゲートウェイは既定の対象で補わず拒否します。接続の「環境」とは別です。' }
        ]
      end,

      execute: lambda do |_connection, input|
        query = { project_id: input['project_id'] }
        %w[environment_type state limit].each do |key|
          query[key.to_sym] = input[key] if input[key].present?
        end
        # 操作対象（起点）。ゲートウェイのクエリ名は `environment`・`workspace`（environment_type とは別）。指定されたものだけ、値はそのまま送る。
        query[:environment] = input['target_environment'] if input['target_environment'].present?
        query[:workspace] = input['target_workspace'] if input['target_workspace'].present?
        call(:call_api, 'get', 'skill-deploy-list', query, nil)
      end,

      output_fields: lambda do |_object_definitions|
        [
          { name: 'allowed', label: 'Allowed',
            type: 'boolean', control_type: 'checkbox',
            parse_output: 'boolean_conversion',
            optional: false,
            hint: '権限が確認でき、一覧を取得できたときだけ true。' },
          { name: 'reason', label: 'Reason',
            type: 'string', control_type: 'text', optional: true,
            hint: 'allowed が false のときの固定の文言。' },
          { name: 'count', label: 'Count',
            type: 'integer', control_type: 'integer',
            parse_output: 'integer_conversion', optional: true,
            hint: '一覧の件数。' },
          { name: 'items_json', label: 'Items JSON',
            type: 'string', control_type: 'text', optional: true,
            hint: 'デプロイの一覧（JSON 配列の文字列）。各要素のキー: id, state, detailed_state, environment_type, project_id, performed_by_name, title, created_at。' },
          { name: 'environment', label: 'Environment',
            type: 'string', control_type: 'text', optional: true,
            hint: '実際に使われた操作対象（起点）の環境（ゲートウェイの応答のまま。入力値ではない）。許可のとき（失敗・結果不明・例外を含む）に返ります。権限確認での拒否では空です。' },
          { name: 'workspace', label: 'Workspace',
            type: 'string', control_type: 'text', optional: true,
            hint: '実際に使われた操作対象（起点）の workspace（ゲートウェイの応答のまま。入力値ではない）。許可のとき（失敗・結果不明・例外を含む）に返ります。権限確認での拒否では空です。' }
        ]
      end,

      sample_output: lambda do |_connection, _input|
        {
          allowed: true,
          environment: 'dev',
          workspace: 'default',
          count: 1,
          items_json: '[{"id":123456,"state":"success","detailed_state":"success","environment_type":"test",' \
                      '"project_id":"1","performed_by_name":"Sample User","title":"Sample deployment",' \
                      '"created_at":"2026-01-01T00:00:00.000+09:00"}]'
        }
      end
    },

    # GET api/job-list（hq-admin のエンドポイント。読み取り専用）。
    # 入力: recipe_id（必須）、status・limit・target_environment・target_workspace（任意）。すべて文字列。加工・検証はしない（エンドポイント側）。
    # 任意項目は、指定されたものだけをクエリに載せる（未指定・空文字は載せない）。
    # target_environment は、**操作対象の環境**（dev／prod など。空のときはゲートウェイ側で既定の対象の環境〔接続の default_target で決まる〕）で、
    # クエリでは `environment` として送る。**接続の「環境」（connection['environment']。どのゲートウェイ・Okta を使うか）とは別**で、
    # 互いに影響しない（dev 接続で prod を、prod 接続で dev を指定できる）。値の形式・範囲の検証はゲートウェイ側で、
    # このコネクタは dev／prod 以外の値でも、そのまま送る（正規化・大文字小文字の変換・空白の除去をしない）。
    # target_workspace は、**操作対象の workspace**（例: coincheck-all。空のときはゲートウェイ側で既定の対象の workspace）で、
    # クエリでは `workspace` として送る（ADR-0016 決定 3）。target_environment と同じ扱い（空は載せない、値は加工しない、
    # 検証はゲートウェイ側。指定できる組は list_workspaces で確かめる）。
    # 出力: 応答の本文（HTTP 200）の項目。許可された場合は allowed=true＋count＋items_json（JSON 配列の文字列。
    # 他レシピのジョブの一覧。入出力データは含まない）、拒否・取得失敗の場合は allowed=false＋reason だけ。そのまま返す。
    # environment・workspace は、ゲートウェイの応答の `environment`・`workspace`（実際に使われた対象。許可のときだけ）をそのまま返す。
    # 応答に無い場合（拒否・結果不明など）は空のまま（入力値で埋めない）。
    # `retry_on_*` は書かない（再送しない方針）。
    list_jobs: {
      title: 'ジョブの一覧を取得',
      subtitle: 'レシピ ID を指定して、ジョブの一覧を取得（読み取り専用）',
      description: lambda do |_input, _picklist_label|
        '呼び出し元本人の Workato 権限を確認したうえで、指定したレシピの <span class="provider">ジョブ一覧</span> を取得します（読み取り専用。入出力データは含まない）。' \
        '操作対象は target_workspace（workspace）と target_environment（環境）で指定します（空のときは既定の対象）。'
      end,
      help: {
        body: '権限が確認できない場合・レシピが存在しない場合・一覧を取得できなかった場合は、allowed が false で、reason に固定の文言が入ります（エラーにはなりません）。' \
              '認可の有効期限切れ・通信の失敗などは、固定文言のエラーになります。' \
              'target_workspace・target_environment は、操作対象の workspace と環境です（空のときは既定の対象。指定できる組は list_workspaces で確かめられます）。' \
              '接続の「環境」（どのゲートウェイ・Okta を使うか）とは別で、' \
              '値の検証はゲートウェイが行います（対応しない値・組は、allowed が false で、reason に固定の文言が入ります）。' \
              '出力の workspace・environment は、実際に使われた対象です（拒否・結果不明などでは空になることがあります）。'
      },

      input_fields: lambda do |_object_definitions|
        [
          { name: 'caller_email',
            label: '認証済みユーザーのメールアドレス',
            type: 'string', control_type: 'text',
            optional: false,
            hint: 'Skill の Start workflow trigger の context.user_email をマッピングする内部項目。会話入力や任意のユーザー入力から設定しない。' },
          { name: 'recipe_id',
            label: 'レシピ ID',
            type: 'string', control_type: 'text',
            optional: false,
            hint: 'ジョブ一覧を取得する対象レシピの ID（正の整数を文字列で）。' },
          { name: 'status',
            label: '状態',
            type: 'string', control_type: 'text',
            optional: true,
            hint: 'ジョブの状態で絞り込みます（任意。succeeded / failed / pending）。' },
          { name: 'limit',
            label: '最大件数',
            type: 'string', control_type: 'text',
            optional: true,
            hint: '返却する最大件数（任意。1〜50、既定 20）。文字列で指定します。' },
          { name: 'target_environment',
            label: '操作対象の環境',
            type: 'string', control_type: 'text',
            optional: true,
            hint: 'dev または prod など、操作対象の環境。空のときは既定の対象の環境。' \
                  '接続の「環境」（どのゲートウェイ・Okta を使うか）とは別の、操作対象の環境です。' },
          { name: 'target_workspace',
            label: '操作対象の workspace',
            type: 'string', control_type: 'text',
            optional: true,
            hint: '操作対象の workspace（例: coincheck-all）。空のときは既定の対象の workspace。' \
                  '操作対象の環境と組で、指定できる対象のどれかに完全一致する必要があります（指定できる組は list_workspaces で確かめられます）。' \
                  '接続の「環境」とは別です。' }
        ]
      end,

      execute: lambda do |_connection, input|
        query = { recipe_id: input['recipe_id'] }
        %w[status limit].each do |key|
          query[key.to_sym] = input[key] if input[key].present?
        end
        # 操作対象の環境。ゲートウェイのクエリ名は `environment`。dev／prod 以外でも、そのまま送る（検証はゲートウェイ側）。
        query[:environment] = input['target_environment'] if input['target_environment'].present?
        # 操作対象の workspace。ゲートウェイのクエリ名は `workspace`。値はそのまま送る（検証はゲートウェイ側）。
        query[:workspace] = input['target_workspace'] if input['target_workspace'].present?
        call(:call_api, 'get', 'skill-job-list', query, nil)
      end,

      output_fields: lambda do |_object_definitions|
        [
          { name: 'allowed', label: 'Allowed',
            type: 'boolean', control_type: 'checkbox',
            parse_output: 'boolean_conversion',
            optional: false,
            hint: '権限が確認でき、一覧を取得できたときだけ true。' },
          { name: 'reason', label: 'Reason',
            type: 'string', control_type: 'text', optional: true,
            hint: 'allowed が false のときの固定の文言。' },
          { name: 'count', label: 'Count',
            type: 'integer', control_type: 'integer',
            parse_output: 'integer_conversion', optional: true,
            hint: '一覧の件数。' },
          { name: 'items_json', label: 'Items JSON',
            type: 'string', control_type: 'text', optional: true,
            hint: 'ジョブの一覧（JSON 配列の文字列）。各要素のキー: id, status, started_at, completed_at, is_error（ある場合のみ handle, error）。' },
          { name: 'environment', label: 'Environment',
            type: 'string', control_type: 'text', optional: true,
            hint: '実際に使われた操作対象の環境（ゲートウェイの応答のまま。入力値ではない）。拒否・結果不明などで応答に無いときは空。' },
          { name: 'workspace', label: 'Workspace',
            type: 'string', control_type: 'text', optional: true,
            hint: '実際に使われた操作対象の workspace（ゲートウェイの応答のまま。入力値ではない）。拒否・結果不明などで応答に無いときは空。' }
        ]
      end,

      sample_output: lambda do |_connection, _input|
        {
          allowed: true,
          environment: 'dev',
          workspace: 'coincheck-all',
          count: 1,
          items_json: '[{"id":"j-AbnTedoc-ghKcck-CD","status":"succeeded","started_at":"2026-01-01T00:00:00.000+09:00",' \
                      '"completed_at":"2026-01-01T00:00:01.000+09:00","is_error":false}]'
        }
      end
    },

    # GET api/job-get（hq-admin のエンドポイント。読み取り専用）。
    # 入力: recipe_id・job_id（必須）、include_data・max_chars・target_environment・target_workspace（任意）。すべて文字列（include_data は 'true' / 'false'）。
    # 加工・検証はしない（エンドポイント側）。任意項目は、指定されたものだけをクエリに載せる（未指定・空文字は載せない）。
    # target_environment・target_workspace は、list_jobs と同じ（操作対象の環境 dev／prod など・workspace。空のときはゲートウェイ側で
    # 既定の対象〔接続の default_target で決まる〕。クエリでは `environment`・`workspace` として送る。接続の「環境」とは別。
    # dev／prod 以外の値でも、そのまま送る。ADR-0010・ADR-0016 決定 3）。
    # 出力: 応答の本文（HTTP 200）の項目。許可された場合は allowed=true＋ジョブの各項目＋lines_json（JSON 配列の文字列）。
    # include_data が 'true' のときだけ、lines_json にステップの入出力（他レシピの実データ。個人情報を含み得る）が入る。
    # 拒否・不存在・取得失敗の場合は allowed=false＋reason だけ。本文はそのまま返す。
    # environment・workspace は、ゲートウェイの応答の `environment`・`workspace`（実際に使われた対象。許可のときだけ）をそのまま返す。
    # 応答に無い場合は空のまま（入力値で埋めない）。
    # `retry_on_*` は書かない（再送しない方針）。
    get_job: {
      title: 'ジョブの詳細を取得',
      subtitle: 'レシピ ID とジョブ ID を指定して、ジョブの詳細を取得（読み取り専用）',
      description: lambda do |_input, _picklist_label|
        '呼び出し元本人の Workato 権限を確認したうえで、指定したレシピの <span class="provider">ジョブ詳細</span>（ステップごとの状態・エラー）を取得します（読み取り専用）。' \
        '操作対象は target_workspace（workspace）と target_environment（環境）で指定します（空のときは既定の対象）。'
      end,
      help: {
        body: '権限が確認できない場合・レシピやジョブが存在しない場合は、allowed が false で、reason に固定の文言が入ります（エラーにはなりません）。' \
              'include_data を true にしたときだけ、ステップの入出力（個人情報を含み得る）が lines_json に入ります。' \
              '認可の有効期限切れ・通信の失敗などは、固定文言のエラーになります。' \
              'target_workspace・target_environment は、操作対象の workspace と環境です（空のときは既定の対象。指定できる組は list_workspaces で確かめられます）。' \
              '接続の「環境」（どのゲートウェイ・Okta を使うか）とは別で、' \
              '値の検証はゲートウェイが行います（対応しない値・組は、allowed が false で、reason に固定の文言が入ります）。' \
              '出力の workspace・environment は、実際に使われた対象です（拒否・結果不明などでは空になることがあります）。'
      },

      input_fields: lambda do |_object_definitions|
        [
          { name: 'caller_email',
            label: '認証済みユーザーのメールアドレス',
            type: 'string', control_type: 'text',
            optional: false,
            hint: 'Skill の Start workflow trigger の context.user_email をマッピングする内部項目。会話入力や任意のユーザー入力から設定しない。' },
          { name: 'recipe_id',
            label: 'レシピ ID',
            type: 'string', control_type: 'text',
            optional: false,
            hint: 'ジョブが属する対象レシピの ID（正の整数を文字列で。target_workspace・target_environment で指定した対象のレシピ）。' },
          { name: 'job_id',
            label: 'ジョブ ID',
            type: 'string', control_type: 'text',
            optional: false,
            hint: '取得するジョブの ID（例: j-AbnTedoc-ghKcck-CD。ジョブ一覧の items_json の id）。' },
          { name: 'include_data',
            label: 'ステップの入出力を含める',
            type: 'string', control_type: 'text',
            optional: true,
            hint: '任意。既定は false。true を指定したときだけ、ステップの入出力（個人情報を含み得る）を返します。必要な場合のみ指定してください。' },
          { name: 'max_chars',
            label: '入出力の最大文字数',
            type: 'string', control_type: 'text',
            optional: true,
            hint: 'include_data が true のときの、各ステップの入出力の最大文字数（任意。100〜2000、既定 500）。文字列で指定します。' },
          { name: 'target_environment',
            label: '操作対象の環境',
            type: 'string', control_type: 'text',
            optional: true,
            hint: 'dev または prod など、操作対象の環境。空のときは既定の対象の環境。' \
                  '接続の「環境」（どのゲートウェイ・Okta を使うか）とは別の、操作対象の環境です。' },
          { name: 'target_workspace',
            label: '操作対象の workspace',
            type: 'string', control_type: 'text',
            optional: true,
            hint: '操作対象の workspace（例: coincheck-all）。空のときは既定の対象の workspace。' \
                  '操作対象の環境と組で、指定できる対象のどれかに完全一致する必要があります（指定できる組は list_workspaces で確かめられます）。' \
                  '接続の「環境」とは別です。' }
        ]
      end,

      execute: lambda do |_connection, input|
        query = { recipe_id: input['recipe_id'], job_id: input['job_id'] }
        %w[include_data max_chars].each do |key|
          query[key.to_sym] = input[key] if input[key].present?
        end
        # 操作対象の環境。ゲートウェイのクエリ名は `environment`。dev／prod 以外でも、そのまま送る（検証はゲートウェイ側）。
        query[:environment] = input['target_environment'] if input['target_environment'].present?
        # 操作対象の workspace。ゲートウェイのクエリ名は `workspace`。値はそのまま送る（検証はゲートウェイ側）。
        query[:workspace] = input['target_workspace'] if input['target_workspace'].present?
        call(:call_api, 'get', 'skill-job-get', query, nil)
      end,

      output_fields: lambda do |_object_definitions|
        [
          { name: 'allowed', label: 'Allowed',
            type: 'boolean', control_type: 'checkbox',
            parse_output: 'boolean_conversion',
            optional: false,
            hint: '権限が確認でき、ジョブの詳細を取得できたときだけ true。' },
          { name: 'reason', label: 'Reason',
            type: 'string', control_type: 'text', optional: true,
            hint: 'allowed が false のときの固定の文言（呼び出しの失敗理由）。' },
          { name: 'id', label: 'Job ID', type: 'string', control_type: 'text', optional: true },
          { name: 'status', label: 'Status', type: 'string', control_type: 'text', optional: true },
          { name: 'started_at', label: 'Started at', type: 'string', control_type: 'text', optional: true },
          { name: 'completed_at', label: 'Completed at', type: 'string', control_type: 'text', optional: true },
          { name: 'is_error', label: 'Is error',
            type: 'boolean', control_type: 'checkbox',
            parse_output: 'boolean_conversion', optional: true,
            hint: 'ジョブ自体がエラーだったか。' },
          { name: 'error', label: 'Error',
            type: 'string', control_type: 'text', optional: true,
            hint: 'ジョブ自体のエラー要約（呼び出しの失敗理由は reason）。' },
          { name: 'lines_json', label: 'Lines JSON',
            type: 'string', control_type: 'text', optional: true,
            hint: 'ステップごとの状態・エラー（JSON 配列の文字列）。include_data が true のときだけ、ステップの入出力（個人情報を含み得る）が入る。' },
          { name: 'lines_truncated', label: 'Lines truncated',
            type: 'boolean', control_type: 'checkbox',
            parse_output: 'boolean_conversion', optional: true,
            hint: 'lines_json の入出力が最大文字数で切り詰められたか。' },
          { name: 'environment', label: 'Environment',
            type: 'string', control_type: 'text', optional: true,
            hint: '実際に使われた操作対象の環境（ゲートウェイの応答のまま。入力値ではない）。拒否・結果不明などで応答に無いときは空。' },
          { name: 'workspace', label: 'Workspace',
            type: 'string', control_type: 'text', optional: true,
            hint: '実際に使われた操作対象の workspace（ゲートウェイの応答のまま。入力値ではない）。拒否・結果不明などで応答に無いときは空。' }
        ]
      end,

      sample_output: lambda do |_connection, _input|
        {
          allowed: true,
          environment: 'dev',
          workspace: 'coincheck-all',
          id: 'j-AbnTedoc-ghKcck-CD',
          status: 'succeeded',
          started_at: '2026-01-01T00:00:00.000+09:00',
          completed_at: '2026-01-01T00:00:01.000+09:00',
          is_error: false,
          lines_json: '[{"number":1,"keyword":"trigger","status":"succeeded"}]',
          lines_truncated: false
        }
      end
    },

    # GET api/workspace-list（hq-admin のエンドポイント。読み取り専用。ADR-0016 決定 7）。
    # 入力: なし（クエリも本文も送らない）。
    # 出力: 応答の本文（HTTP 200）の項目。許可された場合は allowed=true＋count＋items_json（JSON 配列の文字列）＋note、
    # 拒否・一覧の取得失敗の場合は allowed=false＋reason だけ。本文はそのまま返す（items_json は文字列のまま。
    # このコネクタで配列にしない）。
    # 認可は、呼び出し元本人がゲートウェイの既定の対象の workspace の collaborator であること（ゲートウェイ側）。
    # トークン・workspace_id は、ゲートウェイが返さない（このコネクタも持たない）。
    # `retry_on_*` は書かない（再送しない方針。ファイル先頭の説明を参照）。
    list_workspaces: {
      title: '操作対象（workspace × environment）の一覧を取得',
      subtitle: '指定できる操作対象の一覧を取得（読み取り専用）',
      description: lambda do |_input, _picklist_label|
        '呼び出し元本人の Workato 権限を確認したうえで、指定できる <span class="provider">操作対象（workspace × environment）</span> の一覧を取得します（読み取り専用）。'
      end,
      help: {
        body: '権限が確認できない場合・一覧を取得できなかった場合は、allowed が false で、reason に固定の文言が入ります（エラーにはなりません）。' \
              '認可の有効期限切れ・通信の失敗などは、固定文言のエラーになります。' \
              '返った workspace と environment の組を、list_workspaces 以外の各アクションの target_workspace・target_environment に指定できます' \
              '（enabled が false の組は、指定しても拒否されます）。トークン・workspace の ID は返りません。'
      },

      input_fields: lambda do |_object_definitions|
        [
          { name: 'caller_email',
            label: '認証済みユーザーのメールアドレス',
            type: 'string', control_type: 'text',
            optional: false,
            hint: 'Skill の Start workflow trigger の context.user_email をマッピングする内部項目。会話入力や任意のユーザー入力から設定しない。' },]
      end,

      execute: lambda do |_connection, _input|
        call(:call_api, 'get', 'skill-workspace-list', nil, nil)
      end,

      output_fields: lambda do |_object_definitions|
        [
          { name: 'allowed', label: 'Allowed',
            type: 'boolean', control_type: 'checkbox',
            parse_output: 'boolean_conversion',
            optional: false,
            hint: '権限が確認でき、一覧を取得できたときだけ true。' },
          { name: 'reason', label: 'Reason',
            type: 'string', control_type: 'text', optional: true,
            hint: 'allowed が false のときの固定の文言。' },
          { name: 'count', label: 'Count',
            type: 'integer', control_type: 'integer',
            parse_output: 'integer_conversion', optional: true,
            hint: '一覧の件数。' },
          { name: 'items_json', label: 'Items JSON',
            type: 'string', control_type: 'text', optional: true,
            hint: '操作対象の一覧（JSON 配列の文字列）。各要素のキー: workspace, environment, enabled（その対象が有効か。false の対象は指定しても拒否される）, default（既定の対象か）。' },
          { name: 'note', label: 'Note',
            type: 'string', control_type: 'text', optional: true,
            hint: '固定の説明文（操作の可否は、対象ごとのトークンの権限と、呼び出し元本人の Workato 権限で決まる）。' }
        ]
      end,

      sample_output: lambda do |_connection, _input|
        {
          allowed: true,
          count: 2,
          items_json: '[{"workspace":"coincheck-all","environment":"dev","enabled":true,"default":true},' \
                      '{"workspace":"coincheck-all","environment":"prod","enabled":true,"default":false}]',
          note: '操作の可否は、対象ごとのトークンの権限と、呼び出し元本人の Workato 権限で決まる'
        }
      end
    },

    # GET api/resource-list（hq-admin のエンドポイント。読み取り専用。ADR-0023）。
    # 入力: kind・project_id（必須）、limit・page・running・id・prefix・target_environment・target_workspace（任意）。すべて文字列。
    # id は kind が mcp_server のときの MCP サーバーの handle、prefix は kind が properties のときのプロパティ名の接頭辞（T5c）。
    # 加工・検証はしない（kind の値の検査もエンドポイント側）。任意項目は、指定されたものだけをクエリに載せる（未指定・空文字・空白だけは載せない）。
    # target_environment・target_workspace は、list_jobs と同じ（空のときはゲートウェイ側で既定の対象。クエリでは `environment`・`workspace`
    # として送る。接続の「環境」とは別。値は加工しない）。
    # 出力: 応答の本文（HTTP 200）の項目。許可された場合は allowed=true＋kind＋count＋truncated＋items_json（JSON 配列の文字列。
    # ゲートウェイが許可リストの項目だけに絞ったもの）、拒否・取得失敗の場合は allowed=false＋reason だけ。そのまま返す（items_json を配列にしない）。
    # environment・workspace は、ゲートウェイの応答のまま（実際に使われた対象。許可のときだけ。入力値で埋めない）。
    # 失敗は call_api の固定文言（上流の本文を含めない）。`retry_on_*` は書かない（再送しない方針）。
    list_resources: {
      title: 'プロジェクトのリソースの一覧を取得',
      subtitle: 'プロジェクトのレシピ・接続・フォルダ・MCP サーバー・プロパティ名・Data Table・権限の付与を取得（読み取り専用）',
      description: lambda do |_input, _picklist_label|
        '呼び出し元本人の Workato 権限（プロジェクトの閲覧権限）を確認したうえで、指定したプロジェクトの <span class="provider">レシピ・接続・フォルダ・MCP サーバー・プロパティ名・Data Table・権限の付与</span> の一覧を取得します' \
        '（読み取り専用。コード・webhook の URL・接続の資格情報・MCP サーバーの URL とトークン・プロパティの値・Data Table のレコード・自由文のエラーは返さない）。' \
        '操作対象は target_workspace（workspace）と target_environment（環境）で指定します（空のときは既定の対象）。'
      end,
      help: {
        body: '権限が確認できない場合・一覧を取得できなかった場合は、allowed が false で、reason に固定の文言が入ります（エラーにはなりません）。' \
              'kind は recipes・connections・folders・mcp_servers・mcp_server・properties・data_tables・project_grants のどれかです（ほかの値は、allowed が false で、reason に固定の文言が入ります）。' \
              'mcp_server は、id に MCP サーバーの handle を指定して 1 件を取得します（ツールを含む。他のプロジェクトのサーバーは見つからない扱いです）。properties は名前だけを返し（値は返さない）、prefix で接頭辞を絞れます。' \
              'items_json は JSON 配列の文字列で、各要素には、ゲートウェイが許可した項目だけが入ります。truncated が true のときは、page を増やして続きを取得できます。' \
              '認可の有効期限切れ・通信の失敗などは、固定文言のエラーになります。' \
              'target_workspace・target_environment は、操作対象の workspace と環境です（空のときは既定の対象。指定できる組は list_workspaces で確かめられます）。' \
              '接続の「環境」（どのゲートウェイ・Okta を使うか）とは別です。出力の workspace・environment は、実際に使われた対象です（拒否などでは空になることがあります）。'
      },

      input_fields: lambda do |_object_definitions|
        [
          { name: 'caller_email',
            label: '認証済みユーザーのメールアドレス',
            type: 'string', control_type: 'text',
            optional: false,
            hint: 'Skill の Start workflow trigger の context.user_email をマッピングする内部項目。会話入力や任意のユーザー入力から設定しない。' },
          { name: 'kind',
            label: '種類',
            type: 'string', control_type: 'text',
            optional: false,
            hint: '読み取る種類（recipes / connections / folders / mcp_servers / mcp_server / properties / data_tables / project_grants のどれか）。' },
          { name: 'project_id',
            label: 'プロジェクト ID',
            type: 'string', control_type: 'text',
            optional: false,
            hint: '読み取る対象のプロジェクトの ID（正の整数を文字列で）。' },
          { name: 'limit',
            label: '最大件数',
            type: 'string', control_type: 'text',
            optional: true,
            hint: '1 ページの件数（任意。1〜100、既定 50）。文字列で指定します。' },
          { name: 'page',
            label: 'ページ番号',
            type: 'string', control_type: 'text',
            optional: true,
            hint: 'ページ番号（任意。1 以上、既定 1）。文字列で指定します。' },
          { name: 'running',
            label: '稼働中のみ',
            type: 'string', control_type: 'text',
            optional: true,
            hint: 'kind が recipes のときだけ。true なら稼働中、false なら停止中のレシピだけ（任意）。' },
          { name: 'id',
            label: 'ID（MCP サーバーの handle）',
            type: 'string', control_type: 'text',
            optional: true,
            hint: 'kind が mcp_server のときだけ（その場合は必須）。MCP サーバーの handle（mcp_servers の結果の handle）。' },
          { name: 'prefix',
            label: 'プロパティ名の接頭辞',
            type: 'string', control_type: 'text',
            optional: true,
            hint: 'kind が properties のときだけ（任意）。プロパティ名の接頭辞（名前だけを返し、値は返さない）。' },
          { name: 'target_environment',
            label: '操作対象の環境',
            type: 'string', control_type: 'text',
            optional: true,
            hint: 'dev または prod など、操作対象の環境。空のときは既定の対象の環境。' \
                  '接続の「環境」（どのゲートウェイ・Okta を使うか）とは別の、操作対象の環境です。' },
          { name: 'target_workspace',
            label: '操作対象の workspace',
            type: 'string', control_type: 'text',
            optional: true,
            hint: '操作対象の workspace（例: coincheck-all）。空のときは既定の対象の workspace。' \
                  '操作対象の環境と組で、指定できる対象のどれかに完全一致する必要があります（指定できる組は list_workspaces で確かめられます）。' \
                  '接続の「環境」とは別です。' }
        ]
      end,

      execute: lambda do |_connection, input|
        query = { kind: input['kind'], project_id: input['project_id'] }
        %w[limit page running id prefix].each do |key|
          query[key.to_sym] = input[key] if input[key].present?
        end
        # 操作対象の環境・workspace。ゲートウェイのクエリ名は `environment`・`workspace`。値はそのまま送る（検証はゲートウェイ側）。
        query[:environment] = input['target_environment'] if input['target_environment'].present?
        query[:workspace] = input['target_workspace'] if input['target_workspace'].present?
        call(:call_api, 'get', 'skill-resource-list', query, nil)
      end,

      output_fields: lambda do |_object_definitions|
        [
          { name: 'allowed', label: 'Allowed',
            type: 'boolean', control_type: 'checkbox',
            parse_output: 'boolean_conversion',
            optional: false,
            hint: '権限が確認でき、一覧を取得できたときだけ true。' },
          { name: 'reason', label: 'Reason',
            type: 'string', control_type: 'text', optional: true,
            hint: 'allowed が false のときの固定の文言。' },
          { name: 'kind', label: 'Kind',
            type: 'string', control_type: 'text', optional: true,
            hint: '読み取った種類（recipes / connections / folders / mcp_servers / mcp_server / properties / data_tables / project_grants）。' },
          { name: 'count', label: 'Count',
            type: 'integer', control_type: 'integer',
            parse_output: 'integer_conversion', optional: true,
            hint: '返した件数。' },
          { name: 'truncated', label: 'Truncated',
            type: 'boolean', control_type: 'checkbox',
            parse_output: 'boolean_conversion', optional: true,
            hint: '件数が最大件数に達したとき true（続きがある可能性。page を増やして取得できる）。' },
          { name: 'items_json', label: 'Items JSON',
            type: 'string', control_type: 'text', optional: true,
            hint: 'リソースの一覧（JSON 配列の文字列。ゲートウェイが許可した項目だけ。' \
                  'recipes: id, name, running, folder_id, stopped_at, last_run_at, job_succeeded_count, job_failed_count, updated_at, config（name, provider, account_id）。' \
                  'connections: id, name, provider, folder_id, authorization_status, updated_at, connection_lost_at。' \
                  'folders: id, name, parent_id, is_project, project_id。' \
                  'mcp_servers: handle, name, auth_type, asset_type, folder_id, project_id。' \
                  'mcp_server: handle, name, auth_type, asset_type, folder_id, project_id, description, idp_user_group_ids, tools（name, description, vua_required。mcp_url・トークンは返さない）。' \
                  'properties: name（名前だけ。値は返さない）。' \
                  'data_tables: id, name, folder_id, schema（各列の name, type。レコードは返さない）。' \
                  'project_grants: id, assignment_type, assignment_id, project_role_id, role_name, assignee_name, assignee_email（個人情報を含む））。' },
          { name: 'environment', label: 'Environment',
            type: 'string', control_type: 'text', optional: true,
            hint: '実際に使われた操作対象の環境（ゲートウェイの応答のまま。入力値ではない）。拒否・結果不明などで応答に無いときは空。' },
          { name: 'workspace', label: 'Workspace',
            type: 'string', control_type: 'text', optional: true,
            hint: '実際に使われた操作対象の workspace（ゲートウェイの応答のまま。入力値ではない）。拒否・結果不明などで応答に無いときは空。' }
        ]
      end,

      sample_output: lambda do |_connection, _input|
        {
          allowed: true,
          environment: 'dev',
          workspace: 'coincheck-all',
          kind: 'recipes',
          count: 1,
          truncated: false,
          items_json: '[{"id":1234567,"name":"Example recipe","running":false,"folder_id":7654321,' \
                      '"stopped_at":"2026-01-01T00:00:00.000+09:00","last_run_at":"2026-01-01T00:00:01.000+09:00",' \
                      '"job_succeeded_count":1,"job_failed_count":0,"updated_at":"2026-01-01T00:00:00.000+09:00",' \
                      '"config":[{"name":"workato_recipe_function","provider":"workato_recipe_function","account_id":null}]}]'
        }
      end
    },

    # GET api/resource-get（hq-admin のエンドポイント。読み取り専用。ADR-0023。kind はいまは recipe だけ）。
    # 入力: kind・id（必須）、target_environment・target_workspace（任意）。すべて文字列。list_resources と同じ扱い
    # （任意項目は、指定されたものだけをクエリに載せる。値は加工しない。検証はエンドポイント側）。
    # 出力: 応答の本文（HTTP 200）の項目。許可された場合は allowed=true＋kind＋count＋found＋project_id＋items_json
    # （1 要素の JSON 配列の文字列）、拒否・不存在・取得失敗の場合は allowed=false＋reason だけ。そのまま返す。
    # environment・workspace は、ゲートウェイの応答のまま（入力値で埋めない）。
    # 失敗は call_api の固定文言（上流の本文を含めない）。`retry_on_*` は書かない（再送しない方針）。
    get_resource: {
      title: 'リソースの詳細を取得',
      subtitle: 'レシピ 1 件の詳細を取得（読み取り専用）',
      description: lambda do |_input, _picklist_label|
        '呼び出し元本人の Workato 権限（そのレシピが属するプロジェクトの閲覧権限）を確認したうえで、指定した <span class="provider">レシピ</span> 1 件の情報を取得します' \
        '（読み取り専用。コード・webhook の URL・自由文のエラーは返さない）。' \
        '操作対象は target_workspace（workspace）と target_environment（環境）で指定します（空のときは既定の対象）。'
      end,
      help: {
        body: '権限が確認できない場合・レシピが存在しない場合・取得できなかった場合は、allowed が false で、reason に固定の文言が入ります（エラーにはなりません）。' \
              'kind はいまは recipe だけです（ほかの値は、allowed が false で、reason に固定の文言が入ります）。' \
              'items_json は、1 要素の JSON 配列の文字列です。project_id は、そのレシピが実際に属するプロジェクトの ID です。' \
              '認可の有効期限切れ・通信の失敗などは、固定文言のエラーになります。' \
              'target_workspace・target_environment は、操作対象の workspace と環境です（空のときは既定の対象。指定できる組は list_workspaces で確かめられます）。' \
              '接続の「環境」（どのゲートウェイ・Okta を使うか）とは別です。出力の workspace・environment は、実際に使われた対象です（拒否などでは空になることがあります）。'
      },

      input_fields: lambda do |_object_definitions|
        [
          { name: 'caller_email',
            label: '認証済みユーザーのメールアドレス',
            type: 'string', control_type: 'text',
            optional: false,
            hint: 'Skill の Start workflow trigger の context.user_email をマッピングする内部項目。会話入力や任意のユーザー入力から設定しない。' },
          { name: 'kind',
            label: '種類',
            type: 'string', control_type: 'text',
            optional: false,
            hint: '読み取る種類（いまは recipe だけ）。' },
          { name: 'id',
            label: 'ID',
            type: 'string', control_type: 'text',
            optional: false,
            hint: '読み取るレシピの ID（正の整数を文字列で）。' },
          { name: 'target_environment',
            label: '操作対象の環境',
            type: 'string', control_type: 'text',
            optional: true,
            hint: 'dev または prod など、操作対象の環境。空のときは既定の対象の環境。' \
                  '接続の「環境」（どのゲートウェイ・Okta を使うか）とは別の、操作対象の環境です。' },
          { name: 'target_workspace',
            label: '操作対象の workspace',
            type: 'string', control_type: 'text',
            optional: true,
            hint: '操作対象の workspace（例: coincheck-all）。空のときは既定の対象の workspace。' \
                  '操作対象の環境と組で、指定できる対象のどれかに完全一致する必要があります（指定できる組は list_workspaces で確かめられます）。' \
                  '接続の「環境」とは別です。' }
        ]
      end,

      execute: lambda do |_connection, input|
        query = { kind: input['kind'], id: input['id'] }
        # 操作対象の環境・workspace。ゲートウェイのクエリ名は `environment`・`workspace`。値はそのまま送る（検証はゲートウェイ側）。
        query[:environment] = input['target_environment'] if input['target_environment'].present?
        query[:workspace] = input['target_workspace'] if input['target_workspace'].present?
        call(:call_api, 'get', 'skill-resource-get', query, nil)
      end,

      output_fields: lambda do |_object_definitions|
        [
          { name: 'allowed', label: 'Allowed',
            type: 'boolean', control_type: 'checkbox',
            parse_output: 'boolean_conversion',
            optional: false,
            hint: '権限が確認でき、取得できたときだけ true。' },
          { name: 'reason', label: 'Reason',
            type: 'string', control_type: 'text', optional: true,
            hint: 'allowed が false のときの固定の文言。' },
          { name: 'kind', label: 'Kind',
            type: 'string', control_type: 'text', optional: true,
            hint: '読み取った種類（recipe）。' },
          { name: 'count', label: 'Count',
            type: 'integer', control_type: 'integer',
            parse_output: 'integer_conversion', optional: true,
            hint: '返した件数（見つかったときは 1）。' },
          { name: 'found', label: 'Found',
            type: 'boolean', control_type: 'checkbox',
            parse_output: 'boolean_conversion', optional: true,
            hint: '見つかったか。' },
          { name: 'project_id', label: 'Project ID',
            type: 'string', control_type: 'text', optional: true,
            hint: 'そのレシピが実際に属するプロジェクトの ID。' },
          { name: 'items_json', label: 'Items JSON',
            type: 'string', control_type: 'text', optional: true,
            hint: 'レシピの情報（1 要素の JSON 配列の文字列。ゲートウェイが許可した項目だけ: ' \
                  'id, name, running, folder_id, stopped_at, last_run_at, job_succeeded_count, job_failed_count, updated_at, config（name, provider, account_id））。' },
          { name: 'environment', label: 'Environment',
            type: 'string', control_type: 'text', optional: true,
            hint: '実際に使われた操作対象の環境（ゲートウェイの応答のまま。入力値ではない）。拒否・結果不明などで応答に無いときは空。' },
          { name: 'workspace', label: 'Workspace',
            type: 'string', control_type: 'text', optional: true,
            hint: '実際に使われた操作対象の workspace（ゲートウェイの応答のまま。入力値ではない）。拒否・結果不明などで応答に無いときは空。' }
        ]
      end,

      sample_output: lambda do |_connection, _input|
        {
          allowed: true,
          environment: 'dev',
          workspace: 'coincheck-all',
          kind: 'recipe',
          count: 1,
          found: true,
          project_id: '1234567',
          items_json: '[{"id":1234567,"name":"Example recipe","running":false,"folder_id":7654321,' \
                      '"stopped_at":"2026-01-01T00:00:00.000+09:00","last_run_at":"2026-01-01T00:00:01.000+09:00",' \
                      '"job_succeeded_count":1,"job_failed_count":0,"updated_at":"2026-01-01T00:00:00.000+09:00",' \
                      '"config":[{"name":"workato_recipe_function","provider":"workato_recipe_function","account_id":null}]}]'
        }
      end
    },

    # GET api/project-list（hq-admin のエンドポイント。読み取り専用。ADR-0023）。
    # 入力: target_environment・target_workspace（任意）だけ。list_resources と同じ扱い（指定されたものだけをクエリに載せる。値は加工しない）。
    # 出力: 応答の本文（HTTP 200）の項目。許可された場合は allowed=true＋count＋truncated＋items_json（JSON 配列の文字列。
    # 呼び出し元本人がプロジェクトの閲覧権限を持つプロジェクトだけ）、拒否・取得失敗の場合は allowed=false＋reason だけ。そのまま返す。
    # environment・workspace は、ゲートウェイの応答のまま（入力値で埋めない）。
    # 失敗は call_api の固定文言（上流の本文を含めない）。`retry_on_*` は書かない（再送しない方針）。
    list_projects: {
      title: 'プロジェクトの一覧を取得',
      subtitle: '閲覧できるプロジェクトの一覧を取得（読み取り専用）',
      description: lambda do |_input, _picklist_label|
        '呼び出し元本人の Workato 権限を確認したうえで、本人が閲覧できる <span class="provider">プロジェクト</span> の一覧を取得します（読み取り専用）。' \
        '操作対象は target_workspace（workspace）と target_environment（環境）で指定します（空のときは既定の対象）。'
      end,
      help: {
        body: '権限が確認できない場合・一覧を取得できなかった場合は、allowed が false で、reason に固定の文言が入ります（エラーにはなりません）。' \
              'truncated が true のときは、一覧が不完全な可能性があります。' \
              '認可の有効期限切れ・通信の失敗などは、固定文言のエラーになります。' \
              'target_workspace・target_environment は、操作対象の workspace と環境です（空のときは既定の対象。指定できる組は list_workspaces で確かめられます）。' \
              '接続の「環境」（どのゲートウェイ・Okta を使うか）とは別です。出力の workspace・environment は、実際に使われた対象です（拒否などでは空になることがあります）。'
      },

      input_fields: lambda do |_object_definitions|
        [
          { name: 'caller_email',
            label: '認証済みユーザーのメールアドレス',
            type: 'string', control_type: 'text',
            optional: false,
            hint: 'Skill の Start workflow trigger の context.user_email をマッピングする内部項目。会話入力や任意のユーザー入力から設定しない。' },
          { name: 'target_environment',
            label: '操作対象の環境',
            type: 'string', control_type: 'text',
            optional: true,
            hint: 'dev または prod など、操作対象の環境。空のときは既定の対象の環境。' \
                  '接続の「環境」（どのゲートウェイ・Okta を使うか）とは別の、操作対象の環境です。' },
          { name: 'target_workspace',
            label: '操作対象の workspace',
            type: 'string', control_type: 'text',
            optional: true,
            hint: '操作対象の workspace（例: coincheck-all）。空のときは既定の対象の workspace。' \
                  '操作対象の環境と組で、指定できる対象のどれかに完全一致する必要があります（指定できる組は list_workspaces で確かめられます）。' \
                  '接続の「環境」とは別です。' }
        ]
      end,

      execute: lambda do |_connection, input|
        query = {}
        # 操作対象の環境・workspace。ゲートウェイのクエリ名は `environment`・`workspace`。値はそのまま送る（検証はゲートウェイ側）。
        query[:environment] = input['target_environment'] if input['target_environment'].present?
        query[:workspace] = input['target_workspace'] if input['target_workspace'].present?
        call(:call_api, 'get', 'skill-project-list', query, nil)
      end,

      output_fields: lambda do |_object_definitions|
        [
          { name: 'allowed', label: 'Allowed',
            type: 'boolean', control_type: 'checkbox',
            parse_output: 'boolean_conversion',
            optional: false,
            hint: '権限が確認でき、一覧を取得できたときだけ true。' },
          { name: 'reason', label: 'Reason',
            type: 'string', control_type: 'text', optional: true,
            hint: 'allowed が false のときの固定の文言。' },
          { name: 'count', label: 'Count',
            type: 'integer', control_type: 'integer',
            parse_output: 'integer_conversion', optional: true,
            hint: '返した件数。' },
          { name: 'truncated', label: 'Truncated',
            type: 'boolean', control_type: 'checkbox',
            parse_output: 'boolean_conversion', optional: true,
            hint: '一覧が不完全な可能性があるとき true。' },
          { name: 'items_json', label: 'Items JSON',
            type: 'string', control_type: 'text', optional: true,
            hint: 'プロジェクトの一覧（JSON 配列の文字列。各要素のキー: id, name, parent_id, is_project, project_id。' \
                  'project_id を、Folder List・Recipe List・Connection List の project_id に指定できる）。' },
          { name: 'environment', label: 'Environment',
            type: 'string', control_type: 'text', optional: true,
            hint: '実際に使われた操作対象の環境（ゲートウェイの応答のまま。入力値ではない）。拒否・結果不明などで応答に無いときは空。' },
          { name: 'workspace', label: 'Workspace',
            type: 'string', control_type: 'text', optional: true,
            hint: '実際に使われた操作対象の workspace（ゲートウェイの応答のまま。入力値ではない）。拒否・結果不明などで応答に無いときは空。' }
        ]
      end,

      sample_output: lambda do |_connection, _input|
        {
          allowed: true,
          environment: 'dev',
          workspace: 'coincheck-all',
          count: 1,
          truncated: false,
          items_json: '[{"id":7654321,"name":"Example project","parent_id":null,"is_project":true,"project_id":1234567}]'
        }
      end
    },

    # GET api/mcp-server-user-group-list（hq-admin のエンドポイント。読み取り専用。ADR-0023 T6）。
    # 入力: handle（必須。MCP サーバーの handle。ゲートはこのサーバーが属するプロジェクトで見る）、limit・page・target_environment・target_workspace（任意）。
    # すべて文字列。加工・検証はしない（形の検査・権限の判定はエンドポイント側）。任意項目は、指定されたもの（`present?`）だけをクエリに載せる
    # （未指定・空文字・空白だけは載せない）。target_* は、クエリでは `environment`・`workspace` として送る（list_resources と同じ。空のときはゲートウェイが既定の対象で補う）。
    # 出力: 応答の本文（HTTP 200）の項目。許可された場合は allowed=true＋items_json（JSON 配列の文字列。各要素は id・name だけ）＋count＋truncated、
    # 拒否・取得失敗の場合は allowed=false＋reason だけ。そのまま返す（items_json を配列にしない）。メンバー・メールは返らない。
    # environment・workspace は、ゲートウェイの応答のまま（入力値で埋めない）。
    # 失敗は call_api の固定文言（上流の本文を含めない）。`retry_on_*` は書かない（再送しない方針）。
    list_mcp_user_groups: {
      title: 'MCP サーバーのユーザーグループの一覧を取得',
      subtitle: 'MCP サーバーの handle を指定して、割り当てできる IdP ユーザーグループ（ID と名前）を取得（読み取り専用）',
      description: lambda do |_input, _picklist_label|
        '呼び出し元本人の Workato 権限（その MCP サーバーが属するプロジェクトのエンドユーザーのアクセスの管理）を確認したうえで、<span class="provider">IdP ユーザーグループ</span> の一覧（ID と名前だけ）を取得します' \
        '（読み取り専用。Assign／Remove の前段として使う。メンバー・メールアドレスは返さない）。' \
        '操作対象は target_workspace（workspace）と target_environment（環境）で指定します（空のときは既定の対象）。'
      end,
      help: {
        body: '権限が確認できない場合・サーバーが見つからない場合・一覧を取得できなかった場合は、allowed が false で、reason に固定の文言が入ります（エラーにはなりません）。' \
              'items_json は JSON 配列の文字列で、各要素は id と name だけです。truncated が true のときは、page を増やして続きを取得できます。' \
              '認可の有効期限切れ・通信の失敗などは、固定文言のエラーになります。' \
              'target_workspace・target_environment は、操作対象の workspace と環境です（空のときは既定の対象。指定できる組は list_workspaces で確かめられます）。' \
              '接続の「環境」（どのゲートウェイ・Okta を使うか）とは別です。出力の workspace・environment は、実際に使われた対象です（拒否などでは空になることがあります）。'
      },

      input_fields: lambda do |_object_definitions|
        [
          { name: 'caller_email',
            label: '認証済みユーザーのメールアドレス',
            type: 'string', control_type: 'text',
            optional: false,
            hint: 'Skill の Start workflow trigger の context.user_email をマッピングする内部項目。会話入力や任意のユーザー入力から設定しない。' },
          { name: 'handle',
            label: 'MCP サーバーの handle',
            type: 'string', control_type: 'text',
            optional: false,
            hint: '対象の MCP サーバーの handle（必須。英数字・_・-、64 文字まで）。ゲートは、このサーバーが属するプロジェクトの権限を見る（グループの一覧は、追加・削除の前段としてだけ使う）。' },
          { name: 'limit',
            label: '最大件数',
            type: 'string', control_type: 'text',
            optional: true,
            hint: '1 ページの件数（任意。1〜50、既定 50）。文字列で指定します。' },
          { name: 'page',
            label: 'ページ番号',
            type: 'string', control_type: 'text',
            optional: true,
            hint: 'ページ番号（任意。1 以上、既定 1）。文字列で指定します。' },
          { name: 'target_environment',
            label: '操作対象の環境',
            type: 'string', control_type: 'text',
            optional: true,
            hint: 'dev または prod など、操作対象の環境。空のときは既定の対象の環境。' \
                  '接続の「環境」（どのゲートウェイ・Okta を使うか）とは別の、操作対象の環境です。' },
          { name: 'target_workspace',
            label: '操作対象の workspace',
            type: 'string', control_type: 'text',
            optional: true,
            hint: '操作対象の workspace（例: coincheck-all）。空のときは既定の対象の workspace。' \
                  '操作対象の環境と組で、指定できる対象のどれかに完全一致する必要があります（指定できる組は list_workspaces で確かめられます）。' \
                  '接続の「環境」とは別です。' }
        ]
      end,

      execute: lambda do |_connection, input|
        query = { handle: input['handle'] }
        %w[limit page].each do |key|
          query[key.to_sym] = input[key] if input[key].present?
        end
        # 操作対象の環境・workspace。ゲートウェイのクエリ名は `environment`・`workspace`。値はそのまま送る（検証はゲートウェイ側）。
        query[:environment] = input['target_environment'] if input['target_environment'].present?
        query[:workspace] = input['target_workspace'] if input['target_workspace'].present?
        call(:call_api, 'get', 'skill-mcp-server-user-group-list', query, nil)
      end,

      output_fields: lambda do |_object_definitions|
        [
          { name: 'allowed', label: 'Allowed',
            type: 'boolean', control_type: 'checkbox',
            parse_output: 'boolean_conversion',
            optional: false,
            hint: '権限が確認でき、一覧を取得できたときだけ true。' },
          { name: 'reason', label: 'Reason',
            type: 'string', control_type: 'text', optional: true,
            hint: 'allowed が false のときの固定の文言。' },
          { name: 'items_json', label: 'Items JSON',
            type: 'string', control_type: 'text', optional: true,
            hint: 'IdP ユーザーグループの一覧（JSON 配列の文字列）。各要素のキー: id, name。メンバー・メールアドレスは返らない。' },
          { name: 'count', label: 'Count',
            type: 'integer', control_type: 'integer',
            parse_output: 'integer_conversion', optional: true,
            hint: '返した件数。' },
          { name: 'truncated', label: 'Truncated',
            type: 'boolean', control_type: 'checkbox',
            parse_output: 'boolean_conversion', optional: true,
            hint: '件数が最大件数に達したとき true（続きがある可能性。page を増やして取得できる）。' },
          { name: 'environment', label: 'Environment',
            type: 'string', control_type: 'text', optional: true,
            hint: '実際に使われた操作対象の環境（ゲートウェイの応答のまま。入力値ではない）。拒否・結果不明などで応答に無いときは空。' },
          { name: 'workspace', label: 'Workspace',
            type: 'string', control_type: 'text', optional: true,
            hint: '実際に使われた操作対象の workspace（ゲートウェイの応答のまま。入力値ではない）。拒否・結果不明などで応答に無いときは空。' }
        ]
      end,

      sample_output: lambda do |_connection, _input|
        {
          allowed: true,
          environment: 'dev',
          workspace: 'coincheck-all',
          count: 2,
          truncated: false,
          items_json: '[{"id":"example_group_id_1","name":"Example group A"},{"id":"example_group_id_2","name":"Example group B"}]'
        }
      end
    },

    # POST api/recipe-start（hq-admin のエンドポイント。**状態変更**: 操作対象のレシピを開始する）。
    # 入力: recipe_id（必須。正の整数を文字列で）、target_environment・target_workspace（任意。操作対象。ADR-0018）。
    # 形式の検証・権限の判定はエンドポイント側。ここでは加工も検証もしない。
    # 本文（JSON）: { recipe_id } と、指定された（`present?`）target_* だけを `environment`・`workspace` として足す（空・nil・空白だけは載せない）。
    # 型は、エンドポイントの request（string）に揃える。
    # 出力: 応答の本文（HTTP 200）の項目。allowed=true でも成功とは限らない（権限確認を通っただけ。verified=false か、
    # reason に「結果不明」とある場合は、結果不明）。拒否・不存在・確認失敗は allowed=false＋reason。本文はそのまま返す。
    # 【再送しない】`retry_on_*` は書かない。どんな失敗でも POST は 1 回だけ（ファイル先頭の説明を参照）。
    start_recipe: {
      title: 'レシピを開始',
      subtitle: 'レシピ ID と操作対象を指定して、レシピを開始（状態変更）',
      description: lambda do |_input, _picklist_label|
        '呼び出し元本人の Workato 権限を確認したうえで、指定したレシピを <span class="provider">開始</span> します（状態変更。操作対象は target_workspace・target_environment で指定）。'
      end,
      help: {
        body: '権限が確認できない場合・レシピが存在しない場合は、allowed が false で、reason に固定の文言が入ります（エラーにはなりません）。' \
              'allowed が true でも、verified が false の場合や reason に「結果不明」とある場合は、結果不明です。自動で再送せず、先にレシピの状態を確認してください。' \
              '認可の有効期限切れ・通信の失敗などは、固定文言のエラーになります。このアクションは、失敗しても再送しません（結果不明として、状態を確認してください）。'
      },

      input_fields: lambda do |_object_definitions|
        [
          { name: 'caller_email',
            label: '認証済みユーザーのメールアドレス',
            type: 'string', control_type: 'text',
            optional: false,
            hint: 'Skill の Start workflow trigger の context.user_email をマッピングする内部項目。会話入力や任意のユーザー入力から設定しない。' },
          { name: 'recipe_id',
            label: 'レシピ ID',
            type: 'string', control_type: 'text',
            optional: false,
            hint: '開始するレシピの ID（正の整数を文字列で。target_workspace・target_environment で指定した対象のレシピ）。' },
          { name: 'target_environment',
            label: '操作対象の環境',
            type: 'string', control_type: 'text',
            optional: true,
            hint: '操作対象（開始するレシピがある対象）の環境（例: dev）。操作対象の workspace と組で指定します（指定できる組は list_workspaces で確かめられます）。' \
                  '空のとき、ゲートウェイは既定の対象で補わず拒否します。接続の「環境」（どのゲートウェイ・Okta を使うか）とは別の、操作対象の環境です。' },
          { name: 'target_workspace',
            label: '操作対象の workspace',
            type: 'string', control_type: 'text',
            optional: true,
            hint: '操作対象（開始するレシピがある対象）の workspace（list_workspaces で返る workspace のラベル）。操作対象の環境と組で、指定できる対象のどれかに完全一致する必要があります。' \
                  '空のとき、ゲートウェイは既定の対象で補わず拒否します。接続の「環境」とは別です。' }
        ]
      end,

      execute: lambda do |_connection, input|
        body = { recipe_id: input['recipe_id'] }
        # 操作対象。ゲートウェイの本文のキー名は `environment`・`workspace`。指定されたものだけ、値はそのまま送る（検証はゲートウェイ側）。
        body[:environment] = input['target_environment'] if input['target_environment'].present?
        body[:workspace] = input['target_workspace'] if input['target_workspace'].present?
        call(:call_api, 'post', 'skill-recipe-start', nil, body)
      end,

      output_fields: lambda do |_object_definitions|
        [
          { name: 'allowed', label: 'Allowed',
            type: 'boolean', control_type: 'checkbox',
            parse_output: 'boolean_conversion',
            optional: false,
            hint: '権限確認を通ったときだけ true（成功を意味しない。verified と reason を確認する）。' },
          { name: 'reason', label: 'Reason',
            type: 'string', control_type: 'text', optional: true,
            hint: 'allowed が false のとき、または結果不明のときの文言（「結果不明」とある場合は、自動で再送せず状態を確認する）。' },
          { name: 'verified', label: 'Verified',
            type: 'boolean', control_type: 'checkbox',
            parse_output: 'boolean_conversion', optional: true,
            hint: '開始後の再読み取りで、レシピが実行中だと確認できたときだけ true。false は結果不明。' },
          { name: 'running', label: 'Running',
            type: 'boolean', control_type: 'checkbox',
            parse_output: 'boolean_conversion', optional: true,
            hint: '操作後の実行状態（再読み取りの結果。取得できなかった場合は空）。' },
          { name: 'note', label: 'Note', type: 'string', control_type: 'text', optional: true },
          { name: 'environment', label: 'Environment',
            type: 'string', control_type: 'text', optional: true,
            hint: '実際に使われた操作対象の環境（ゲートウェイの応答のまま。入力値ではない）。許可のとき（失敗・結果不明・例外を含む）に返ります。権限確認での拒否では空です。' },
          { name: 'workspace', label: 'Workspace',
            type: 'string', control_type: 'text', optional: true,
            hint: '実際に使われた操作対象の workspace（ゲートウェイの応答のまま。入力値ではない）。許可のとき（失敗・結果不明・例外を含む）に返ります。権限確認での拒否では空です。' }
        ]
      end,

      sample_output: lambda do |_connection, _input|
        {
          allowed: true,
          environment: 'dev',
          workspace: 'default',
          verified: true,
          running: true,
          note: 'ok'
        }
      end
    },

    # POST api/recipe-stop（hq-admin のエンドポイント。**状態変更**: 操作対象のレシピを停止する）。
    # 入出力・再送しない契約は start_recipe と同じ（verified は、停止後の再読み取りで実行中でないと確認できたとき true。
    # 操作対象 target_environment・target_workspace の扱いも同じ）。
    # 本文（JSON）: { recipe_id } と、指定された target_* だけ（`environment`・`workspace`）。型は、エンドポイントの request（string）に揃える。`retry_on_*` は書かない。
    stop_recipe: {
      title: 'レシピを停止',
      subtitle: 'レシピ ID と操作対象を指定して、レシピを停止（状態変更）',
      description: lambda do |_input, _picklist_label|
        '呼び出し元本人の Workato 権限を確認したうえで、指定したレシピを <span class="provider">停止</span> します（状態変更。操作対象は target_workspace・target_environment で指定）。'
      end,
      help: {
        body: '権限が確認できない場合・レシピが存在しない場合は、allowed が false で、reason に固定の文言が入ります（エラーにはなりません）。' \
              'allowed が true でも、verified が false の場合や reason に「結果不明」とある場合は、結果不明です。自動で再送せず、先にレシピの状態を確認してください。' \
              '認可の有効期限切れ・通信の失敗などは、固定文言のエラーになります。このアクションは、失敗しても再送しません（結果不明として、状態を確認してください）。'
      },

      input_fields: lambda do |_object_definitions|
        [
          { name: 'caller_email',
            label: '認証済みユーザーのメールアドレス',
            type: 'string', control_type: 'text',
            optional: false,
            hint: 'Skill の Start workflow trigger の context.user_email をマッピングする内部項目。会話入力や任意のユーザー入力から設定しない。' },
          { name: 'recipe_id',
            label: 'レシピ ID',
            type: 'string', control_type: 'text',
            optional: false,
            hint: '停止するレシピの ID（正の整数を文字列で。target_workspace・target_environment で指定した対象のレシピ）。' },
          { name: 'target_environment',
            label: '操作対象の環境',
            type: 'string', control_type: 'text',
            optional: true,
            hint: '操作対象（停止するレシピがある対象）の環境（例: dev）。操作対象の workspace と組で指定します（指定できる組は list_workspaces で確かめられます）。' \
                  '空のとき、ゲートウェイは既定の対象で補わず拒否します。接続の「環境」（どのゲートウェイ・Okta を使うか）とは別の、操作対象の環境です。' },
          { name: 'target_workspace',
            label: '操作対象の workspace',
            type: 'string', control_type: 'text',
            optional: true,
            hint: '操作対象（停止するレシピがある対象）の workspace（list_workspaces で返る workspace のラベル）。操作対象の環境と組で、指定できる対象のどれかに完全一致する必要があります。' \
                  '空のとき、ゲートウェイは既定の対象で補わず拒否します。接続の「環境」とは別です。' }
        ]
      end,

      execute: lambda do |_connection, input|
        body = { recipe_id: input['recipe_id'] }
        # 操作対象。ゲートウェイの本文のキー名は `environment`・`workspace`。指定されたものだけ、値はそのまま送る（検証はゲートウェイ側）。
        body[:environment] = input['target_environment'] if input['target_environment'].present?
        body[:workspace] = input['target_workspace'] if input['target_workspace'].present?
        call(:call_api, 'post', 'skill-recipe-stop', nil, body)
      end,

      output_fields: lambda do |_object_definitions|
        [
          { name: 'allowed', label: 'Allowed',
            type: 'boolean', control_type: 'checkbox',
            parse_output: 'boolean_conversion',
            optional: false,
            hint: '権限確認を通ったときだけ true（成功を意味しない。verified と reason を確認する）。' },
          { name: 'reason', label: 'Reason',
            type: 'string', control_type: 'text', optional: true,
            hint: 'allowed が false のとき、または結果不明のときの文言（「結果不明」とある場合は、自動で再送せず状態を確認する）。' },
          { name: 'verified', label: 'Verified',
            type: 'boolean', control_type: 'checkbox',
            parse_output: 'boolean_conversion', optional: true,
            hint: '停止後の再読み取りで、レシピが実行中でないと確認できたときだけ true。false は結果不明。' },
          { name: 'running', label: 'Running',
            type: 'boolean', control_type: 'checkbox',
            parse_output: 'boolean_conversion', optional: true,
            hint: '操作後の実行状態（再読み取りの結果。取得できなかった場合は空）。' },
          { name: 'note', label: 'Note', type: 'string', control_type: 'text', optional: true },
          { name: 'environment', label: 'Environment',
            type: 'string', control_type: 'text', optional: true,
            hint: '実際に使われた操作対象の環境（ゲートウェイの応答のまま。入力値ではない）。許可のとき（失敗・結果不明・例外を含む）に返ります。権限確認での拒否では空です。' },
          { name: 'workspace', label: 'Workspace',
            type: 'string', control_type: 'text', optional: true,
            hint: '実際に使われた操作対象の workspace（ゲートウェイの応答のまま。入力値ではない）。許可のとき（失敗・結果不明・例外を含む）に返ります。権限確認での拒否では空です。' }
        ]
      end,

      sample_output: lambda do |_connection, _input|
        {
          allowed: true,
          environment: 'dev',
          workspace: 'default',
          verified: true,
          running: false,
          note: 'ok'
        }
      end
    },

    # POST api/deploy（hq-admin のエンドポイント。**状態変更**: 起点の対象のプロジェクトを、to_env の環境へデプロイする）。
    # 起点は target_workspace・target_environment（project_id がある対象。Workato の画面の記述では、起点は DEV の環境）、
    # 到達先は to_env（デプロイ先の環境の型。値はそのまま渡す。このコネクタは値を限らない。ADR-0018）。
    # mode=preview は読み取り（実行した場合の呼び出し内容を返すだけ。デプロイは作らない）。mode=run は実デプロイを作る
    # **取り消せない操作**で、同じ run を再送すると重複したデプロイが作られうる。
    # 入力: mode・project_id・to_env（必須。すべて文字列）、description・target_environment・target_workspace（任意）。
    # 値の検証（mode・to_env の許容値など）はエンドポイント側。必須項目は加工せずに本文（JSON）へ載せる。
    # 任意の description・target_* は、指定されたもの（`present?`）だけを本文に載せる（未指定・nil・空文字・空白だけは載せない。
    # `description: ""` を送らない）。target_* は本文の `environment`・`workspace`（起点の対象）。
    # 出力の source_env・target_env は、デプロイの起点・到達先の環境（preview の表示）で、操作対象の入力 target_environment とは別。
    # 出力の environment・workspace は、ゲートウェイが実際に使った起点の対象（応答のまま）。
    # 出力: 応答の本文（HTTP 200）の項目。allowed=true は権限確認を通ったという意味で、成功を意味しない
    # （reason に「結果不明」とある場合は結果不明。mode=run で deployment_id が入っていれば、デプロイが作られている）。本文はそのまま返す。
    # 【再送しない】`retry_on_*` は書かない。どんな失敗でも POST は 1 回だけ（ファイル先頭の説明を参照）。
    deploy: {
      title: 'プロジェクトをデプロイ',
      subtitle: 'プロジェクト ID と起点の対象を指定して、to_env の環境へデプロイ（mode=run は取り消せない）',
      description: lambda do |_input, _picklist_label|
        '呼び出し元本人の Workato 権限を確認したうえで、指定したプロジェクトを <span class="provider">デプロイ</span> します（起点は target_workspace・target_environment、到達先は to_env。mode=run は実際にデプロイを作る取り消せない操作、preview は読み取り）。'
      end,
      help: {
        body: 'mode=preview は、run を実行した場合の呼び出し内容を返すだけで、デプロイは作りません。mode=run は実際にデプロイを作り、取り消せません。' \
              'デプロイの起点は target_workspace・target_environment（project_id がある対象。Workato の画面の記述では、起点は DEV の環境）、到達先は to_env です。' \
              'ゲートウェイは、起点のプロジェクトでの呼び出し元本人のデプロイの権限を確認します。到達先の環境の権限は、本人の権限としては確かめず、API クライアントのロールと Workato が判定します。' \
              '起点のプロジェクトの権限が確認できない場合・プロジェクトが存在しない場合（この 2 つは区別できません）は、allowed が false で、reason に固定の文言が入ります（エラーにはなりません）。' \
              'allowed が true でも成功とは限りません。reason に「結果不明」とある場合は、自動で再送せず、先にデプロイの一覧・状態を確認してください（デプロイが作られている可能性があります）。' \
              '認可の有効期限切れ・通信の失敗などは、固定文言のエラーになります。このアクションは、失敗しても再送しません（結果不明として、デプロイの一覧・状態を確認してください）。'
      },

      input_fields: lambda do |_object_definitions|
        [
          { name: 'caller_email',
            label: '認証済みユーザーのメールアドレス',
            type: 'string', control_type: 'text',
            optional: false,
            hint: 'Skill の Start workflow trigger の context.user_email をマッピングする内部項目。会話入力や任意のユーザー入力から設定しない。' },
          { name: 'mode',
            label: 'モード',
            type: 'string', control_type: 'text',
            optional: false,
            hint: 'preview（実行した場合の呼び出し内容を返すだけ。デプロイは作らない）または run（実際にデプロイを作る。取り消せない）。' },
          { name: 'project_id',
            label: 'プロジェクト ID',
            type: 'string', control_type: 'text',
            optional: false,
            hint: 'デプロイ元（起点）のプロジェクト ID（正の整数を文字列で。target_workspace・target_environment で指定した起点の対象にあるプロジェクト）。' },
          { name: 'to_env',
            label: 'デプロイ先環境',
            type: 'string', control_type: 'text',
            optional: false,
            hint: 'デプロイ先（到達先）の環境の型（例: test）。値はそのまま渡します（このコネクタは限りません）。起点の対象ではありません（それは target_workspace・target_environment）。' },
          { name: 'description',
            label: '説明',
            type: 'string', control_type: 'text',
            optional: true,
            hint: 'デプロイの説明（任意）。指定したときだけ本文に載せます。' },
          { name: 'target_environment',
            label: '操作対象の環境',
            type: 'string', control_type: 'text',
            optional: true,
            hint: 'デプロイの起点（project_id がある対象）の環境（例: dev）。操作対象の workspace と組で指定します（指定できる組は list_workspaces で確かめられます）。' \
                  '空のとき、ゲートウェイは既定の対象で補わず拒否します。接続の「環境」（どのゲートウェイ・Okta を使うか）とは別の、操作対象の環境です。' },
          { name: 'target_workspace',
            label: '操作対象の workspace',
            type: 'string', control_type: 'text',
            optional: true,
            hint: 'デプロイの起点（project_id がある対象）の workspace（list_workspaces で返る workspace のラベル）。操作対象の環境と組で、指定できる対象のどれかに完全一致する必要があります。' \
                  '空のとき、ゲートウェイは既定の対象で補わず拒否します。接続の「環境」とは別です。' }
        ]
      end,

      execute: lambda do |_connection, input|
        body = { mode: input['mode'], project_id: input['project_id'], to_env: input['to_env'] }
        body[:description] = input['description'] if input['description'].present?
        # 操作対象。ゲートウェイの本文のキー名は `environment`・`workspace`。指定されたものだけ、値はそのまま送る（検証はゲートウェイ側）。
        body[:environment] = input['target_environment'] if input['target_environment'].present?
        body[:workspace] = input['target_workspace'] if input['target_workspace'].present?
        call(:call_api, 'post', 'skill-deploy', nil, body)
      end,

      output_fields: lambda do |_object_definitions|
        [
          { name: 'allowed', label: 'Allowed',
            type: 'boolean', control_type: 'checkbox',
            parse_output: 'boolean_conversion',
            optional: false,
            hint: '権限確認を通ったときだけ true（成功を意味しない。reason に「結果不明」が無いこと、mode=run なら deployment_id が入っていることを確認する）。' },
          { name: 'reason', label: 'Reason',
            type: 'string', control_type: 'text', optional: true,
            hint: 'allowed が false のとき、または結果不明のときの文言（「結果不明」とある場合は、自動で再送せずデプロイの一覧・状態を確認する）。' },
          { name: 'mode', label: 'Mode', type: 'string', control_type: 'text', optional: true },
          { name: 'deployment_id', label: 'Deployment ID',
            type: 'integer', control_type: 'integer',
            parse_output: 'integer_conversion', optional: true,
            hint: 'mode=run のとき、作られたデプロイの ID。' },
          { name: 'state', label: 'State', type: 'string', control_type: 'text', optional: true },
          { name: 'detailed_state', label: 'Detailed state', type: 'string', control_type: 'text', optional: true },
          { name: 'source_env', label: 'Source env', type: 'string', control_type: 'text', optional: true },
          { name: 'target_env', label: 'Target env', type: 'string', control_type: 'text', optional: true },
          { name: 'would_call_path', label: 'Would call path',
            type: 'string', control_type: 'text', optional: true,
            hint: 'mode=preview のとき、run を実行した場合に呼び出されるパス。' },
          { name: 'notes', label: 'Notes', type: 'string', control_type: 'text', optional: true },
          { name: 'environment', label: 'Environment',
            type: 'string', control_type: 'text', optional: true,
            hint: '実際に使われた操作対象の環境（ゲートウェイの応答のまま。入力値ではない）。許可のとき（失敗・結果不明・例外を含む）に返ります。権限確認での拒否では空です。' },
          { name: 'workspace', label: 'Workspace',
            type: 'string', control_type: 'text', optional: true,
            hint: '実際に使われた操作対象の workspace（ゲートウェイの応答のまま。入力値ではない）。許可のとき（失敗・結果不明・例外を含む）に返ります。権限確認での拒否では空です。' }
        ]
      end,

      sample_output: lambda do |_connection, _input|
        {
          allowed: true,
          reason: 'ok',
          environment: 'dev',
          workspace: 'default',
          mode: 'run',
          deployment_id: 123_456,
          state: 'pending',
          detailed_state: 'pending',
          target_env: 'test'
        }
      end
    },

    # POST api/recipe-force-run（hq-admin のエンドポイント。**状態変更・非冪等**: 操作対象の、稼働中の Scheduler
    # レシピを、1 回だけ強制実行する。ADR-0012・ADR-0018）。受理されるたびに 1 回分のジョブができ、そのレシピの副作用
    # （メール・Slack・データ更新など）も起きる。同じ呼び出しを 2 回送ると、2 回実行される。
    # 入力: recipe_id（必須。正の整数を文字列で）、target_environment・target_workspace（任意。操作対象。ADR-0018）。
    # 形式の検証・権限の判定・所有権の確認はエンドポイント側。ここでは加工も検証もしない。
    # 本文（JSON）: { recipe_id } と、指定された（`present?`）target_* だけを `environment`・`workspace` として足す。
    # 型は、エンドポイントの request（string）に揃える。クエリは使わない。
    # 出力: 応答の本文（HTTP 200）の項目。`allowed` は無い（他の更新系と違う）。結果は `outcome` で運ぶ:
    #   accepted     = 実行が受理された（job_handles に、できたジョブのハンドルが入る）。
    #   not_executed = POST を送る前に止まった（入力不正・権限なし・レシピが無い・稼働中でない など。実行されていない）。
    #   unknown      = POST を送った後に、結果が確認できなかった（実行されている可能性がある）。
    # 権限確認が許可した返り（accepted・unknown・許可のあとに実行前で止まった not_executed を含む）には、ほかに環境・workspace
    # （environment・workspace。ゲートウェイが実際に使った対象）が付く。権限確認での拒否の not_executed には付かない
    # （outcome が同じ not_executed でも、workspace の有無で、拒否か実行前の停止かを区別できる）。
    # 本文はそのまま返す（加工しない。入力値で埋めない）。
    # 【再送しない】`retry_on_*` は書かない。どんな失敗でも POST は 1 回だけ（ファイル先頭の説明を参照）。
    # 401 のときだけ、接続の `refresh_on: [401]` により、トークン更新後に同じ本文で 1 回再送される（処理前の拒否）。
    force_run_recipe: {
      title: 'レシピを強制実行',
      subtitle: 'レシピ ID と操作対象を指定して、Scheduler レシピを 1 回強制実行（状態変更・非冪等）',
      description: lambda do |_input, _picklist_label|
        '呼び出し元本人の Workato 権限を確認したうえで、指定した Scheduler レシピを <span class="provider">1 回強制実行</span> します（状態変更。操作対象は target_workspace・target_environment で指定。非冪等: 受理されるたびに 1 回分のジョブとレシピの副作用が生じる）。'
      end,
      help: {
        body: '対象は、target_workspace・target_environment で指定した操作対象のレシピです。非冪等で、受理されるたびに 1 回分のジョブが作られ、そのレシピの副作用（通知・データ更新など）も起きます。' \
              '同じ呼び出しを 2 回しないでください。' \
              '結果は outcome で返ります。accepted は実行が受理された状態（job_handles にジョブのハンドル）、not_executed は実行前に止まった状態（実行されていない。reason に理由）、' \
              'unknown は実行された可能性がある状態です。outcome が unknown のときは、自動で再実行せず、先にジョブ履歴（ジョブの一覧）を確認してください。' \
              '認可の有効期限切れ（HTTP 401。処理前の拒否）は、接続の再認可が必要です。通信の失敗・タイムアウト・HTTP エラー（5xx など）は固定文言のエラーになり、' \
              '結果不明として扱います（先にジョブ履歴を確認してください）。このアクションは、失敗しても再送しません。'
      },

      input_fields: lambda do |_object_definitions|
        [
          { name: 'caller_email',
            label: '認証済みユーザーのメールアドレス',
            type: 'string', control_type: 'text',
            optional: false,
            hint: 'Skill の Start workflow trigger の context.user_email をマッピングする内部項目。会話入力や任意のユーザー入力から設定しない。' },
          { name: 'recipe_id',
            label: 'レシピ ID',
            type: 'string', control_type: 'text',
            optional: false,
            hint: '強制実行する Scheduler レシピの ID（正の整数を文字列で。target_workspace・target_environment で指定した対象のレシピ）。' },
          { name: 'target_environment',
            label: '操作対象の環境',
            type: 'string', control_type: 'text',
            optional: true,
            hint: '操作対象（強制実行するレシピがある対象）の環境（例: dev）。操作対象の workspace と組で指定します（指定できる組は list_workspaces で確かめられます）。' \
                  '空のとき、ゲートウェイは既定の対象で補わず拒否します。接続の「環境」（どのゲートウェイ・Okta を使うか）とは別の、操作対象の環境です。' },
          { name: 'target_workspace',
            label: '操作対象の workspace',
            type: 'string', control_type: 'text',
            optional: true,
            hint: '操作対象（強制実行するレシピがある対象）の workspace（list_workspaces で返る workspace のラベル）。操作対象の環境と組で、指定できる対象のどれかに完全一致する必要があります。' \
                  '空のとき、ゲートウェイは既定の対象で補わず拒否します。接続の「環境」とは別です。' }
        ]
      end,

      execute: lambda do |_connection, input|
        body = { recipe_id: input['recipe_id'] }
        # 操作対象。ゲートウェイの本文のキー名は `environment`・`workspace`。指定されたものだけ、値はそのまま送る（検証はゲートウェイ側）。
        body[:environment] = input['target_environment'] if input['target_environment'].present?
        body[:workspace] = input['target_workspace'] if input['target_workspace'].present?
        call(:call_api, 'post', 'skill-recipe-force-run', nil, body)
      end,

      output_fields: lambda do |_object_definitions|
        [
          { name: 'outcome', label: 'Outcome',
            type: 'string', control_type: 'text',
            optional: false,
            hint: 'accepted（実行が受理された）| not_executed（実行前に止まった。実行されていない）| unknown（結果不明。実行された可能性がある。自動で再実行せず、ジョブ履歴を先に確認する）。' },
          { name: 'reason', label: 'Reason',
            type: 'string', control_type: 'text', optional: true,
            hint: 'accepted 以外のときの文言（not_executed の理由、または unknown の注意）。' },
          { name: 'job_handles', label: 'Job handles',
            type: 'string', control_type: 'text', optional: true,
            hint: '受理されたときにできたジョブのハンドル（JSON 配列の文字列。例: ["j-example"]）。' },
          { name: 'note', label: 'Note', type: 'string', control_type: 'text', optional: true },
          { name: 'environment', label: 'Environment',
            type: 'string', control_type: 'text', optional: true,
            hint: '実際に使われた操作対象の環境（ゲートウェイの応答のまま。入力値ではない）。許可のとき（失敗・結果不明・例外を含む）に返ります。権限確認での拒否では空です。' },
          { name: 'workspace', label: 'Workspace',
            type: 'string', control_type: 'text', optional: true,
            hint: '実際に使われた操作対象の workspace（ゲートウェイの応答のまま。入力値ではない）。許可のとき（失敗・結果不明・例外を含む）に返ります。権限確認での拒否では空です。' }
        ]
      end,

      sample_output: lambda do |_connection, _input|
        {
          outcome: 'accepted',
          reason: '',
          job_handles: '["j-example"]',
          note: 'ok',
          environment: 'dev',
          workspace: 'default'
        }
      end
    },

    # POST api/mcp-server-user-group-assign（hq-admin のエンドポイント。**状態変更**: MCP サーバーのエンドユーザーのグループ（IdP ユーザーグループ）を追加する。ADR-0023 T6）。
    # 入力: handle・idp_user_group_ids（必須。すべて文字列。idp_user_group_ids はカンマ区切り）、target_environment・target_workspace（任意。操作対象。ADR-0018）。
    # 形式の検証（ID の形・件数）・権限の判定・auth_type の確認はエンドポイント側（とその先の executor）。ここでは加工も検証もしない。
    # 本文（JSON）: { handle, idp_user_group_ids } と、指定された（`present?`）target_* だけを `environment`・`workspace` として足す（空・nil・空白だけは載せない）。
    # 型は、エンドポイントの request（string）に揃える。
    # 出力: 応答の本文（HTTP 200）の項目。allowed=true は権限確認を通ったという意味で、結果は outcome（applied／no_change／not_executed／unknown）・
    # verified・reason が運ぶ。idp_user_group_ids_after は適用後のグループ ID（文字列の配列。最大 50）。拒否・不存在・確認失敗は allowed=false＋reason。本文はそのまま返す。
    # reason に「結果不明」「outcome may be UNKNOWN」があるか verified=false のときは結果不明（自動で再送せず、MCP サーバーの idp_user_group_ids を先に確認する）。
    # mcp_url・トークンは、エンドポイントも返さない（このコネクタも持たない）。
    # 【再送しない】`retry_on_*` は書かない。どんな失敗でも POST は 1 回だけ（ファイル先頭の説明を参照）。
    assign_mcp_user_groups: {
      title: 'MCP サーバーのユーザーグループを追加',
      subtitle: 'MCP サーバーの handle とグループ ID を指定して、エンドユーザーのグループを追加（状態変更）',
      description: lambda do |_input, _picklist_label|
        '呼び出し元本人の Workato 権限（その MCP サーバーが属するプロジェクトのエンドユーザーのアクセスの管理）を確認したうえで、指定した MCP サーバー（auth_type が workato_idp のものだけ）のエンドユーザーのグループを <span class="provider">追加</span> します' \
        '（状態変更。操作対象は target_workspace・target_environment で指定）。'
      end,
      help: {
        body: '権限が確認できない場合・サーバーが見つからない場合は、allowed が false で、reason に固定の文言が入ります（エラーにはなりません）。' \
              'allowed が true のときは、outcome が結果を示します（applied＝変更して確認できた、no_change＝変更の必要が無かった、not_executed＝変更していない、unknown＝結果不明）。' \
              'outcome が unknown のとき、verified が false のとき、reason に「結果不明」「outcome may be UNKNOWN」とあるときは、結果不明です。自動で再送せず、先に MCP サーバーの idp_user_group_ids を確認してください。' \
              '認可の有効期限切れ・通信の失敗などは、固定文言のエラーになります。このアクションは、失敗しても再送しません（結果不明として、状態を確認してください）。' \
              'idp_user_group_ids は、カンマ区切りの文字列で、1〜10 件（各 ID は英数字・_・-、64 文字まで）。ID は list_mcp_user_groups で確かめられます。'
      },

      input_fields: lambda do |_object_definitions|
        [
          { name: 'caller_email',
            label: '認証済みユーザーのメールアドレス',
            type: 'string', control_type: 'text',
            optional: false,
            hint: 'Skill の Start workflow trigger の context.user_email をマッピングする内部項目。会話入力や任意のユーザー入力から設定しない。' },
          { name: 'handle',
            label: 'MCP サーバーの handle',
            type: 'string', control_type: 'text',
            optional: false,
            hint: '対象の MCP サーバーの handle（必須。英数字・_・-、64 文字まで。target_workspace・target_environment で指定した対象のサーバー）。' },
          { name: 'idp_user_group_ids',
            label: 'IdP ユーザーグループの ID',
            type: 'string', control_type: 'text',
            optional: false,
            hint: '追加するIdP ユーザーグループの ID（必須。カンマ区切りの文字列。1〜10 件。各 ID は英数字・_・-、64 文字まで。ID は list_mcp_user_groups で確かめる）。' },
          { name: 'target_environment',
            label: '操作対象の環境',
            type: 'string', control_type: 'text',
            optional: true,
            hint: '操作対象（MCP サーバーがある対象）の環境（例: dev）。操作対象の workspace と組で指定します（指定できる組は list_workspaces で確かめられます）。' \
                  '空のとき、ゲートウェイは既定の対象で補わず拒否します。接続の「環境」（どのゲートウェイ・Okta を使うか）とは別の、操作対象の環境です。' },
          { name: 'target_workspace',
            label: '操作対象の workspace',
            type: 'string', control_type: 'text',
            optional: true,
            hint: '操作対象（MCP サーバーがある対象）の workspace（list_workspaces で返る workspace のラベル）。操作対象の環境と組で、指定できる対象のどれかに完全一致する必要があります。' \
                  '空のとき、ゲートウェイは既定の対象で補わず拒否します。接続の「環境」とは別です。' }
        ]
      end,

      execute: lambda do |_connection, input|
        body = { handle: input['handle'], idp_user_group_ids: input['idp_user_group_ids'] }
        # 操作対象。ゲートウェイの本文のキー名は `environment`・`workspace`。指定されたものだけ、値はそのまま送る（検証はゲートウェイ側）。
        body[:environment] = input['target_environment'] if input['target_environment'].present?
        body[:workspace] = input['target_workspace'] if input['target_workspace'].present?
        call(:call_api, 'post', 'skill-mcp-server-user-group-assign', nil, body)
      end,

      output_fields: lambda do |_object_definitions|
        [
          { name: 'allowed', label: 'Allowed',
            type: 'boolean', control_type: 'checkbox',
            parse_output: 'boolean_conversion',
            optional: false,
            hint: '権限確認を通ったときだけ true（成功を意味しない。outcome・verified・reason を確認する）。' },
          { name: 'reason', label: 'Reason',
            type: 'string', control_type: 'text', optional: true,
            hint: 'allowed が false のとき、変更されなかったとき、または結果不明のときの文言（「結果不明」「outcome may be UNKNOWN」とある場合は、自動で再送せず状態を確認する）。' },
          { name: 'outcome', label: 'Outcome',
            type: 'string', control_type: 'text', optional: true,
            hint: '結果。applied（変更して確認できた）／no_change（変更の必要が無かった）／not_executed（変更していない）／unknown（結果不明。自動で再送しない）。' },
          { name: 'verified', label: 'Verified',
            type: 'boolean', control_type: 'checkbox',
            parse_output: 'boolean_conversion', optional: true,
            hint: '操作後の再読み取りで、期待どおりの状態だと確認できたときだけ true。false は結果不明。' },
          { name: 'idp_user_group_ids_after', label: 'IdP user group IDs after',
            type: 'array', of: 'string', control_type: 'text', optional: true,
            hint: '操作後の、MCP サーバーのエンドユーザーのグループの ID（文字列の配列。最大 50。取得できなかったときは空）。' },
          { name: 'environment', label: 'Environment',
            type: 'string', control_type: 'text', optional: true,
            hint: '実際に使われた操作対象の環境（ゲートウェイの応答のまま。入力値ではない）。許可のとき（失敗・結果不明・例外を含む）に返ります。権限確認での拒否では空です。' },
          { name: 'workspace', label: 'Workspace',
            type: 'string', control_type: 'text', optional: true,
            hint: '実際に使われた操作対象の workspace（ゲートウェイの応答のまま。入力値ではない）。許可のとき（失敗・結果不明・例外を含む）に返ります。権限確認での拒否では空です。' }
        ]
      end,

      sample_output: lambda do |_connection, _input|
        {
          allowed: true,
          environment: 'dev',
          workspace: 'default',
          outcome: 'applied',
          verified: true,
          idp_user_group_ids_after: %w[example_group_id_1 example_group_id_2]
        }
      end
    },

    # POST api/mcp-server-user-group-remove（hq-admin のエンドポイント。**状態変更**: MCP サーバーのエンドユーザーのグループ（IdP ユーザーグループ）を削除する。ADR-0023 T6）。
    # 入力: handle・idp_user_group_ids（必須。すべて文字列。idp_user_group_ids はカンマ区切り）、target_environment・target_workspace（任意。操作対象。ADR-0018）。
    # 形式の検証（ID の形・件数）・権限の判定・auth_type の確認はエンドポイント側（とその先の executor）。ここでは加工も検証もしない。
    # 本文（JSON）: { handle, idp_user_group_ids } と、指定された（`present?`）target_* だけを `environment`・`workspace` として足す（空・nil・空白だけは載せない）。
    # 型は、エンドポイントの request（string）に揃える。
    # 出力: 応答の本文（HTTP 200）の項目。allowed=true は権限確認を通ったという意味で、結果は outcome（applied／no_change／not_executed／unknown）・
    # verified・reason が運ぶ。idp_user_group_ids_after は適用後のグループ ID（文字列の配列。最大 50）。拒否・不存在・確認失敗は allowed=false＋reason。本文はそのまま返す。
    # reason に「結果不明」「outcome may be UNKNOWN」があるか verified=false のときは結果不明（自動で再送せず、MCP サーバーの idp_user_group_ids を先に確認する）。
    # mcp_url・トークンは、エンドポイントも返さない（このコネクタも持たない）。
    # 【再送しない】`retry_on_*` は書かない。どんな失敗でも POST は 1 回だけ（ファイル先頭の説明を参照）。
    remove_mcp_user_groups: {
      title: 'MCP サーバーのユーザーグループを削除',
      subtitle: 'MCP サーバーの handle とグループ ID を指定して、エンドユーザーのグループを削除（状態変更）',
      description: lambda do |_input, _picklist_label|
        '呼び出し元本人の Workato 権限（その MCP サーバーが属するプロジェクトのエンドユーザーのアクセスの管理）を確認したうえで、指定した MCP サーバー（auth_type が workato_idp のものだけ）のエンドユーザーのグループを <span class="provider">削除</span> します' \
        '（状態変更。操作対象は target_workspace・target_environment で指定）。'
      end,
      help: {
        body: '権限が確認できない場合・サーバーが見つからない場合は、allowed が false で、reason に固定の文言が入ります（エラーにはなりません）。' \
              'allowed が true のときは、outcome が結果を示します（applied＝変更して確認できた、no_change＝変更の必要が無かった、not_executed＝変更していない、unknown＝結果不明）。' \
              'outcome が unknown のとき、verified が false のとき、reason に「結果不明」「outcome may be UNKNOWN」とあるときは、結果不明です。自動で再送せず、先に MCP サーバーの idp_user_group_ids を確認してください。' \
              '認可の有効期限切れ・通信の失敗などは、固定文言のエラーになります。このアクションは、失敗しても再送しません（結果不明として、状態を確認してください）。' \
              'idp_user_group_ids は、カンマ区切りの文字列で、1〜10 件（各 ID は英数字・_・-、64 文字まで）。ID は list_mcp_user_groups で確かめられます。'
      },

      input_fields: lambda do |_object_definitions|
        [
          { name: 'caller_email',
            label: '認証済みユーザーのメールアドレス',
            type: 'string', control_type: 'text',
            optional: false,
            hint: 'Skill の Start workflow trigger の context.user_email をマッピングする内部項目。会話入力や任意のユーザー入力から設定しない。' },
          { name: 'handle',
            label: 'MCP サーバーの handle',
            type: 'string', control_type: 'text',
            optional: false,
            hint: '対象の MCP サーバーの handle（必須。英数字・_・-、64 文字まで。target_workspace・target_environment で指定した対象のサーバー）。' },
          { name: 'idp_user_group_ids',
            label: 'IdP ユーザーグループの ID',
            type: 'string', control_type: 'text',
            optional: false,
            hint: '削除するIdP ユーザーグループの ID（必須。カンマ区切りの文字列。1〜10 件。各 ID は英数字・_・-、64 文字まで。ID は list_mcp_user_groups で確かめる）。' },
          { name: 'target_environment',
            label: '操作対象の環境',
            type: 'string', control_type: 'text',
            optional: true,
            hint: '操作対象（MCP サーバーがある対象）の環境（例: dev）。操作対象の workspace と組で指定します（指定できる組は list_workspaces で確かめられます）。' \
                  '空のとき、ゲートウェイは既定の対象で補わず拒否します。接続の「環境」（どのゲートウェイ・Okta を使うか）とは別の、操作対象の環境です。' },
          { name: 'target_workspace',
            label: '操作対象の workspace',
            type: 'string', control_type: 'text',
            optional: true,
            hint: '操作対象（MCP サーバーがある対象）の workspace（list_workspaces で返る workspace のラベル）。操作対象の環境と組で、指定できる対象のどれかに完全一致する必要があります。' \
                  '空のとき、ゲートウェイは既定の対象で補わず拒否します。接続の「環境」とは別です。' }
        ]
      end,

      execute: lambda do |_connection, input|
        body = { handle: input['handle'], idp_user_group_ids: input['idp_user_group_ids'] }
        # 操作対象。ゲートウェイの本文のキー名は `environment`・`workspace`。指定されたものだけ、値はそのまま送る（検証はゲートウェイ側）。
        body[:environment] = input['target_environment'] if input['target_environment'].present?
        body[:workspace] = input['target_workspace'] if input['target_workspace'].present?
        call(:call_api, 'post', 'skill-mcp-server-user-group-remove', nil, body)
      end,

      output_fields: lambda do |_object_definitions|
        [
          { name: 'allowed', label: 'Allowed',
            type: 'boolean', control_type: 'checkbox',
            parse_output: 'boolean_conversion',
            optional: false,
            hint: '権限確認を通ったときだけ true（成功を意味しない。outcome・verified・reason を確認する）。' },
          { name: 'reason', label: 'Reason',
            type: 'string', control_type: 'text', optional: true,
            hint: 'allowed が false のとき、変更されなかったとき、または結果不明のときの文言（「結果不明」「outcome may be UNKNOWN」とある場合は、自動で再送せず状態を確認する）。' },
          { name: 'outcome', label: 'Outcome',
            type: 'string', control_type: 'text', optional: true,
            hint: '結果。applied（変更して確認できた）／no_change（変更の必要が無かった）／not_executed（変更していない）／unknown（結果不明。自動で再送しない）。' },
          { name: 'verified', label: 'Verified',
            type: 'boolean', control_type: 'checkbox',
            parse_output: 'boolean_conversion', optional: true,
            hint: '操作後の再読み取りで、期待どおりの状態だと確認できたときだけ true。false は結果不明。' },
          { name: 'idp_user_group_ids_after', label: 'IdP user group IDs after',
            type: 'array', of: 'string', control_type: 'text', optional: true,
            hint: '操作後の、MCP サーバーのエンドユーザーのグループの ID（文字列の配列。最大 50。取得できなかったときは空）。' },
          { name: 'environment', label: 'Environment',
            type: 'string', control_type: 'text', optional: true,
            hint: '実際に使われた操作対象の環境（ゲートウェイの応答のまま。入力値ではない）。許可のとき（失敗・結果不明・例外を含む）に返ります。権限確認での拒否では空です。' },
          { name: 'workspace', label: 'Workspace',
            type: 'string', control_type: 'text', optional: true,
            hint: '実際に使われた操作対象の workspace（ゲートウェイの応答のまま。入力値ではない）。許可のとき（失敗・結果不明・例外を含む）に返ります。権限確認での拒否では空です。' }
        ]
      end,

      sample_output: lambda do |_connection, _input|
        {
          allowed: true,
          environment: 'dev',
          workspace: 'default',
          outcome: 'applied',
          verified: true,
          idp_user_group_ids_after: %w[example_group_id_1 example_group_id_2]
        }
      end
    },

    # POST api/oauth-profile-create（hq-admin のエンドポイント。**状態変更・非冪等・秘密を運ぶ**: 操作対象の workspace に
    # カスタム OAuth プロファイルを作成する）。同じ内容を再送すると、重複して作成されうる。
    # 入力: name・provider・client_id・client_secret（必須。すべて文字列）、token・target_environment・target_workspace
    # （任意。token は Slack 専用。target_* は操作対象。ADR-0018）。
    # **client_secret・token は機密**。値の検証はエンドポイント側。必須項目は加工せずに本文（JSON）へ載せる。
    # 任意の token・target_* は、指定されたもの（`present?`）だけを本文に載せる（未指定・nil・空文字・空白だけは、キーごと載せない。
    # target_* は `environment`・`workspace`）。
    # 出力: 応答の本文（HTTP 200）の項目（allowed / reason / id / name / provider / environment / workspace。秘密は返らない）。そのまま返す。
    # allowed=true は権限確認を通ったという意味で、成功を意味しない（成功は、reason が空で id が入っていること。
    # reason に「結果不明」とある場合は、作成されていない場合も含む結果不明）。
    # 【再送しない】`retry_on_*` は書かない。どんな失敗でも POST は 1 回だけ（ファイル先頭の説明を参照）。
    create_oauth_profile: {
      title: 'OAuth プロファイルを作成',
      subtitle: '操作対象の workspace にカスタム OAuth プロファイルを作成（状態変更・非冪等。client_secret は機密）',
      description: lambda do |_input, _picklist_label|
        '呼び出し元本人の Workato 権限を確認したうえで、操作対象（target_workspace・target_environment）の workspace に <span class="provider">カスタム OAuth プロファイル</span> を作成します（状態変更。再送すると重複して作成されうる）。client_secret・token は機密です。'
      end,
      help: {
        body: '権限が確認できない場合は、allowed が false で、reason に固定の文言が入ります（エラーにはなりません）。' \
              'allowed が true でも成功とは限りません。作成できたかは、reason が空で id が入っていることで判断します。' \
              'reason に「結果不明」とある場合は、結果不明です（作成されていない場合も含む）。自動で再送せず、先に既存のカスタム OAuth プロファイルの一覧を確認してください。' \
              '認可の有効期限切れ・通信の失敗などは、固定文言のエラーになります。このアクションは、失敗しても再送しません（再送すると重複して作成されうるため）。' \
              'client_secret・token は機密です。ユーザーが明示的に渡した値だけを使い、会話・出力に再掲しないでください（出力にも含まれません）。'
      },

      input_fields: lambda do |_object_definitions|
        [
          { name: 'caller_email',
            label: '認証済みユーザーのメールアドレス',
            type: 'string', control_type: 'text',
            optional: false,
            hint: 'Skill の Start workflow trigger の context.user_email をマッピングする内部項目。会話入力や任意のユーザー入力から設定しない。' },
          { name: 'name',
            label: 'プロファイル名',
            type: 'string', control_type: 'text',
            optional: false,
            hint: '作成するカスタム OAuth プロファイルの名前。' },
          { name: 'provider',
            label: 'プロバイダ',
            type: 'string', control_type: 'text',
            optional: false,
            hint: 'OAuth プロファイルのプロバイダ名（コネクタのプロバイダ名）。' },
          { name: 'client_id',
            label: 'クライアント ID',
            type: 'string', control_type: 'text',
            optional: false,
            hint: 'OAuth アプリのクライアント ID。' },
          { name: 'client_secret',
            label: 'クライアントシークレット（機密）',
            type: 'string', control_type: 'text',
            optional: false,
            hint: '機密。ユーザーが明示的に渡した値だけを使い、会話・出力に再掲しない。OAuth アプリのクライアントシークレット。' },
          { name: 'token',
            label: 'トークン（機密。Slack 専用）',
            type: 'string', control_type: 'text',
            optional: true,
            hint: '任意。Slack 専用（Slack 以外では指定しない）。機密。ユーザーが明示的に渡した値だけを使い、会話・出力に再掲しない。指定したときだけ本文に載せます。' },
          { name: 'target_environment',
            label: '操作対象の環境',
            type: 'string', control_type: 'text',
            optional: true,
            hint: '操作対象（プロファイルを作成する workspace がある対象）の環境（例: dev）。操作対象の workspace と組で指定します（指定できる組は list_workspaces で確かめられます）。' \
                  '空のとき、ゲートウェイは既定の対象で補わず拒否します。接続の「環境」（どのゲートウェイ・Okta を使うか）とは別の、操作対象の環境です。' },
          { name: 'target_workspace',
            label: '操作対象の workspace',
            type: 'string', control_type: 'text',
            optional: true,
            hint: '操作対象（プロファイルを作成する workspace がある対象）の workspace（list_workspaces で返る workspace のラベル）。操作対象の環境と組で、指定できる対象のどれかに完全一致する必要があります。' \
                  '空のとき、ゲートウェイは既定の対象で補わず拒否します。接続の「環境」とは別です。' }
        ]
      end,

      execute: lambda do |_connection, input|
        body = { name: input['name'], provider: input['provider'], client_id: input['client_id'],
                 client_secret: input['client_secret'] }
        body[:token] = input['token'] if input['token'].present?
        # 操作対象。ゲートウェイの本文のキー名は `environment`・`workspace`。指定されたものだけ、値はそのまま送る（検証はゲートウェイ側）。
        body[:environment] = input['target_environment'] if input['target_environment'].present?
        body[:workspace] = input['target_workspace'] if input['target_workspace'].present?
        call(:call_api, 'post', 'skill-oauth-profile-create', nil, body)
      end,

      output_fields: lambda do |_object_definitions|
        [
          { name: 'allowed', label: 'Allowed',
            type: 'boolean', control_type: 'checkbox',
            parse_output: 'boolean_conversion',
            optional: false,
            hint: '権限確認を通ったときだけ true（成功を意味しない。reason が空で id が入っていることを確認する）。' },
          { name: 'reason', label: 'Reason',
            type: 'string', control_type: 'text', optional: true,
            hint: 'allowed が false のとき、または失敗・結果不明のときの文言（「結果不明」とある場合は、自動で再送せず既存のプロファイル一覧を確認する）。' },
          { name: 'id', label: 'Profile ID', type: 'string', control_type: 'text', optional: true,
            hint: '作成されたプロファイルの ID。' },
          { name: 'name', label: 'Name', type: 'string', control_type: 'text', optional: true },
          { name: 'provider', label: 'Provider', type: 'string', control_type: 'text', optional: true },
          { name: 'environment', label: 'Environment',
            type: 'string', control_type: 'text', optional: true,
            hint: '実際に使われた操作対象の環境（ゲートウェイの応答のまま。入力値ではない）。許可のとき（失敗・結果不明・例外を含む）に返ります。権限確認での拒否では空です。' },
          { name: 'workspace', label: 'Workspace',
            type: 'string', control_type: 'text', optional: true,
            hint: '実際に使われた操作対象の workspace（ゲートウェイの応答のまま。入力値ではない）。許可のとき（失敗・結果不明・例外を含む）に返ります。権限確認での拒否では空です。' }
        ]
      end,

      sample_output: lambda do |_connection, _input|
        {
          allowed: true,
          environment: 'dev',
          workspace: 'default',
          id: '12345',
          name: 'Sample profile',
          provider: 'sample_provider'
        }
      end
    },

    # POST api/oauth-profile-update（hq-admin のエンドポイント。**状態変更・秘密を運ぶ**: 操作対象の workspace のカスタム
    # OAuth プロファイルを更新する。**PUT＝全置換。部分更新はできない**）。
    # 入力: id・name・provider・client_id・client_secret（必須。すべて文字列。変更しない項目も、現在の値を渡す）、
    # token・target_environment・target_workspace（任意。token は Slack 専用。target_* は操作対象。ADR-0018）。
    # **client_secret・token は機密**。必須項目は加工せずに本文（JSON）へ載せ、
    # 任意の token・target_* は、指定されたもの（`present?`）だけを本文に載せる（target_* は `environment`・`workspace`）。
    # 出力: allowed / reason / id / name / provider / environment / workspace（秘密は返らない）。そのまま返す。allowed=true は権限確認を通ったという意味で、
    # 成功を意味しない（成功は reason が空のこと。エンドポイントの定義上、更新の失敗の分岐は、id / name / provider が入ったまま reason に理由が入る。
    # 実際には、権限確認の後の失敗は、実行体の固定の結果不明の文言（id なし）で返る。id があるだけでは成功としない）。
    # 【再送しない】`retry_on_*` は書かない。どんな失敗でも POST は 1 回だけ（ファイル先頭の説明を参照）。
    update_oauth_profile: {
      title: 'OAuth プロファイルを更新',
      subtitle: 'カスタム OAuth プロファイルを更新（状態変更。PUT＝全置換。client_secret は機密）',
      description: lambda do |_input, _picklist_label|
        '呼び出し元本人の Workato 権限を確認したうえで、操作対象（target_workspace・target_environment）の workspace の <span class="provider">カスタム OAuth プロファイル</span> を更新します（状態変更。PUT＝全置換で、部分更新はできない）。client_secret・token は機密です。'
      end,
      help: {
        body: 'PUT は全置換です。変更しない項目も、現在の値を含めてすべて指定してください（id・name・provider・client_id・client_secret は必須）。' \
              '権限が確認できない場合は、allowed が false で、reason に固定の文言が入ります（エラーにはなりません）。' \
              'allowed が true でも成功とは限りません。更新できたかは、reason が空であることで判断します（id・name・provider が返っていても、reason が空でなければ成功ではありません）。' \
              'reason に「結果不明」とある場合は、結果不明です。自動で再送せず、先に対象プロファイルの状態を確認してください。' \
              '認可の有効期限切れ・通信の失敗などは、固定文言のエラーになります。このアクションは、失敗しても再送しません。' \
              'client_secret・token は機密です。ユーザーが明示的に渡した値だけを使い、会話・出力に再掲しないでください（出力にも含まれません）。'
      },

      input_fields: lambda do |_object_definitions|
        [
          { name: 'caller_email',
            label: '認証済みユーザーのメールアドレス',
            type: 'string', control_type: 'text',
            optional: false,
            hint: 'Skill の Start workflow trigger の context.user_email をマッピングする内部項目。会話入力や任意のユーザー入力から設定しない。' },
          { name: 'id',
            label: 'プロファイル ID',
            type: 'string', control_type: 'text',
            optional: false,
            hint: '更新するカスタム OAuth プロファイルの ID（正の整数を文字列で）。' },
          { name: 'name',
            label: 'プロファイル名',
            type: 'string', control_type: 'text',
            optional: false,
            hint: 'プロファイル名（PUT は全置換のため必須。変更しない場合も現在の値を指定）。' },
          { name: 'provider',
            label: 'プロバイダ',
            type: 'string', control_type: 'text',
            optional: false,
            hint: 'プロバイダ（PUT は全置換のため必須。変更しない場合も現在の値を指定）。' },
          { name: 'client_id',
            label: 'クライアント ID',
            type: 'string', control_type: 'text',
            optional: false,
            hint: 'OAuth アプリのクライアント ID（PUT は全置換のため必須）。' },
          { name: 'client_secret',
            label: 'クライアントシークレット（機密）',
            type: 'string', control_type: 'text',
            optional: false,
            hint: '機密。ユーザーが明示的に渡した値だけを使い、会話・出力に再掲しない。OAuth アプリのクライアントシークレット（PUT は全置換のため必須）。' },
          { name: 'token',
            label: 'トークン（機密。Slack 専用）',
            type: 'string', control_type: 'text',
            optional: true,
            hint: '任意。Slack 専用（Slack 以外では指定しない）。機密。ユーザーが明示的に渡した値だけを使い、会話・出力に再掲しない。指定したときだけ本文に載せます。' },
          { name: 'target_environment',
            label: '操作対象の環境',
            type: 'string', control_type: 'text',
            optional: true,
            hint: '操作対象（更新するプロファイルがある workspace の対象）の環境（例: dev）。操作対象の workspace と組で指定します（指定できる組は list_workspaces で確かめられます）。' \
                  '空のとき、ゲートウェイは既定の対象で補わず拒否します。接続の「環境」（どのゲートウェイ・Okta を使うか）とは別の、操作対象の環境です。' },
          { name: 'target_workspace',
            label: '操作対象の workspace',
            type: 'string', control_type: 'text',
            optional: true,
            hint: '操作対象（更新するプロファイルがある workspace の対象）の workspace（list_workspaces で返る workspace のラベル）。操作対象の環境と組で、指定できる対象のどれかに完全一致する必要があります。' \
                  '空のとき、ゲートウェイは既定の対象で補わず拒否します。接続の「環境」とは別です。' }
        ]
      end,

      execute: lambda do |_connection, input|
        body = { id: input['id'], name: input['name'], provider: input['provider'], client_id: input['client_id'],
                 client_secret: input['client_secret'] }
        body[:token] = input['token'] if input['token'].present?
        # 操作対象。ゲートウェイの本文のキー名は `environment`・`workspace`。指定されたものだけ、値はそのまま送る（検証はゲートウェイ側）。
        body[:environment] = input['target_environment'] if input['target_environment'].present?
        body[:workspace] = input['target_workspace'] if input['target_workspace'].present?
        call(:call_api, 'post', 'skill-oauth-profile-update', nil, body)
      end,

      output_fields: lambda do |_object_definitions|
        [
          { name: 'allowed', label: 'Allowed',
            type: 'boolean', control_type: 'checkbox',
            parse_output: 'boolean_conversion',
            optional: false,
            hint: '権限確認を通ったときだけ true（成功を意味しない。reason が空であることを確認する）。' },
          { name: 'reason', label: 'Reason',
            type: 'string', control_type: 'text', optional: true,
            hint: 'allowed が false のとき、または失敗・結果不明のときの文言（「結果不明」とある場合は、自動で再送せず対象プロファイルの状態を確認する）。' },
          { name: 'id', label: 'Profile ID', type: 'string', control_type: 'text', optional: true },
          { name: 'name', label: 'Name', type: 'string', control_type: 'text', optional: true },
          { name: 'provider', label: 'Provider', type: 'string', control_type: 'text', optional: true },
          { name: 'environment', label: 'Environment',
            type: 'string', control_type: 'text', optional: true,
            hint: '実際に使われた操作対象の環境（ゲートウェイの応答のまま。入力値ではない）。許可のとき（失敗・結果不明・例外を含む）に返ります。権限確認での拒否では空です。' },
          { name: 'workspace', label: 'Workspace',
            type: 'string', control_type: 'text', optional: true,
            hint: '実際に使われた操作対象の workspace（ゲートウェイの応答のまま。入力値ではない）。許可のとき（失敗・結果不明・例外を含む）に返ります。権限確認での拒否では空です。' }
        ]
      end,

      sample_output: lambda do |_connection, _input|
        {
          allowed: true,
          environment: 'dev',
          workspace: 'default',
          id: '12345',
          name: 'Sample profile',
          provider: 'sample_provider'
        }
      end
    },

    # POST api/oauth-profile-delete（hq-admin のエンドポイント。**状態変更・破壊的（取り消せない）**: 操作対象の workspace の
    # カスタム OAuth プロファイルを削除する）。秘密は運ばない（id と expected_name だけ）。
    # 入力: id・expected_name（必須。すべて文字列）、target_environment・target_workspace（任意。操作対象。ADR-0018）。
    # expected_name が現在の名前と一致しないと削除されない（取り違え防止。照合はエンドポイント側）。
    # 必須項目は加工も検証もせずに本文（JSON）へ載せ、target_* は指定されたもの（`present?`）だけを `environment`・`workspace` として足す。
    # 出力: 応答の本文（HTTP 200）の項目（allowed / reason / deleted / verified / note / id / environment / workspace）。そのまま返す。
    # allowed=true は権限確認を通ったという意味で、成功を意味しない（成功は verified=true）。verified が true でない場合は、
    # 名前の不一致・不存在・結果不明のいずれもあり得るので、自動で再送せず、プロファイルが残っているかを先に確認する。
    # 【再送しない】`retry_on_*` は書かない。どんな失敗でも POST は 1 回だけ（ファイル先頭の説明を参照）。
    delete_oauth_profile: {
      title: 'OAuth プロファイルを削除',
      subtitle: 'カスタム OAuth プロファイルを削除（状態変更・取り消せない。expected_name の一致が必要）',
      description: lambda do |_input, _picklist_label|
        '呼び出し元本人の Workato 権限を確認したうえで、操作対象（target_workspace・target_environment）の workspace の <span class="provider">カスタム OAuth プロファイル</span> を削除します（状態変更。取り消せない。expected_name が現在の名前と一致しないと削除されない）。'
      end,
      help: {
        body: '削除は取り消せません。expected_name が対象プロファイルの現在の名前と一致しない場合は、削除されません（取り違え防止）。' \
              '権限が確認できない場合は、allowed が false で、reason に固定の文言が入ります（エラーにはなりません）。' \
              'allowed が true でも削除されたとは限りません。削除できたことは verified が true で判断します。verified が true でない場合は、' \
              '名前の不一致・プロファイルが存在しない・結果不明のいずれもあり得ます（エンドポイントは、これらを区別せず、結果不明の文言で返します）。自動で再送せず、先にプロファイルが残っているかを確認してください。' \
              '認可の有効期限切れ・通信の失敗などは、固定文言のエラーになります。このアクションは、失敗しても再送しません。'
      },

      input_fields: lambda do |_object_definitions|
        [
          { name: 'caller_email',
            label: '認証済みユーザーのメールアドレス',
            type: 'string', control_type: 'text',
            optional: false,
            hint: 'Skill の Start workflow trigger の context.user_email をマッピングする内部項目。会話入力や任意のユーザー入力から設定しない。' },
          { name: 'id',
            label: 'プロファイル ID',
            type: 'string', control_type: 'text',
            optional: false,
            hint: '削除するカスタム OAuth プロファイルの ID（正の整数を文字列で。target_workspace・target_environment で指定した対象のプロファイル）。' },
          { name: 'expected_name',
            label: '現在のプロファイル名',
            type: 'string', control_type: 'text',
            optional: false,
            hint: '削除対象プロファイルの現在の名前を正確に指定する。名前が一致しない場合は削除されない（取り違え防止）。' },
          { name: 'target_environment',
            label: '操作対象の環境',
            type: 'string', control_type: 'text',
            optional: true,
            hint: '操作対象（削除するプロファイルがある workspace の対象）の環境（例: dev）。操作対象の workspace と組で指定します（指定できる組は list_workspaces で確かめられます）。' \
                  '空のとき、ゲートウェイは既定の対象で補わず拒否します。接続の「環境」（どのゲートウェイ・Okta を使うか）とは別の、操作対象の環境です。' },
          { name: 'target_workspace',
            label: '操作対象の workspace',
            type: 'string', control_type: 'text',
            optional: true,
            hint: '操作対象（削除するプロファイルがある workspace の対象）の workspace（list_workspaces で返る workspace のラベル）。操作対象の環境と組で、指定できる対象のどれかに完全一致する必要があります。' \
                  '空のとき、ゲートウェイは既定の対象で補わず拒否します。接続の「環境」とは別です。' }
        ]
      end,

      execute: lambda do |_connection, input|
        body = { id: input['id'], expected_name: input['expected_name'] }
        # 操作対象。ゲートウェイの本文のキー名は `environment`・`workspace`。指定されたものだけ、値はそのまま送る（検証はゲートウェイ側）。
        body[:environment] = input['target_environment'] if input['target_environment'].present?
        body[:workspace] = input['target_workspace'] if input['target_workspace'].present?
        call(:call_api, 'post', 'skill-oauth-profile-delete', nil, body)
      end,

      output_fields: lambda do |_object_definitions|
        [
          { name: 'allowed', label: 'Allowed',
            type: 'boolean', control_type: 'checkbox',
            parse_output: 'boolean_conversion',
            optional: false,
            hint: '権限確認を通ったときだけ true（削除を意味しない。verified が true であることを確認する）。' },
          { name: 'reason', label: 'Reason',
            type: 'string', control_type: 'text', optional: true,
            hint: 'allowed が false のとき、または削除できなかった・結果不明のときの文言（「結果不明」とある場合は、自動で再送せずプロファイルが残っているかを確認する）。' },
          { name: 'deleted', label: 'Deleted',
            type: 'boolean', control_type: 'checkbox',
            parse_output: 'boolean_conversion', optional: true,
            hint: '削除の呼び出しの結果（削除できたと確認できたかは verified）。' },
          { name: 'verified', label: 'Verified',
            type: 'boolean', control_type: 'checkbox',
            parse_output: 'boolean_conversion', optional: true,
            hint: '削除後の再確認で、プロファイルが無いと確認できたときだけ true。true でなければ、削除されたとは言えない（結果不明を含む）。' },
          { name: 'note', label: 'Note', type: 'string', control_type: 'text', optional: true },
          { name: 'id', label: 'Profile ID', type: 'string', control_type: 'text', optional: true },
          { name: 'environment', label: 'Environment',
            type: 'string', control_type: 'text', optional: true,
            hint: '実際に使われた操作対象の環境（ゲートウェイの応答のまま。入力値ではない）。許可のとき（失敗・結果不明・例外を含む）に返ります。権限確認での拒否では空です。' },
          { name: 'workspace', label: 'Workspace',
            type: 'string', control_type: 'text', optional: true,
            hint: '実際に使われた操作対象の workspace（ゲートウェイの応答のまま。入力値ではない）。許可のとき（失敗・結果不明・例外を含む）に返ります。権限確認での拒否では空です。' }
        ]
      end,

      sample_output: lambda do |_connection, _input|
        {
          allowed: true,
          environment: 'dev',
          workspace: 'default',
          deleted: true,
          verified: true,
          note: 'ok',
          id: '12345'
        }
      end
    }
  },

  triggers: {},

  object_definitions: {},

  pick_lists: {}
}

