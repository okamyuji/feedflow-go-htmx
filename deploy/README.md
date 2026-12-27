# feedflow デプロイ手順

AWS の単一 EC2(ARM の t4g 系)と Cloudflare を terraform でまとめて管理してデプロイします。ALB と NLB は使わず、nginx コンテナと Go アプリコンテナを同居させます。本人限定は Cloudflare Access が担い、当初設計の nginx mTLS と Let's Encrypt と certbot は廃止しました。

## 構成図

```
[ブラウザ]
   | HTTPS
   v
[Cloudflare エッジ] -- Access(所有者メールのみ許可) / プロキシでIP秘匿 / Full strict
   | HTTPS(Cloudflare IP範囲のみ到達可)
   v
[EC2 t4g] -- compose --+-- nginx(443終端 / Origin CA証明書 / リバースプロキシ)
                       |        | 内部ネットワーク8080
                       +-- app(feedflow単一バイナリ / embed同梱)
                                | /data
                       [EBSマウント /mnt/feedflow-data]
```

## セキュリティの要点

- Cloudflare Access がホスト名全体を保護し、所有者メールだけを通過させます。未認証はエッジで止まります
- セキュリティグループは 443 と 80 を Cloudflare の IP 範囲だけに限定し、SSH は運用者 IP のみにします。これで Access を迂回したオリジン直アクセスを塞ぎます
- オリジンは Cloudflare Origin CA 証明書を配置し SSL モードを Full(strict)にします。Origin CA Key は非推奨のため使わず、terraform の管理する API トークンで発行します
- アプリ自身が scrypt と Cookie セッションでもう一段守ります

## 前提

- AWS は IAM Identity Center の SSO で認証します。長期アクセスキーは使いません。`aws sso login --profile <profile>` で都度ログインし、`aws_profile` を `secrets.auto.tfvars` に設定します
- Cloudflare で対象ゾーン(例 okamyuji.work)を管理済みで、Zero Trust(Access)を有効化済みであること
- terraform 1.10 以降、AWS CLI v2、ローカルに git があること

## 1 Cloudflare の秘密値を用意する

ユーザー API トークンを作成します。マイプロフィールの API トークンからカスタムトークンを発行し、次の権限を付けます。権限グループ名は日本語ダッシュボードでも英語表記です。

- ゾーン DNS 編集(対象ゾーン)
- ゾーン ゾーン設定 編集(対象ゾーン)
- ゾーン ゾーン 読み取り(対象ゾーン)
- ゾーン SSL and Certificates 編集(対象ゾーン)
- アカウント Access: Apps 編集
- アカウント Access: Policies 編集

アカウント ID も控えます。これらを gitignore 済みのファイルへ記入します。

```bash
cd deploy/terraform
cp secrets.auto.tfvars.example secrets.auto.tfvars
# エディタで cloudflare_api_token と cloudflare_account_id と aws_profile と access_owner_email を記入する
```

## 2 変数の既定値

`variables.tf` の既定は次のとおりです。必要なら secrets.auto.tfvars や別の tfvars で上書きします。

- `region` ap-northeast-1
- `aws_profile` 空文字。SSO 運用では secrets.auto.tfvars に AWS CLI プロファイル名を書く
- `instance_type` t4g.small
- `zone_name` okamyuji.work
- `hostname` feedflow.okamyuji.work
- `access_owner_email` owner@example.com。実際の許可メールアドレスは secrets.auto.tfvars で上書きする
- `ssh_ingress_cidr` 空のときは実行環境のグローバル IP の /32 を自動で使う

## 3 init と plan と apply

```bash
cd deploy/terraform
aws sso login --profile <profile>

terraform init
terraform plan
terraform apply
```

apply で作成されるものは、Elastic IP 付きの EC2 と追加 EBS、Cloudflare の A レコード(プロキシ ON)、SSL モード Full(strict)、Origin CA 証明書、Zero Trust Access のアプリと所有者許可ポリシー、Cloudflare IP に限定したセキュリティグループです。アプリのイメージはローカル環境でarm64向けにビルドし、SSHプロビジョナでEC2へ送って起動します。EC2上ではビルドしません。applyを実行するPCではDockerを起動しておきます。

stateはS3バケット`okamyuji-terraform-state`に保存します。Terraform 1.10以上と、このバケットを読み書きできるAWSの認証情報が要ります。既定以外のプロファイルを使うときは、`deploy/terraform`と`deploy/terraform/backup`のどちらでも`terraform init`に`-backend-config=profile=<profile>`を付けます。

## 4 出力と動作確認

```bash
terraform output
```

主な出力は次のとおりです。

- `app_url` 公開 URL(例 https://feedflow.okamyuji.work)
- `elastic_ip` 割り当てた EIP
- `dns_record` 作成した A レコード(proxied)
- `access_application` Access が保護するドメイン
- `ssh_command` EC2 への SSH 例

ブラウザで `app_url` を開くと、まず Cloudflare Access の認証(所有者メールへのアクセスコード)を求められます。通過後にアプリのログイン画面が出ます。初回はオーナー未登録のためセットアップ画面になり、ユーザー名とパスワードを登録します。

## 5 更新の反映

アプリのソースを変更したら、同じ apply を再実行します。バンドルのハッシュが変わると、ローカル環境でイメージをビルドし直してEC2へ送り、コンテナを再起動します。静的資産は URL にコンテンツハッシュを付けているため、ブラウザと Cloudflare エッジは確実に最新を取得します。

```bash
terraform apply
```

## 6 バックアップ

データは`/mnt/feedflow-data`にマウントしたEBSにあります。Amazon Data Lifecycle Managerが毎日午前4時台（日本時間）にこのEBSのスナップショットを取り、7日分を残します。アプリはJSONを`os.Rename`でアトミックに書き換えるため、JSONファイル本体が書きかけの状態でスナップショットに入ることはありません。

設定は`deploy/terraform/backup`にあります。stateを本体と分けているので、`deploy/terraform`でapplyやdestroyを実行してもこの設定は変わりません。

```bash
cd deploy/terraform/backup
terraform init
terraform apply -var aws_profile=<profile>
```

stateを失った場合は、applyの前に既存のリソースを取り込みます。

```bash
terraform import -var aws_profile=<profile> aws_iam_role.dlm feedflow-dlm
terraform import -var aws_profile=<profile> aws_iam_role_policy_attachment.dlm feedflow-dlm/arn:aws:iam::aws:policy/service-role/AWSDataLifecycleManagerServiceRole
terraform import -var aws_profile=<profile> aws_dlm_lifecycle_policy.data <policy-id>
```

`<policy-id>`は`aws dlm get-lifecycle-policies --region ap-northeast-1 --profile <profile>`で調べます。

## 7 取り消し

```bash
cd deploy/terraform
terraform destroy
```

`deploy/terraform`で管理するAWSとCloudflareのリソースを、データ用のEBSも含めてまとめて削除します。スナップショットの設定と取得済みのスナップショットは残ります。スナップショットの設定も不要なら、`deploy/terraform/backup`で`terraform destroy -var aws_profile=<profile>`を実行します。取得済みのスナップショットは自動では消えないので、不要になったら手で削除します。
