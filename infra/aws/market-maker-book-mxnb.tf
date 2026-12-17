# The MXNB OnchainBook maker: one SELF-PRICED spline on OnchainBook v3 market 3, MXNB-31DEC26 (risk-core
# MXNB_FUTURE.json, 2026-12-16). Owner's decision 2026-12-16: start with $1,000 of MXNB liquidity.
#
# Its own wallet (0xbd8D…2D1A, /numo/exchange/mm_book_mxnb_private_key, created 2026-12-16, never printed), account
# #77 (1,000 USDC), service and logs: two makers on one key collide on nonces.
#
# REFERENCE. A sidecar, mxn-rate (services/mxn-rate: Bitso's public usd_mxn book), at 127.0.0.1:8788. Not engine
# market 3's feed: that is the index itself, and the maker's preflight refuses to compare the index with itself
# (2026-12-16 09:16, the first dry run). Independent of Chainlink. A dead sidecar takes the spline down. 100 bps: the
# forward sits about 15 bps under the index (3.5% carry, 15 days), and Bitso read 9 bps under the index on 2026-12-16.
#
# Units: tick 1e12 (0.000001 USDC; ~5 ticks a bp at 0.0502), lot 1e17 (0.1 contract, 100 MXNB, ~$5). The curve is
# ~216 lots (~$1,080) a side: 8 lots x1.2, ten rungs 5 bps (25 ticks) apart, 10 bps (50 ticks) half spread.
#
# It runs only with desired_count_market_maker_book_mxnb = 1 and sends nothing until market_maker_book_mxnb_dry_run
# = false.

variable "image_market_maker_book_mxnb" {
  description = "The market-maker image carrying /app/book-maker, by git SHA. Empty creates nothing here."
  type        = string
  # dd474374 (2026-12-13), as the cNGN maker.
  default = "957261948743.dkr.ecr.us-east-1.amazonaws.com/numo-exchange/market-maker:dd474374e892"
}

variable "image_mxn_rate" {
  description = "The mxn-rate sidecar image (services/mxn-rate), by git SHA."
  type        = string
  # services/mxn-rate at 765d2833 (2026-12-16)
  default = "957261948743.dkr.ecr.us-east-1.amazonaws.com/numo-exchange/mxn-rate:765d2833b495"
}

variable "onchain_book_mxnb_maker_account_id" {
  description = "The MXNB maker's account: held by 0xbd8D…2D1A (not Matching) under MarginEngine v2."
  type        = string
  # #77, created 2026-12-16 (0xc58b1ed4…); 1,000 USDC.
  default = "77"
}

variable "market_maker_book_mxnb_dry_run" {
  description = "true: reads, decides and logs, sends nothing. The first run is a dry run."
  type        = bool
  # Dry run 2026-12-16 09:38 UTC (preflight ok, mid 50,173); live after the owner's go-ahead the same morning.
  default = false
}

variable "desired_count_market_maker_book_mxnb" {
  description = "Replicas for the MXNB OnchainBook maker. One or zero."
  type        = number
  default     = 0
  validation {
    condition     = var.desired_count_market_maker_book_mxnb <= 1
    error_message = "One OnchainBook maker per account."
  }
}

locals {
  book_mxnb_enabled = var.image_market_maker_book_mxnb != ""
  # OnchainBook v3, the same book as the cNGN and EURC makers; MXNB-31DEC26 is its market 3 (mxnb-book, 2026-12-16).
  mm_book_mxnb_book      = "0x22B2c34c49Cf124D2eb8303F76b480470f36D3D1"
  mm_book_mxnb_market_id = "3"
}

resource "aws_ecs_task_definition" "market_maker_book_mxnb" {
  count                    = local.book_mxnb_enabled ? 1 : 0
  family                   = "${var.name}-market-maker-book-mxnb"
  requires_compatibilities = ["FARGATE"]
  network_mode             = "awsvpc"
  cpu                      = 256
  memory                   = 512
  execution_role_arn       = aws_iam_role.execution.arn
  task_role_arn            = aws_iam_role.task.arn

  container_definitions = jsonencode([
    {
      name        = "market-maker-book-mxnb"
      image       = var.image_market_maker_book_mxnb
      essential   = true
      entryPoint  = ["/app/book-maker"]
      stopTimeout = 90
      dependsOn   = [{ containerName = "mxn-rate", condition = "HEALTHY" }]

      environment = [
        { name = "MM_BOOK_ADDRESS", value = local.mm_book_mxnb_book },
        { name = "MM_BOOK_MARKET_ID", value = local.mm_book_mxnb_market_id },
        { name = "MM_BOOK_ACCOUNT_ID", value = var.onchain_book_mxnb_maker_account_id },
        { name = "MM_BOOK_REFERENCE_URL", value = "http://127.0.0.1:8788/usd-per-mxn" },
        { name = "MM_BOOK_REFERENCE_MAX_AGE_SECONDS", value = "300" },
        { name = "MM_BOOK_SELF_PRICED", value = "true" },
        # Halved 2026-12-17 for the split with MXNB-31MAR27 (owner, 2026-12-16: $500 each): 110 lots, ~$550 a side,
        # as market-maker-book-mxnb-31mar27.tf; ten rungs 5 bps (25 ticks) apart, 10 bps (50 ticks) half spread
        { name = "MM_BOOK_CURVE", value = "4@0,5@25,6@50,7@75,9@100,11@125,13@150,15@175,18@200,22@225" },
        { name = "MM_BOOK_HALF_SPREAD_TICKS", value = "50" },
        # 20 contracts (~$1,000), IM ~$150 of the 500 USDC left after the split
        { name = "MM_BOOK_MAX_POSITION_LOTS", value = "200" },
        # 2 ticks a lot to 10 bps (50 ticks): full skew at 25 lots, ~$125
        { name = "MM_BOOK_SKEW_TICKS_PER_LOT", value = "2" },
        { name = "MM_BOOK_MAX_SKEW_TICKS", value = "50" },
        # 60 s / 50 s, as cNGN: ~1,700 sends a day. The book caps a self-priced ttl at 60; 50 + 5 poll + 3 inside it.
        { name = "MM_BOOK_TTL_SECONDS", value = "60" },
        { name = "MM_BOOK_REFRESH_SECONDS", value = "50" },
        { name = "MM_BOOK_REPRICE_TICKS", value = "5" }, # ~1 bp
        { name = "MM_BOOK_CUTOFF_SECONDS", value = "3600" },
        { name = "MM_BOOK_MAX_DIVERGENCE_BPS", value = "100" },
        { name = "MM_BOOK_POLL_SECONDS", value = "5" },
        { name = "MM_BOOK_DRY_RUN", value = tostring(var.market_maker_book_mxnb_dry_run) },
        { name = "MM_SIGNER_BACKEND", value = "local" },
      ]
      secrets = [
        { name = "MM_OWNER_PRIVATE_KEY", valueFrom = local.secret_arns_book_mxnb.mm_book_mxnb_private_key },
        # The cNGN maker's SolidRPC parameter: the same keyed endpoint, not mainnet.base.org (rate-limited, 2026-11-21).
        { name = "MM_RPC_URL", valueFrom = local.secret_arns_book_mxnb.mm_book_cngn_rpc_url },
      ]
      logConfiguration = local.log_options["market-maker-book-mxnb"]
    },
    {
      name      = "mxn-rate"
      image     = var.image_mxn_rate
      essential = true
      environment = [
        { name = "PORT", value = "8788" },
        { name = "MAX_AGE_SECONDS", value = "300" },
        # Bitso allows 60 public requests a minute per IP: 6
        { name = "REFRESH_SECONDS", value = "10" },
      ]
      healthCheck = {
        command     = ["CMD", "node", "-e", "fetch('http://127.0.0.1:8788/healthz').then(r=>process.exit(r.ok?0:1)).catch(()=>process.exit(1))"]
        interval    = 15
        timeout     = 5
        retries     = 3
        startPeriod = 10
      }
      logConfiguration = local.log_options["mxn-rate"]
    },
  ])

  lifecycle {
    precondition {
      condition = !contains(
        [for b in [[var.onchain_book_cngn_maker_book, local.mm_book_cngn_market_id], [var.onchain_book_v2_maker_book, local.mm_book_v2_market_id],
        [local.mm_book_mxnb_31mar27_book, local.mm_book_mxnb_31mar27_market_id]] : "${lower(b[0])}/${b[1]}"],
        "${lower(local.mm_book_mxnb_book)}/${local.mm_book_mxnb_market_id}"
      )
      error_message = "the MXNB maker would quote another maker's book and market."
    }
    precondition {
      condition = !contains(
        [var.onchain_book_cngn_maker_account_id, var.onchain_book_v2_maker_account_id, var.onchain_book_mxnb_31mar27_maker_account_id],
        var.onchain_book_mxnb_maker_account_id
      )
      error_message = "the MXNB maker's account is another book maker's: one account per maker."
    }
  }
}

resource "aws_ecs_service" "market_maker_book_mxnb" {
  count           = local.book_mxnb_enabled ? 1 : 0
  name            = "market-maker-book-mxnb"
  cluster         = aws_ecs_cluster.main.id
  task_definition = aws_ecs_task_definition.market_maker_book_mxnb[0].arn
  desired_count   = var.desired_count_market_maker_book_mxnb
  launch_type     = "FARGATE"

  deployment_minimum_healthy_percent = 0
  deployment_maximum_percent         = 100

  network_configuration {
    subnets          = aws_subnet.app[*].id
    security_groups  = [aws_security_group.app.id]
    assign_public_ip = false
  }
}
