# workato-ops-mcp

[![Validate assets](https://github.com/rkawaishi/workato-ops-mcp/actions/workflows/validate-assets.yml/badge.svg)](https://github.com/rkawaishi/workato-ops-mcp/actions/workflows/validate-assets.yml)
[![License: MIT](https://img.shields.io/badge/License-MIT-yellow.svg)](LICENSE)

Workato Ops MCP の Skill 版追加資産です。

このリポジトリは既存の Workato プロジェクトを置き換えるものではありません。既存の MCP、レシピ、カスタムコネクタを変更せず、Skill 用の追加資産だけを管理します。

## 構成

- `mcp/` — Skill 用カスタムコネクタ、25 個の Skill レシピ、Skill 定義、新しい MCP 定義
- `api-gateway/` — `skill-*` API Gateway エンドポイントと対応レシピ

## 認証ユーザーの識別

各 Skill は Workato Skill の Start workflow trigger から次のコンテキストを取得します。

```text
context.user_email
```

この値を `caller_email` として Skill 用 API Gateway カスタムコネクタへ内部的に渡します。MCP の会話入力からメールアドレスを受け取ったり、ユーザーが入力したメールアドレスを信頼したりしません。

Workato Skill のコンテキストには認証済み Workato ユーザーのメールアドレスが含まれます。詳細は [Workato Skill connector documentation](https://docs.workato.com/en/agentic/agent-studio/connectors/workato-skill-connector/start-workflow) を参照してください。

## 既存プロジェクトへの追加

API Gateway 側の追加レシピは、既存プロジェクトにある Authorize、Executor、Function 資産を参照します。このリポジトリ単体で既存 Workato プロジェクト全体を再構築するものではありません。

追加時の順序は次のとおりです。

1. `mcp/workato_developer_api_gateway_skill.custom_adapter.rb` を新しいカスタムコネクタとして登録・リリースする
2. Workato が割り当てた provider 名を、Skill レシピ内の provider 参照と一致させる
3. `api-gateway/` の `skill-*` エンドポイントを既存 API Gateway プロジェクトへ追加する
4. Skill 用接続を作成し、サービス・トークンを Workato UI で設定する
5. `mcp/Skills/` と `mcp/workato_ops_mcp_skills.mcp_server.json` を追加する

接続資格情報、API トークン、`.wk` のローカル管理情報はこのリポジトリにコミットしません。

## 注意

- API Gateway のサービス・トークンは Skill 用エンドポイントだけに制限してください。
- 状態変更系 Skill は Workato 側の確認設定と MCP ツール説明を維持してください。
- `mcp/workato_developer_api_gateway_skill.custom_adapter.rb` の `api_token` は接続設定で入力し、ソースコードに書き込まないでください。

## OSSとしての利用

このリポジトリはMIT Licenseで公開しています。Workatoの契約、ワークスペース権限、APIトークン、接続設定は利用者の責任で管理してください。

- 変更提案は [CONTRIBUTING.md](CONTRIBUTING.md) を確認してください。
- 脆弱性や資格情報の混入は [SECURITY.md](SECURITY.md) の手順で非公開に報告してください。
- 一般的な質問や改善提案は GitHub Issues または Discussions を利用してください。

## Workato API の変更監視

`.github/workflows/monitor-workato-api.yml` は毎日 09:00 JST に、公式 Developer API ドキュメントと設定した API Collection の OpenAPI 定義を確認し、変更があれば GitHub Issue を作成します。手動実行は GitHub Actions の `workflow_dispatch` から行えます。

リポジトリの Settings > Secrets and variables > Actions に、次を設定してください。

- Secret `WORKATO_API_TOKEN`: Developer API 用 API クライアントのトークン
- Variable `WORKATO_API_COLLECTION_ID`: 監視対象の API Collection ID（既定値は `5050`）
- Variable `WORKATO_API_BASE_URL`: API のベース URL（既定値は `https://app.trial.workato.com/api`）

監視状態は公開 Issue の非表示コメントに SHA-256 のみ保存します。API レスポンス、OpenAPI 本文、トークンはリポジトリや Issue に保存しません。
