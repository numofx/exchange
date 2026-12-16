locals {
  # market-maker is built from the separate numofx/market-maker repo, so
  # build-and-push.sh in THIS repo cannot produce its image — but the repository
  # is created here so the registry is one object with one lifecycle policy.
  # cngn-rate (2026-11-18): the cNGN book maker's reference-price sidecar, built here (services/cngn-rate).
  # mxn-rate (2026-12-16): the MXNB book maker's, Bitso's usd_mxn book (services/mxn-rate).
  # viewer (2026-12-11): viewer.numofx.com, built from numofx/viewer (viewer/Dockerfile) like market-maker is elsewhere.
  repos = ["markets", "execution", "market-maker", "cngn-rate", "viewer", "mxn-rate"]
}

resource "aws_ecr_repository" "app" {
  for_each = toset(local.repos)

  name                 = "${var.name}/${each.key}"
  image_tag_mutability = "IMMUTABLE" # a git SHA tag must never point at two builds

  image_scanning_configuration {
    scan_on_push = true
  }

  encryption_configuration {
    encryption_type = "AES256"
  }
}

# Images are tagged by git SHA and nothing else, so "untagged" here means a layer
# set no manifest references any more — safe to expire quickly. Tagged images are
# kept deep enough to roll back several deploys.
resource "aws_ecr_lifecycle_policy" "app" {
  for_each   = aws_ecr_repository.app
  repository = each.value.name

  policy = jsonencode({
    rules = [
      {
        rulePriority = 1
        description  = "Expire untagged images after 7 days"
        selection = {
          tagStatus   = "untagged"
          countType   = "sinceImagePushed"
          countUnit   = "days"
          countNumber = 7
        }
        action = { type = "expire" }
      },
      {
        rulePriority = 2
        description  = "Keep the 30 most recent builds"
        selection = {
          tagStatus   = "any"
          countType   = "imageCountMoreThan"
          countNumber = 30
        }
        action = { type = "expire" }
      },
    ]
  })
}

output "ecr_repositories" {
  value = { for k, r in aws_ecr_repository.app : k => r.repository_url }
}
