# データ用EBSの日次スナップショットです。本体とstateを分け、本体のstateがない環境でも単独で適用できます。
# 対象はNameタグで選ぶため、本体側でデータ用EBSのNameを変えるときはここも変えます。

terraform {
  required_version = ">= 1.10.0"

  backend "s3" {
    bucket       = "okamyuji-terraform-state"
    key          = "feedflow-backup/terraform.tfstate"
    region       = "ap-northeast-1"
    encrypt      = true
    use_lockfile = true
  }

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 5.60"
    }
  }
}

variable "aws_profile" {
  description = "AWS CLIのプロファイル名。空なら既定の認証情報を使う"
  type        = string
  default     = ""
}

provider "aws" {
  region  = "ap-northeast-1"
  profile = var.aws_profile != "" ? var.aws_profile : null
}

resource "aws_iam_role" "dlm" {
  name = "feedflow-dlm"
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "dlm.amazonaws.com" }
      Action    = "sts:AssumeRole"
    }]
  })
}

resource "aws_iam_role_policy_attachment" "dlm" {
  role       = aws_iam_role.dlm.name
  policy_arn = "arn:aws:iam::aws:policy/service-role/AWSDataLifecycleManagerServiceRole"
}

resource "aws_dlm_lifecycle_policy" "data" {
  description        = "feedflow data daily snapshots"
  execution_role_arn = aws_iam_role.dlm.arn
  state              = "ENABLED"

  policy_details {
    resource_types = ["VOLUME"]
    target_tags    = { Name = "feedflow-data" }

    schedule {
      name      = "daily"
      copy_tags = true

      # UTC指定で、日本時間の午前4時です。
      create_rule {
        interval      = 24
        interval_unit = "HOURS"
        times         = ["19:00"]
      }

      # 毎日1つ取るので、7つで7日分になります。
      retain_rule {
        count = 7
      }
    }
  }

  depends_on = [aws_iam_role_policy_attachment.dlm]
}
