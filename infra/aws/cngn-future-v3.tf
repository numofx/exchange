# cNGN futures on the v3 FutureAsset (risk-core deploy-cngn-future-v3.s.sol, docs/cngn-future-v3-runsheet.md): the
# /markets listing and one OnchainBook maker a series. Deployed 2026-12-20 (0xF3C4…867b); every switch below is still
# off, so this file plans nothing. Each is set by its own run-sheet step. Only cNGN-31MAR27 is here: December v3 is
# deployed but never booked, made or listed (owner's decision 2026-12-20; v2's cNGN-31DEC26 trades that day).
#
# MAKERS. As market-maker-book-cngn.tf's (#60): self-priced, the same cngn-rate sidecar (200 bps compares it with the
# INDEX, not the forward, so March's ~3% discount does not count against it), the same image. Each has its own wallet,
# account, service and logs: two makers on one key collide on nonces. #60 keeps quoting v2 to its 31 December cutoff.
#
# SIZE. March quotes half of #60's curve, 1,505 lots (~$1,000) a side, so one take can move the live 1-contract hedge.
# At 25% initial margin its 5-contract position cap needs ~$830: fund ~$1,350.

variable "cngn_v3_future_address" {
  description = "The v3 cNGN future (CNGN_FUTURE_V3.json .future). Empty until it is deployed: lists and quotes nothing."
  type        = string
  default     = "0xF3C43E126A007a735Bf4EA190bDaAD8709D8867b" # CNGN_FUTURE_V3.json .future, deployed 2026-12-20
  validation {
    condition     = var.cngn_v3_future_address == "" || can(regex("^0x[0-9a-fA-F]{40}$", var.cngn_v3_future_address))
    error_message = "cngn_v3_future_address is an address or empty."
  }
}

variable "cngn_v3_series" {
  description = "Each v3 cNGN series: its symbol and expiry, its OnchainBook v3 market, its maker's account, and whether /markets lists it."
  type = map(object({
    symbol           = string
    expiry           = number
    book_market_id   = string # CNGN_FUTURE_V3.json .series[].bookMarketId; empty until deployed
    maker_account_id = string # under MarginEngine v2, owned by the series' own wallet; empty creates no maker
    maker_dry_run    = bool
    listed           = bool
    curve            = string
    max_position     = number # lots of 1,000 cNGN
  }))
  default = {
    "31mar27" = {
      symbol           = "cNGN-31MAR27"
      expiry           = 1806501600 # Wed 2027-03-31 14:00 UTC, last trade 13:30
      book_market_id   = "6"        # cngn3-book, 2026-12-22 (disabled until cngn3-book-enable)
      maker_account_id = "80"       # 0xB3ED…fb3c's, 1,350 USDC (2026-12-22)
      maker_dry_run    = false      # live 2026-12-22 after dry run (preflight ok, mid 65,740)
      listed           = true       # 2026-12-22, after market 6 opened
      curve            = "58@0,69@34,83@69,100@103,120@137,144@172,173@206,208@240,250@275,300@309"
      max_position     = 5000
    }
  }
  validation {
    # 31dec26 is deployed but never booked, made or listed (owner's decision 2026-12-20; v2's cNGN-31DEC26 trades that
    # day): its keeper alone runs, on the ops box. propose_cngn_future_v3_batch.py BOOKED says the same.
    condition     = toset(keys(var.cngn_v3_series)) == toset(["31mar27"])
    error_message = "cngn_v3_series is keyed 31mar27 only: a series is turned on by its fields, not added here."
  }
  validation {
    condition     = alltrue([for s in var.cngn_v3_series : !s.listed || var.cngn_v3_future_address != ""])
    error_message = "A v3 cNGN series is listed without cngn_v3_future_address."
  }
  validation {
    condition     = alltrue([for s in var.cngn_v3_series : s.maker_account_id == "" || s.book_market_id != ""])
    error_message = "A v3 cNGN maker has an account and no book_market_id."
  }
  validation {
    condition     = length(distinct([for s in var.cngn_v3_series : s.maker_account_id if s.maker_account_id != ""])) == length([for s in var.cngn_v3_series : s if s.maker_account_id != ""])
    error_message = "Two v3 cNGN makers share an account: one account per maker."
  }
}

variable "desired_count_market_maker_book_cngn_v3" {
  description = "Replicas of each v3 cNGN book maker: one or zero. Operator-local in counts.auto.tfvars."
  type        = map(number)
  default     = { "31mar27" = 0 }
  validation {
    condition     = alltrue([for n in values(var.desired_count_market_maker_book_cngn_v3) : n == 0 || n == 1])
    error_message = "One OnchainBook maker per account."
  }
}

locals {
  cngn_v3_book   = "0x22B2c34c49Cf124D2eb8303F76b480470f36D3D1" # OnchainBook v3
  cngn_v3_makers = { for k, s in var.cngn_v3_series : k => s if s.maker_account_id != "" && var.image_cngn_rate != "" && var.image_market_maker_book_cngn != "" }

  # Every series /markets and the matcher list: future_series, then the v3 cNGN ones once listed.
  all_future_series = concat(
    [for s in var.future_series : { for k, v in s : k => v if v != null }],
    [for k in keys(var.cngn_v3_series) : {
      asset_address   = var.cngn_v3_future_address
      expiry          = var.cngn_v3_series[k].expiry
      manager_address = "0x0705219a1594d5Fc5dC2573da4082cAf3e1B0950"
      kind            = "linear"
      base_asset      = "cNGN"
      contract_size   = "1000000"
      amount_scale    = "1000000000000000" # 1,000 cNGN
      symbol          = var.cngn_v3_series[k].symbol
      close_only      = false
      taker_fee_bps   = 15 # the book's own (BOOK_TAKER_FEE), as v2's
    } if var.cngn_v3_series[k].listed],
  )

  # Each maker's own key, created in run-sheet step 4 and never printed. Read only once its maker exists.
  secret_arns_book_cngn_v3 = merge(
    { for k in keys(local.cngn_v3_makers) : "mm_book_cngn_v3_${k}_private_key" => "${local.ssm_arn_prefix}/numo/exchange/mm_book_cngn_v3_${k}_private_key" },
    length(local.cngn_v3_makers) == 0 ? {} : { mm_book_cngn_rpc_url = "${local.ssm_arn_prefix}/numo/exchange/mm_book_cngn_rpc_url" },
  )
}

resource "aws_ecs_task_definition" "market_maker_book_cngn_v3" {
  for_each                 = local.cngn_v3_makers
  family                   = "${var.name}-market-maker-book-cngn-v3-${each.key}"
  requires_compatibilities = ["FARGATE"]
  network_mode             = "awsvpc"
  cpu                      = 256
  memory                   = 512
  execution_role_arn       = aws_iam_role.execution.arn
  task_role_arn            = aws_iam_role.task.arn

  container_definitions = jsonencode([
    {
      name        = "market-maker-book-cngn-v3-${each.key}"
      image       = var.image_market_maker_book_cngn
      essential   = true
      entryPoint  = ["/app/book-maker"]
      stopTimeout = 90
      dependsOn   = [{ containerName = "cngn-rate", condition = "HEALTHY" }]

      environment = [
        { name = "MM_BOOK_ADDRESS", value = local.cngn_v3_book },
        { name = "MM_BOOK_MARKET_ID", value = each.value.book_market_id },
        { name = "MM_BOOK_ACCOUNT_ID", value = each.value.maker_account_id },
        { name = "MM_BOOK_REFERENCE_URL", value = "http://127.0.0.1:8787/usd-per-cngn" },
        { name = "MM_BOOK_REFERENCE_MAX_AGE_SECONDS", value = "300" },
        { name = "MM_BOOK_SELF_PRICED", value = "true" },
        # Rungs, half spread, skew and cadence are #60's (market-maker-book-cngn.tf)
        { name = "MM_BOOK_CURVE", value = each.value.curve },
        { name = "MM_BOOK_HALF_SPREAD_TICKS", value = "103" },
        { name = "MM_BOOK_MAX_POSITION_LOTS", value = tostring(each.value.max_position) },
        { name = "MM_BOOK_SKEW_TICKS_PER_LOT", value = "1" },
        { name = "MM_BOOK_MAX_SKEW_TICKS", value = "172" },
        { name = "MM_BOOK_TTL_SECONDS", value = "60" },
        { name = "MM_BOOK_REFRESH_SECONDS", value = "50" },
        { name = "MM_BOOK_REPRICE_TICKS", value = "7" },
        { name = "MM_BOOK_CUTOFF_SECONDS", value = "3600" },
        { name = "MM_BOOK_MAX_DIVERGENCE_BPS", value = "200" },
        { name = "MM_BOOK_POLL_SECONDS", value = "5" },
        { name = "MM_BOOK_DRY_RUN", value = tostring(each.value.maker_dry_run) },
        { name = "MM_SIGNER_BACKEND", value = "local" },
      ]
      secrets = [
        { name = "MM_OWNER_PRIVATE_KEY", valueFrom = local.secret_arns_book_cngn_v3["mm_book_cngn_v3_${each.key}_private_key"] },
        { name = "MM_RPC_URL", valueFrom = local.secret_arns_book_cngn_v3.mm_book_cngn_rpc_url },
      ]
      logConfiguration = local.log_options["market-maker-book-cngn-v3-${each.key}"]
    },
    {
      name      = "cngn-rate"
      image     = var.image_cngn_rate
      essential = true
      environment = [
        { name = "PORT", value = "8787" },
        { name = "MAX_AGE_SECONDS", value = "300" },
        { name = "REFRESH_SECONDS", value = "30" },
      ]
      healthCheck = {
        command     = ["CMD", "node", "-e", "fetch('http://127.0.0.1:8787/healthz').then(r=>process.exit(r.ok?0:1)).catch(()=>process.exit(1))"]
        interval    = 15
        timeout     = 5
        retries     = 3
        startPeriod = 10
      }
      logConfiguration = local.log_options["cngn-rate-v3-${each.key}"]
    },
  ])

  lifecycle {
    precondition {
      condition     = !contains([local.mm_book_cngn_market_id, local.mm_book_v2_market_id, local.mm_book_mxnb_market_id, local.mm_book_mxnb_31mar27_market_id], each.value.book_market_id)
      error_message = "a v3 cNGN maker would quote another maker's book market."
    }
    precondition {
      condition = !contains([var.onchain_book_cngn_maker_account_id, var.onchain_book_v2_maker_account_id, var.onchain_book_mxnb_maker_account_id,
      var.onchain_book_mxnb_31mar27_maker_account_id], each.value.maker_account_id)
      error_message = "a v3 cNGN maker's account is another book maker's: one account per maker."
    }
  }
}

resource "aws_ecs_service" "market_maker_book_cngn_v3" {
  for_each        = local.cngn_v3_makers
  name            = "market-maker-book-cngn-v3-${each.key}"
  cluster         = aws_ecs_cluster.main.id
  task_definition = aws_ecs_task_definition.market_maker_book_cngn_v3[each.key].arn
  desired_count   = lookup(var.desired_count_market_maker_book_cngn_v3, each.key, 0)
  launch_type     = "FARGATE"

  deployment_minimum_healthy_percent = 0
  deployment_maximum_percent         = 100

  network_configuration {
    subnets          = aws_subnet.app[*].id
    security_groups  = [aws_security_group.app.id]
    assign_public_ip = false
  }
}
