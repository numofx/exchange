# The v2 OnchainBook maker: one SELF-PRICED spline on the v2 book (risk-core ONCHAIN_BOOK_V2.json; spec C4.2, C6) for
# EURC-30NOV26, beside the v1 maker (market-maker-book.tf), which keeps quoting v1 pegged until the same cutoff. Run-sheet:
# risk-core docs/onchain-book-v2-runsheet.md. Same image family and MM key; its own account, service, logs and dead-man
# check, so either maker can be stopped or rolled back alone.
#
# Cadence (owner, 2026-11-17): a 30 s ttl refreshed once 22 s old, a reprice sending at once; the book caps a
# self-priced ttl at 60 s. ~3,500 updates a day at ~73k gas: fund the MM wallet and raise its floor first (run-sheet).
#
# Nothing here exists until image_market_maker_book_v2 is set (an image with book-maker 0d687040 or later: self-priced,
# v1/v2 detection); it runs only with desired_count_market_maker_book_v2 = 1, and sends nothing until
# market_maker_book_v2_dry_run = false.

variable "image_market_maker_book_v2" {
  description = "The market-maker image carrying /app/book-maker with self-priced support (0d687040+), by git SHA. Empty creates nothing."
  type        = string
  # book-maker dd474374 (2026-12-13): rpc_calls counted each minute; also carries 0f8c5b26 (MM_BOOK_REFERENCE_URL, unset
  # here, so no change). Rollback: 67de39e99225 (self-priced, v1/v2 detection, 30 s / 22 s, the inventory cap).
  default = "957261948743.dkr.ecr.us-east-1.amazonaws.com/numo-exchange/market-maker:dd474374e892"
}

variable "onchain_book_v2_maker_book" {
  description = "The v2 book the maker quotes (ONCHAIN_BOOK_V2.json .book). Separate from onchain_book_v2_address, the matcher's indexer, so setting one does not redeploy the other."
  type        = string
  # OnchainBook v3 (ONCHAIN_BOOK_V3.json) since the cutover 2026-12-01, EURC market 1; was the v2 book 0x83C5…89d5.
  # The same spelling as onchain_book_cngn_maker_book: book_take_books is their distinct set.
  default = "0x22B2c34c49Cf124D2eb8303F76b480470f36D3D1"
  validation {
    condition     = var.onchain_book_v2_maker_book == "" || can(regex("^0x[0-9a-fA-F]{40}$", var.onchain_book_v2_maker_book))
    error_message = "onchain_book_v2_maker_book must be an address or empty."
  }
}

variable "onchain_book_v2_maker_account_id" {
  description = "The v2 maker's account: held by mm_address (not Matching) under MarginEngine v2, with allowances to the v2 book."
  type        = string
  # #58, created 2026-11-17: 300 USDC margin from #56, then 1,290 from #40 (D4 A; OPS_BOX_CHANGES.md).
  default = "58"
}

# D4 (owner, 2026-11-17: A, the whole size): the Matching maker's EURC-30NOV26 ladder, moved here (#40 stopped, D6).
# Ten rungs, 116 to 599 EURC (1.2x), 3,012 a side; 8 bps out (880 ticks at 1 tick = 1e-6 USDC, ~1.10) and 3 bps
# (330 ticks) further each, to 35 bps.
variable "onchain_book_v2_maker_curve" {
  type    = string
  default = "116@0,139@330,167@660,200@990,241@1320,289@1650,346@1980,416@2310,499@2640,599@2970"
}

variable "onchain_book_v2_maker_half_spread_ticks" {
  type    = string
  default = "880"
}

# Inventory: the book refills every update, so the bot caps the position (a side that would pass it parks outside
# the band) and skews against it on chain. 5,000 lots (5 contracts, #40 held 6) takes ~825 USDC of IM at 15%; one
# curve landing past it before the bot sees it, 8,012, ~1,320 of #58's ~1,590. Skew: 1 tick a lot to 2,750 (#40's
# 25 bps full at ~2.75 contracts).
variable "onchain_book_v2_maker_max_position_lots" {
  type    = string
  default = "5000"
}

variable "market_maker_book_v2_dry_run" {
  description = "true: reads, decides and logs, sends nothing. The first run is a dry run."
  type        = bool
  # Dry run 2026-11-17 15:25 UTC (preflight ok); live from the wallet's funding (0.03 ETH, 2026-11-17).
  default = false
}

variable "desired_count_market_maker_book_v2" {
  description = "Replicas for the v2 OnchainBook maker. One or zero."
  type        = number
  default     = 0
  validation {
    condition     = var.desired_count_market_maker_book_v2 <= 1
    error_message = "One OnchainBook maker per account."
  }
}

resource "aws_ecs_task_definition" "market_maker_book_v2" {
  count                    = var.image_market_maker_book_v2 == "" ? 0 : 1
  family                   = "${var.name}-market-maker-book-v2"
  requires_compatibilities = ["FARGATE"]
  network_mode             = "awsvpc"
  cpu                      = 256
  memory                   = 512
  execution_role_arn       = aws_iam_role.execution.arn
  task_role_arn            = aws_iam_role.task.arn

  container_definitions = jsonencode([{
    name        = "market-maker-book-v2"
    image       = var.image_market_maker_book_v2
    essential   = true
    entryPoint  = ["/app/book-maker"]
    stopTimeout = 90

    environment = [
      { name = "MM_BOOK_ADDRESS", value = var.onchain_book_v2_maker_book },
      { name = "MM_BOOK_MARKET_ID", value = local.mm_book_v2_market_id },
      { name = "MM_BOOK_ACCOUNT_ID", value = var.onchain_book_v2_maker_account_id },
      { name = "MM_BOOK_REFERENCE_MARKET_ID", value = "2" },
      { name = "MM_BOOK_SELF_PRICED", value = "true" },
      { name = "MM_BOOK_CURVE", value = var.onchain_book_v2_maker_curve },
      { name = "MM_BOOK_HALF_SPREAD_TICKS", value = var.onchain_book_v2_maker_half_spread_ticks },
      { name = "MM_BOOK_MAX_POSITION_LOTS", value = var.onchain_book_v2_maker_max_position_lots },
      { name = "MM_BOOK_SKEW_TICKS_PER_LOT", value = "1" },
      { name = "MM_BOOK_MAX_SKEW_TICKS", value = "2750" },
      { name = "MM_BOOK_TTL_SECONDS", value = "30" },
      { name = "MM_BOOK_REFRESH_SECONDS", value = "22" },
      # 50 (owner, 2026-11-17): at 20, reprices were 155 of 353 sends in the first 108 min.
      { name = "MM_BOOK_REPRICE_TICKS", value = "50" },
      { name = "MM_BOOK_CUTOFF_SECONDS", value = "3600" },
      { name = "MM_BOOK_MAX_DIVERGENCE_BPS", value = "50" },
      { name = "MM_BOOK_POLL_SECONDS", value = "5" },
      { name = "MM_BOOK_DRY_RUN", value = tostring(var.market_maker_book_v2_dry_run) },
      { name = "MM_SIGNER_BACKEND", value = "local" },
    ]
    secrets = [
      { name = "MM_OWNER_PRIVATE_KEY", valueFrom = local.secret_arns.mm_private_key },
      { name = "MM_BOOK_HEARTBEAT_URL", valueFrom = local.secret_arns_book_v2.book_maker_v2_heartbeat_url },
      # SolidRPC, not var.book_maker_rpc_url (mainnet.base.org): 212 rate-limit 429s an hour (2026-11-21). A receipt
      # for an unmined tx answers null there (publicnode's 403 made the bot resend every cycle, 2026-11-19).
      { name = "MM_RPC_URL", valueFrom = local.secret_arns_book_v2.mm_book_v2_rpc_url },
    ]

    logConfiguration = local.log_options["market-maker-book-v2"]
  }])

  lifecycle {
    precondition {
      condition     = var.onchain_book_v2_maker_book != "" && var.onchain_book_v2_maker_account_id != ""
      error_message = "set onchain_book_v2_maker_book and onchain_book_v2_maker_account_id with image_market_maker_book_v2."
    }
    precondition {
      condition     = lower(var.onchain_book_v2_maker_book) != "0x8fc63dcb3a173aaf5d2de0f42648d908a519d456"
      error_message = "onchain_book_v2_maker_book is the v1 book: self-priced is refused there."
    }
    precondition {
      condition     = var.onchain_book_v2_maker_account_id != var.onchain_book_maker_account_id
      error_message = "the v2 maker's account is v1's (#56): one account per maker (run-sheet D5)."
    }
  }
}

resource "aws_ecs_service" "market_maker_book_v2" {
  count           = var.image_market_maker_book_v2 == "" ? 0 : 1
  name            = "market-maker-book-v2"
  cluster         = aws_ecs_cluster.main.id
  task_definition = aws_ecs_task_definition.market_maker_book_v2[0].arn
  desired_count   = var.desired_count_market_maker_book_v2
  launch_type     = "FARGATE"

  deployment_minimum_healthy_percent = 0
  deployment_maximum_percent         = 100

  network_configuration {
    subnets          = aws_subnet.app[*].id
    security_groups  = [aws_security_group.app.id]
    assign_public_ip = false
  }
}

locals {
  # EURC-31DEC26 on OnchainBook v3 (market 1), from the v2 book's market 2 at the cutover (2026-12-01)
  mm_book_v2_market_id = "1"
}
