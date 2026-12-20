resource "aws_ecs_cluster" "main" {
  name = var.name

  setting {
    name  = "containerInsights"
    value = "enabled"
  }
}

locals {
  # Every engine a listed series is margined under, beside the perp SRM: v1 (cngn_future_manager_address) and each
  # future_series' manager (v2). Accounts are probed through their own manager and the wrappers' backing sums
  # totalPosition across these, so an engine missing here would leave its accounts unwatched and its escrow
  # positions uncounted (a false BACKING MISMATCH once anything is deposited under it).
  #
  # MarginEngine v1 by its address: its series is delisted (2026-11-19, cngn_future_* empty) but the engine still holds
  # escrow credit (0.000001 cNGN), and the wrapper check sums every engine's.
  margin_engine_v1 = "0xA19E296021c9DF25b90D96C2A0793CC3D0800758"
  canary_other_managers = distinct([
    for a in compact(concat([local.margin_engine_v1, var.cngn_future_manager_address], [for s in local.all_future_series : s.manager_address])) : lower(a)
  ])
  # The makers' accounts, each only once it is set: spot (#34), the v1 future (#32), EURC-USDC (#36), and the v2
  # futures (#39 cNGN-30NOV26, #40 EURC-30NOV26), and the options maker (market-maker-options.tf), whose getMargin
  # also walks the vol and forward feeds an option settlement needs. An empty id would be a check of nothing.
  #
  # The v1 future's maker (#32) only while it is set to run: it was stopped and emptied into the v2 makers on
  # 2026-10-31 (desired_count_market_maker_future 0), and from 2026-11-01 00:31 UTC its $0 held kept the canary red on
  # its value floor ("too little held for getMargin on it to prove anything") for 27 hours, so a real settlement
  # failure on any other account would have read as the same red. A running maker's account is always watched.
  canary_accounts = compact(concat(
    # The spot makers (#42, #43) likewise since 2026-11-19, when both were stopped and emptied: $0 accounts read red.
    [var.desired_count_market_maker > 0 ? var.mm_subaccount_id : "", var.desired_count_market_maker_future > 0 ? var.mm_future_subaccount_id : "",
    var.desired_count_market_maker_eurc > 0 ? var.mm_eurc_subaccount_id : ""],
    # The v2 futures makers (#39, #40) only while they run: both were stopped and emptied into the book makers on
    # 2026-11-17/18, and #40's $10.33 sat 33 cents over the value floor. The book makers (#60 cNGN, #58 EURC) hold
    # the size since and run on the ops box, so they are watched whatever their ECS count (the box canary too).
    [for k in sort(keys(var.mm_future_v2_subaccount_ids)) : var.desired_count_market_maker_future_v2[k] > 0 ? var.mm_future_v2_subaccount_ids[k] : ""],
    [var.onchain_book_cngn_maker_account_id, var.onchain_book_v2_maker_account_id],
    # The MXNB book maker (#77, 1,000 USDC) likewise, whatever its ECS count.
    [var.onchain_book_mxnb_maker_account_id],
    # The MXNB-31MAR27 maker once its account exists (empty until then: compact drops it).
    [var.onchain_book_mxnb_31mar27_maker_account_id],
    # The v3 cNGN makers likewise (cngn-future-v3.tf).
    [for k in sort(keys(local.cngn_v3_makers)) : local.cngn_v3_makers[k].maker_account_id],
    [var.mm_options_subaccount_id],
  ))
}

resource "aws_cloudwatch_log_group" "tasks" {
  # market-maker-eurc and the v2 futures makers only once their image is set (market-maker-eurc.tf,
  # market-maker-future-v2.tf), so an unset maker plans nothing.
  for_each = toset(concat(
    ["markets-service", "matcher", "execution-service", "migrate", "market-maker", "market-maker-perp", "market-maker-future"],
    var.image_market_maker_eurc == "" ? [] : ["market-maker-eurc"],
    var.image_market_maker_book == "" ? [] : ["market-maker-book"],
    var.image_market_maker_book_v2 == "" ? [] : ["market-maker-book-v2"],
    local.book_cngn_enabled ? ["market-maker-book-cngn", "cngn-rate"] : [],
    local.book_mxnb_enabled ? ["market-maker-book-mxnb", "mxn-rate"] : [],
    local.book_mxnb_31mar27_enabled ? ["market-maker-book-mxnb-31mar27", "mxn-rate-31mar27"] : [],
    flatten([for k in keys(local.cngn_v3_makers) : ["market-maker-book-cngn-v3-${k}", "cngn-rate-v3-${k}"]]),
    [for k in keys(local.mm_future_v2_enabled) : "market-maker-future-v2-${k}"],
    [for k in keys(local.mm_options_enabled) : "market-maker-${k}"],
  ))
  name              = "/ecs/${var.name}/${each.key}"
  retention_in_days = 30
}

# ------------------------------------------------------------------------- IAM

data "aws_iam_policy_document" "task_assume" {
  statement {
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["ecs-tasks.amazonaws.com"]
    }
  }
}

resource "aws_iam_role" "execution" {
  name               = "${var.name}-task-execution"
  assume_role_policy = data.aws_iam_policy_document.task_assume.json
}

resource "aws_iam_role_policy_attachment" "execution_managed" {
  role       = aws_iam_role.execution.name
  policy_arn = "arn:aws:iam::aws:policy/service-role/AmazonECSTaskExecutionRolePolicy"
}

# Only the execution role reads secrets, and only these three. The task role below
# gets nothing — none of these containers call AWS APIs at runtime.
data "aws_iam_policy_document" "read_secrets" {
  statement {
    actions = local.use_ssm ? ["ssm:GetParameters"] : ["secretsmanager:GetSecretValue"]
    resources = concat(values(local.secret_arns), values(local.secret_arns_book_v2), values(local.secret_arns_book_cngn),
    values(local.secret_arns_book_mxnb), values(local.secret_arns_book_mxnb_31mar27), values(local.secret_arns_book_cngn_v3))
  }
  statement {
    actions   = ["kms:Decrypt"]
    resources = ["*"]
    condition {
      test     = "StringEquals"
      variable = "kms:ViaService"
      values   = [local.use_ssm ? "ssm.${var.region}.amazonaws.com" : "secretsmanager.${var.region}.amazonaws.com"]
    }
  }
}

resource "aws_iam_role_policy" "execution_secrets" {
  name   = "read-task-secrets"
  role   = aws_iam_role.execution.id
  policy = data.aws_iam_policy_document.read_secrets.json
}

resource "aws_iam_role" "task" {
  name               = "${var.name}-task"
  assume_role_policy = data.aws_iam_policy_document.task_assume.json
}

# ------------------------------------------------------------- task definitions

locals {
  # TRADE_MODULE_ADDRESS and QUOTE_ASSET_ADDRESS are a pair: the second is the first's
  # quoteAsset(). They must move together, in one apply, or the funding check reads a ledger
  # the trade does not touch. See variables.tf for the two valid combinations.
  chain_env = [
    { name = "CHAIN_ID", value = var.chain_id },
    { name = "MATCHING_ADDRESS", value = var.matching_address },
    { name = "TRADE_MODULE_ADDRESS", value = var.trade_module_address },
    { name = "QUOTE_ASSET_ADDRESS", value = var.quote_asset_address },
    { name = "CASH_ASSET_ADDRESS", value = var.cash_asset_address },
  ]

  # The futures series, for the api and the matcher alike: one list, so the two cannot disagree on
  # which series exist.
  future_env = concat([
    { name = "CNGN_FUTURE_ASSET_ADDRESS", value = var.cngn_future_asset_address },
    { name = "CNGN_FUTURE_EXPIRY", value = var.cngn_future_expiry },
    { name = "CNGN_FUTURE_MANAGER_ADDRESS", value = var.cngn_future_manager_address },
    # The perp close-only, here so the api (intake) and the matcher (fills) cannot disagree on it.
    # It describes a listed perp: with the perp delisted (no asset) markets-service refuses it set.
    { name = "CNGN_PERP_CLOSE_ONLY", value = tostring(var.cngn_perp_asset_address != "" && var.cngn_perp_close_only) },
  ], local.future_series_env)

  # CNGN_FUTURE_CLOSE_ONLY and FUTURE_SERIES are absent rather than false or empty while unused, so both
  # task definitions stay as they are until they are set (a matcher redeploy is a ~70 s matching gap).
  # Null fields are dropped from each series: markets-service reads an absent one as its default.
  future_series_env = concat(
    var.cngn_future_close_only ? [{ name = "CNGN_FUTURE_CLOSE_ONLY", value = "true" }] : [],
    length(local.all_future_series) == 0 ? [] : [{
      name  = "FUTURE_SERIES"
      value = jsonencode(local.all_future_series)
    }],
    # OPTION_SERIES likewise: absent while empty, so listing options is the one apply that changes both task definitions.
    length(var.option_series) == 0 ? [] : [{
      name  = "OPTION_SERIES"
      value = jsonencode([for s in var.option_series : { for k, v in s : k => v if v != null }])
    }],
  )

  # The OnchainBook whose fills the matcher indexes onto the series' tape (markets-service README, OnchainBook fills).
  # Matcher only. Absent while unset, so neither task definition changes until the book is deployed and both are set.
  # v2 (spec C4, ONCHAIN_BOOK_V2.json) beside v1, each with its own indexer and cursor; needs markets 9780841 or later.
  onchain_book_env = concat(
    var.onchain_book_address == "" ? [] : [
      { name = "ONCHAIN_BOOK_ADDRESS", value = var.onchain_book_address },
      { name = "ONCHAIN_BOOK_START_BLOCK", value = tostring(var.onchain_book_start_block) },
    ],
    var.onchain_book_v2_address == "" ? [] : [
      { name = "ONCHAIN_BOOK_V2_ADDRESS", value = var.onchain_book_v2_address },
      { name = "ONCHAIN_BOOK_V2_START_BLOCK", value = tostring(var.onchain_book_v2_start_block) },
    ],
    var.onchain_book_cngn_address == "" ? [] : [
      { name = "ONCHAIN_BOOK_CNGN_ADDRESS", value = var.onchain_book_cngn_address },
      { name = "ONCHAIN_BOOK_CNGN_START_BLOCK", value = tostring(var.onchain_book_cngn_start_block) },
    ],
    var.onchain_book_v3_address == "" ? [] : [
      { name = "ONCHAIN_BOOK_V3_ADDRESS", value = var.onchain_book_v3_address },
      { name = "ONCHAIN_BOOK_V3_START_BLOCK", value = tostring(var.onchain_book_v3_start_block) },
    ],
  )

  # EURC-USDC spot, for the api and the matcher alike, and only once the escrow exists. Absent rather than
  # empty when unset: an EURC_SPOT_ASSET_ADDRESS="" entry would read the same to markets-service (not listed)
  # but change both task definitions, and a matcher redeploy is a ~70 s matching gap (with-matcher-mute.sh).
  eurc_spot_env = var.eurc_spot_asset_address == "" ? [] : [
    { name = "EURC_SPOT_ASSET_ADDRESS", value = var.eurc_spot_asset_address },
  ]

  # Signed OnchainBook takes through BookTakeModule (contracts/execution, 2026-11-19): POST /book-takes on the API,
  # POST /book-take on execution-service, which submits them. Absent while book_take_module_address is empty.
  # The books the makers quote are the books the app takes on: one source, so the v3 cutover (both makers' book set to
  # v3, docs/onchain-book-v3-runsheet.md step 8) moves BOOK_TAKE_BOOKS in the same apply. distinct: one book then (set both to the
  # same spelling).
  book_take_books = join(",", distinct([var.onchain_book_v2_maker_book, var.onchain_book_cngn_maker_book]))
  # The BaiBai PropVault /integrations serves as the cNGN_USDC spot pair (markets bfe6e4b8+). API only: nothing else
  # reads it. Absent while the vault address is empty, so the task definition does not change.
  markets_propamm_env = var.propamm_vault_address == "" ? [] : [
    { name = "PROPAMM_VAULT_ADDRESS", value = var.propamm_vault_address },
    { name = "PROPAMM_BASE_ADDRESS", value = var.propamm_base_address },
    { name = "PROPAMM_QUOTE_ADDRESS", value = var.propamm_quote_address },
    { name = "PROPAMM_START_BLOCK", value = tostring(var.propamm_start_block) },
  ]

  markets_book_take_env = var.book_take_module_address == "" ? [] : [
    { name = "BOOK_TAKE_MODULE_ADDRESS", value = var.book_take_module_address },
    { name = "BOOK_TAKE_BOOKS", value = local.book_take_books },
    { name = "EXECUTOR_BOOK_TAKE_URL", value = "http://execution-service.${var.internal_namespace}:8081/book-take" },
  ]
  execution_book_take_env = var.book_take_module_address == "" ? [] : [
    { name = "BOOK_TAKE_MODULE_ADDRESS", value = var.book_take_module_address },
    { name = "BOOK_TAKE_BOOKS", value = local.book_take_books },
  ]

  # BookCustodian relay (POST /custodian on both services). Needs the book-take books, so absent without them too.
  custodian_assets = join(",", [var.cngn_perp_cash_address, var.eurc_spot_asset_address])
  markets_custodian_env = var.custodian_address == "" || var.book_take_module_address == "" ? [] : [
    { name = "CUSTODIAN_ADDRESS", value = var.custodian_address },
    { name = "CUSTODIAN_ASSETS", value = local.custodian_assets },
    { name = "CUSTODIAN_DEPLOY_BLOCK", value = tostring(var.custodian_deploy_block) },
    { name = "EXECUTOR_CUSTODIAN_URL", value = "http://execution-service.${var.internal_namespace}:8081/custodian" },
  ]
  execution_custodian_env = var.custodian_address == "" || var.book_take_module_address == "" ? [] : [
    { name = "CUSTODIAN_ADDRESS", value = var.custodian_address },
    { name = "CUSTODIAN_MANAGER", value = var.deposit_manager_address },
    { name = "CUSTODIAN_ASSETS", value = local.custodian_assets },
  ]

  # Spot delisted (2026-11-19, owner): off /markets and the matcher, no orders, while the escrows stay deposit and
  # withdrawal assets (cNGN and EURC are futures collateral too). Absent while false, like eurc_spot_env.
  spot_delist_env = concat(
    var.cngn_spot_delisted ? [{ name = "CNGN_SPOT_DELISTED", value = "true" }] : [],
    var.eurc_spot_delisted ? [{ name = "EURC_SPOT_DELISTED", value = "true" }] : [],
  )

  # What signed withdrawals may pay out of: one list for markets-service (which verifies) and
  # execution-service (which submits), so the two cannot disagree. compact drops the EURC escrow while it is
  # unset, so the string is the one both services had before EURC existed.
  withdrawal_asset_addresses = join(",", compact(concat(
    [var.quote_asset_address, var.cngn_spot_asset_address, var.cngn_perp_cash_address, var.eurc_spot_asset_address],
    var.legacy_withdrawal_asset_addresses,
  )))

  log_options = { for k, g in aws_cloudwatch_log_group.tasks : k => {
    logDriver = "awslogs"
    options = {
      "awslogs-group"         = g.name
      "awslogs-region"        = var.region
      "awslogs-stream-prefix" = "ecs"
    }
  } }
}

# SERVICE_MODE is baked into each definition rather than defaulted at runtime. Nothing
# reads it yet: the binary that runs is chosen by the entryPoint override alone, so
# today this is documentation. It becomes load-bearing when the boot guard lands and
# can assert that the declared mode and the entrypoint agree, which is what would stop
# a mislabelled definition from quietly booting a second API server with no matcher
# behind it.

resource "aws_ecs_task_definition" "markets" {
  family                   = "${var.name}-markets-service"
  requires_compatibilities = ["FARGATE"]
  network_mode             = "awsvpc"
  cpu                      = 512
  memory                   = 1024
  execution_role_arn       = aws_iam_role.execution.arn
  task_role_arn            = aws_iam_role.task.arn

  container_definitions = jsonencode([{
    name         = "markets-service"
    image        = var.image_markets
    essential    = true
    portMappings = [{ containerPort = 8080, protocol = "tcp" }]

    environment = concat(local.chain_env, [
      { name = "SERVICE_MODE", value = "api" },
      { name = "API_ADDR", value = ":8080" },
      { name = "CNGN_SPOT_ASSET_ADDRESS", value = var.cngn_spot_asset_address },
      { name = "SPOT_MARGIN_MANAGER_ADDRESS", value = var.spot_margin_manager_address },
      { name = "CNGN_PERP_ASSET_ADDRESS", value = var.cngn_perp_asset_address },
      { name = "CNGN_PERP_TRADE_MODULE_ADDRESS", value = var.cngn_perp_trade_module_address },
      { name = "CNGN_PERP_CASH_ADDRESS", value = var.cngn_perp_cash_address },
      { name = "CNGN_PERP_SRM_ADDRESS", value = var.cngn_perp_srm_address },
      { name = "CNGN_PERP_COLLATERAL_ADDRESS", value = var.cngn_perp_collateral_address },
      { name = "INDEX_LAG_GATE", value = var.index_lag_gate ? "true" : "false" },
      { name = "INDEX_LAG_MAX_BPS", value = tostring(var.index_lag_max_bps) },
      { name = "INDEX_STATUS_MAX_AGE", value = var.index_status_max_age },

      # Every one of these was set on Railway and every one has a code default that
      # differs from it or is empty. Omitting them silently relaxed the service:
      # ENFORCE_ORDER_SIGNATURES and ENFORCE_CANCEL_SIGNATURES default to false, so
      # an order with an unverifiable signature would rest on the book as depth that
      # can never settle, and a cancel would be honoured without proving ownership.
      # They are stated here rather than left to defaults so a missing variable can
      # never quietly weaken enforcement again.
      { name = "ENFORCE_ORDER_SIGNATURES", value = "true" },
      # 2026-12-13: the makers quote the OnchainBook; an order posted to the off-chain matcher rests unfilled. POST
      # /orders answers 410; cancels, reads and the matcher's book indexing are unaffected.
      { name = "OFFCHAIN_ORDERS_CLOSED", value = "true" },
      { name = "ENFORCE_CANCEL_SIGNATURES", value = "true" },
      { name = "ENFORCE_MATCHING_CUSTODY", value = "true" },
      { name = "ENFORCE_ACTION_DATA_INVARIANTS", value = "true" },
      { name = "CANCEL_PROTECTED_ORDER_ID_PREFIXES", value = var.cancel_protected_order_id_prefixes },

      # Empty means same-origin only, which rejects the browser app's websocket and
      # takes the live order book down without any error the API would surface.
      { name = "WS_ALLOWED_ORIGINS", value = var.ws_allowed_origins },

      # Signed withdrawals (POST /withdrawals): verified here, submitted by execution-service.
      # EXECUTOR_WITHDRAW_TIMEOUT must outlast execution-service's WITHDRAWAL_RECEIPT_TIMEOUT_MS (30s).
      { name = "WITHDRAWAL_MODULE_ADDRESS", value = var.withdrawal_module_address },
      { name = "WITHDRAWAL_ASSET_ADDRESSES", value = local.withdrawal_asset_addresses },
      { name = "EXECUTOR_WITHDRAW_URL", value = "http://execution-service.${var.internal_namespace}:8081/withdraw" },
      { name = "EXECUTOR_WITHDRAW_TIMEOUT", value = "45s" },
      # The books' addresses here too (not indexed by the API: only the matcher runs book indexers): GET /book-orders and
      # /book-depth's resting levels answer for the books the matcher indexes (OnchainBook v3, 2026-12-01).
    ], local.future_env, local.markets_deposit_env, local.eurc_spot_env, local.spot_delist_env, local.markets_book_take_env, local.markets_custodian_env, local.onchain_book_env, local.markets_propamm_env)

    secrets = [
      { name = "INDEX_STATUS_TOKEN", valueFrom = local.secret_arns.index_status_token },
      { name = "DATABASE_URL", valueFrom = local.secret_arns.database_url },
      { name = "CHAIN_RPC_URL", valueFrom = local.secret_arns.rpc_url },
      { name = "CHAIN_RPC_FALLBACK_URL", valueFrom = local.secret_arns.rpc_fallback_url },
    ]

    healthCheck = {
      command     = ["CMD", "/app/api", "-healthcheck"]
      interval    = 15
      timeout     = 5
      retries     = 3
      startPeriod = 20
    }

    logConfiguration = local.log_options["markets-service"]
  }])
}

resource "aws_ecs_task_definition" "matcher" {
  family                   = "${var.name}-matcher"
  requires_compatibilities = ["FARGATE"]
  network_mode             = "awsvpc"
  cpu                      = 512
  memory                   = 1024
  execution_role_arn       = aws_iam_role.execution.arn
  task_role_arn            = aws_iam_role.task.arn

  container_definitions = jsonencode([{
    name       = "matcher"
    image      = var.image_markets # same image, a different binary
    essential  = true
    entryPoint = ["/app/matcher"]

    environment = concat(local.chain_env, [
      { name = "SERVICE_MODE", value = "matcher" },
      { name = "CNGN_SPOT_ASSET_ADDRESS", value = var.cngn_spot_asset_address },
      { name = "SPOT_MARGIN_MANAGER_ADDRESS", value = var.spot_margin_manager_address },
      { name = "CNGN_PERP_ASSET_ADDRESS", value = var.cngn_perp_asset_address },
      { name = "CNGN_PERP_TRADE_MODULE_ADDRESS", value = var.cngn_perp_trade_module_address },
      { name = "CNGN_PERP_CASH_ADDRESS", value = var.cngn_perp_cash_address },
      { name = "CNGN_PERP_SRM_ADDRESS", value = var.cngn_perp_srm_address },
      { name = "CNGN_PERP_COLLATERAL_ADDRESS", value = var.cngn_perp_collateral_address },
      { name = "MATCHER_POLL_INTERVAL", value = var.matcher_poll_interval },
      # Must exceed execution-service's RECEIPT_TIMEOUT_MS (60s). See that setting.
      { name = "EXECUTOR_TIMEOUT", value = "90s" },
      # Hostname preserved from Railway — see internal_namespace.
      { name = "EXECUTOR_URL", value = "http://execution-service.${var.internal_namespace}:8081/execute" },
      { name = "MATCHER_HEALTH_ADDR", value = ":8082" },
    ], local.future_env, local.eurc_spot_env, local.spot_delist_env, local.onchain_book_env)

    secrets = [
      { name = "DATABASE_URL", valueFrom = local.secret_arns.database_url },
      { name = "CHAIN_RPC_URL", valueFrom = local.secret_arns.rpc_url },
      { name = "CHAIN_RPC_FALLBACK_URL", valueFrom = local.secret_arns.rpc_fallback_url },
      # Settlement failures post here (internal/matching/settlement_alert.go): the canary's channel.
      { name = "ALERT_WEBHOOK_URL", valueFrom = local.secret_arns.alert_webhook_url },
    ]

    # The matcher answers its own /healthz (503 once its tick loop has stalled for two minutes); the
    # probe is the binary itself, the image having no shell. With minimum healthy 0 a failing probe
    # has ECS stop the task and start a fresh one. The pager watches the same heartbeat through
    # markets-service /health from outside the cluster (check_perp_pager.py, matcher-dead).
    healthCheck = {
      command     = ["CMD", "/app/matcher", "-healthcheck"]
      interval    = 30
      timeout     = 5
      retries     = 3
      startPeriod = 60
    }

    logConfiguration = local.log_options["matcher"]
  }])

  # The book's fills are indexed from its deploy block; markets-service refuses an address without one, which here
  # would be a matcher that cannot start.
  lifecycle {
    precondition {
      condition     = var.onchain_book_address == "" || var.onchain_book_start_block > 0
      error_message = "onchain_book_start_block (the book's deploy block) is required with onchain_book_address."
    }
    precondition {
      condition     = var.onchain_book_v2_address == "" || var.onchain_book_v2_start_block > 0
      error_message = "onchain_book_v2_start_block (ONCHAIN_BOOK_V2.json deployBlock) is required with onchain_book_v2_address."
    }
    precondition {
      condition     = var.onchain_book_v2_address == "" || lower(var.onchain_book_v2_address) != lower(var.onchain_book_address)
      error_message = "onchain_book_v2_address is the v1 book: one indexer per book."
    }
    precondition {
      condition     = var.onchain_book_cngn_address == "" || var.onchain_book_cngn_start_block > 0
      error_message = "onchain_book_cngn_start_block (the cNGN book's create block) is required with onchain_book_cngn_address."
    }
    precondition {
      condition = var.onchain_book_cngn_address == "" || !contains(
        [lower(var.onchain_book_address), lower(var.onchain_book_v2_address)], lower(var.onchain_book_cngn_address)
      )
      error_message = "onchain_book_cngn_address is an EURC book: one indexer per book."
    }
    precondition {
      condition     = var.onchain_book_v3_address == "" || var.onchain_book_v3_start_block > 0
      error_message = "onchain_book_v3_start_block (ONCHAIN_BOOK_V3.json deployBlock) is required with onchain_book_v3_address."
    }
    precondition {
      condition = var.onchain_book_v3_address == "" || !contains(
        [lower(var.onchain_book_address), lower(var.onchain_book_v2_address), lower(var.onchain_book_cngn_address)],
        lower(var.onchain_book_v3_address)
      )
      error_message = "onchain_book_v3_address is an earlier book: one indexer per book."
    }
  }
}

resource "aws_ecs_task_definition" "execution" {
  # Signing with a key that does not exist is caught here rather than as an index error on
  # aws_kms_key.executor[0], and at plan time rather than after the task is registered. The order
  # matters because the wrong one strands the venue: with PRIVATE_KEY dropped and no key to sign
  # with, execution-service fails its config schema at boot and settles nothing.
  lifecycle {
    precondition {
      condition     = !var.executor_kms_signing || var.executor_kms_enabled
      error_message = "executor_kms_signing requires executor_kms_enabled: apply the key first, authorise its address with Matching.setTradeExecutor, then switch signing on."
    }
  }

  family                   = "${var.name}-execution-service"
  requires_compatibilities = ["FARGATE"]
  network_mode             = "awsvpc"
  cpu                      = 256
  memory                   = 512
  execution_role_arn       = aws_iam_role.execution.arn
  task_role_arn            = aws_iam_role.task.arn

  container_definitions = jsonencode([{
    name      = "execution-service"
    image     = var.image_execution
    essential = true
    # Long enough for an in-flight settlement to finish its send and receipt wait (RECEIPT_TIMEOUT_MS, 60s) after
    # SIGTERM; shutdown.ts drains instead of exiting. Fargate's maximum. The default (30s) SIGKILLed mid-send.
    stopTimeout  = 120
    portMappings = [{ containerPort = 8081, protocol = "tcp" }]

    environment = concat(local.chain_env, [
      { name = "PORT", value = "8081" },
      { name = "HOST", value = "0.0.0.0" },
      # The receipt wait is bounded here rather than left at viem's 180s default,
      # because EXECUTOR_TIMEOUT on the matcher (90s, below) must outlast it. If the
      # matcher gave up first, the transaction would still be in flight, the pair
      # would be released, and the retry would simulate against a nonce whose fill
      # had not landed -- passing, and broadcasting a second verifyAndMatch for a
      # fill already on the wire. 60s < 90s keeps that window closed.
      { name = "RECEIPT_TIMEOUT_MS", value = "60000" },
      # Still false. The two hazards that made it dangerous are closed: a reverted
      # receipt now comes back as accepted: false rather than a recorded fill, and a
      # receipt-wait timeout comes back as an UNKNOWN outcome, on which the matcher
      # declines to release the pair rather than retrying a transaction that may
      # still mine.
      #
      # The remaining cost of turning it on is operational, not correctness: an
      # unknown outcome strands both orders in `matching` until someone resolves
      # them against the chain, and there is no tooling for that yet. No tx_hash is
      # persisted on the fill row either, so the resolution is manual.
      { name = "WAIT_FOR_RECEIPT", value = "false" },
      # DRY_RUN was unset on Railway and defaulted. Stated explicitly here so the
      # value is a decision rather than a default nobody chose.
      { name = "DRY_RUN", value = "false" },
      # The USDCcNGN-PERP module, settled alongside TRADE_MODULE_ADDRESS. Empty: perp fills refused.
      { name = "PERP_TRADE_MODULE_ADDRESS", value = var.cngn_perp_trade_module_address },

      # Signed withdrawals (POST /withdraw). Only these assets may be paid out (the perp's cash too,
      # once it is configured), and
      # markets-service's EXECUTOR_WITHDRAW_TIMEOUT (45s) must outlast the receipt wait.
      { name = "WITHDRAWAL_MODULE_ADDRESS", value = var.withdrawal_module_address },
      { name = "WITHDRAWAL_ASSET_ADDRESSES", value = local.withdrawal_asset_addresses },
      { name = "WITHDRAWAL_RECEIPT_TIMEOUT_MS", value = "30000" },

      # Settlement canary. Calls StandardManager.getMargin against a real subaccount on a
      # timer and reports the result in /healthz. It exists because the 2026-09-01 feed
      # outage was silent for 6.8 days: services healthy, orders matching, every on-chain
      # settlement reverting.
      #
      # The account ids matter. An empty subaccount has no market holding, so the manager
      # reads no spot feed and the check passes while proving nothing -- and getMargin on an id
      # that was never opened passes too. Since the MarginEngine cutover (2026-10-13/14) the live
      # makers sit under the engine: the spot maker (mm_subaccount_id, 34) and the futures maker
      # (mm_future_subaccount_id, 32). The perp maker's 24 was emptied when the perp went close-only,
      # so it is no longer watched. Read from the variables the makers themselves use, so a repoint
      # cannot leave the canary watching an emptied account. Each account is probed through its own
      # manager, and wrapper backing sums the SRM's credit and the engine's (OTHER_MANAGERS): with
      # the SRM alone, the cNGN escrow read 396,131.97 cNGN short for five days while backed 1:1. Since
      # 2026-10-31 that includes MarginEngine v2 and its makers' accounts (#60, #58 since 2026-12-02): see local.canary_*.
      { name = "SETTLEMENT_CANARY_MANAGER", value = var.cngn_perp_srm_address },
      { name = "SETTLEMENT_CANARY_OTHER_MANAGERS", value = join(",", local.canary_other_managers) },
      { name = "SETTLEMENT_CANARY_ACCOUNTS", value = join(",", local.canary_accounts) },
      { name = "SETTLEMENT_CANARY_INTERVAL_MS", value = "60000" },
      # Re-alert after 30 consecutive failing checks (30 minutes at a 60s interval), so one
      # dropped webhook is not silence for the whole outage.
      { name = "SETTLEMENT_CANARY_ALERT_REPEAT_CHECKS", value = "30" },

      # netSettledCash pinned to its live value rather than required to be zero. CashAsset's
      # _getTotalCash SUBTRACTS netSettledCash, so settled cash is excluded from what must be
      # backed -- and donateBalance burns against that same quantity, so a max donate from the
      # account owner burns exactly 0 (verified on a Base fork). Requiring zero would page
      # forever about a value no available call can change. A MOVEMENT means a manager printed
      # or burned settled cash, which is the event worth waking someone for.
      #
      # This makes the canary prove "not insolvent by CashAsset's own accounting", NOT 1:1
      # backing. The wrapper invariant is the one that proves 1:1, and it covers only the
      # wrapped assets.
      #
      # 0 is the perp CashAsset's live value (read 2026-10-09). The retired spot CashAsset's pin
      # was 13682574719999999999990057939082285597678; it is not this one's.
      { name = "SETTLEMENT_CANARY_EXPECTED_NET_SETTLED_CASH", value = "0" },

      # STANDING EXCEPTION, 2026-09-10. The wrapped-USDC contract permanently holds 5.000000
      # USDC more than it has credited, from tx 0xfcf33112414f44cc53c493e28da4ec57cde8d029ac
      # 3920144aceab23dbe5656b (block 51125714): a plain ERC20 transfer sent through MPCVault's
      # "Send USDC" flow during the cutover, where the intended deposit(15, 5000000) had nowhere
      # to put its calldata. Unrecoverable -- WrappedERC20Asset exposes only deposit and
      # withdraw, both strictly 1:1, has no rescue path, and is not behind a proxy.
      #
      # PINNED, not tolerated: healthy at exactly +5e18, red the moment it moves either way.
      # Widening this to "over-backed is fine" would discard the property that caught the
      # transfer within minutes of it happening.
      #
      # Kept, but inert since the canary moved to the perp SRM: wrappers are discovered from the
      # configured manager's whitelist, and this one belongs to the retired spot stack.
      { name = "SETTLEMENT_CANARY_WRAPPER_EXCEPTIONS", value = "0x364058aFF6f36E01505fB2Cc870f8B6BD4835e84:5000000000000000000" },

      # The fee path. Subaccount 22 is the live TradeModule's feeRecipient(), vault-owned and
      # deliberately NOT in Matching custody, so ownership stays checkable. The quote asset is
      # the perp CashAsset, which needs no positive allowance to credit a fee; the canary skips
      # that leg for a cash quote asset and still checks the owner and reports accrual. Account
      # 17 is the retired wrapped-quote module's recipient.
      { name = "SETTLEMENT_CANARY_FEE_SUBACCOUNT", value = "22" },
      { name = "SETTLEMENT_CANARY_FEE_OWNER", value = "0x1dcA42ab54Bd3862853A821F84B29BF65245F435" },
      { name = "SETTLEMENT_CANARY_FEE_MODULE", value = var.cngn_perp_trade_module_address },
      { name = "SETTLEMENT_CANARY_FEE_QUOTE_ASSET", value = var.cngn_perp_cash_address },
      # Reporting, not liveness. Restarting this container does not refresh a stale oracle,
      # and failing the health check would pull the API out of the target group and flap
      # tasks while the real fault sits off-box. The canary's job is to make the halt
      # visible; the alerting on it is numo-settlement-canary.timer on the ops box.
      { name = "SETTLEMENT_CANARY_FAILS_HEALTHCHECK", value = "false" },
      ],
      # The KMS key id is an ARN, not a secret: the key material never leaves KMS, and using it is
      # gated by the task role's kms:Sign grant rather than by knowing its name. Gated on
      # executor_kms_signing, NOT on the key existing -- creating a key must not change how the
      # running service signs. Never alongside PRIVATE_KEY; the service refuses both at boot.
      var.executor_kms_signing ? [{ name = "EXECUTOR_KMS_KEY_ID", value = aws_kms_key.executor[0].arn }] : [],
      # Sponsored deposits; empty unless deposits_enabled (deposits.tf).
      local.execution_deposit_env,
      # Signed OnchainBook takes; empty unless book_take_module_address.
      local.execution_book_take_env,
      # BookCustodian relay; empty unless custodian_address.
      local.execution_custodian_env,
    )

    secrets = concat(
      # No PRIVATE_KEY path any more: the stored key was deleted once the KMS address was
      # authorised and the old one revoked on chain (2026-09-16). EXECUTOR_KMS_KEY_ID is the only
      # way this service signs, and executor_kms_signing must stay true.
      [
        { name = "RPC_URL", valueFrom = local.secret_arns.rpc_url },
        # Transactions are prepared and broadcast here (publicnode since 2026-11-18): on 2026-11-16 the then-public
        # RPC_URL refused the executor's sends with 429 and a broadcast nobody received was recorded as a fill. Reads,
        # and the canary's whitelist scan (publicnode refuses archive getLogs), stay on RPC_URL.
        { name = "SEND_RPC_URL", valueFrom = local.secret_arns.rpc_fallback_url },
        # The canary's only route to a person. There is no CloudWatch alarm on this log group, so
        # without this a failing canary writes a line nobody reads.
        { name = "ALERT_WEBHOOK_URL", valueFrom = local.secret_arns.alert_webhook_url },
        { name = "SETTLEMENT_CANARY_HEARTBEAT_URL", valueFrom = local.secret_arns.settlement_canary_heartbeat_url },
      ]
    )

    healthCheck = {
      command     = ["CMD", "node", "dist/index.js", "--healthcheck"]
      interval    = 15
      timeout     = 5
      retries     = 3
      startPeriod = 20
    }

    logConfiguration = local.log_options["execution-service"]
  }])
}

# The market maker is the fifth service and the reason the DNS flip is not the whole
# cutover: MM_API_BASE_URL pointed at Railway's own hostname, never api.numofx.com,
# so nothing about a CNAME change would have moved it. It also holds a direct
# database connection, and RDS is publicly_accessible = false in an isolated subnet
# tier — which is what settles the question of migrating it rather than repointing it.
resource "aws_ecs_task_definition" "market_maker" {
  family                   = "${var.name}-market-maker"
  requires_compatibilities = ["FARGATE"]
  network_mode             = "awsvpc"
  cpu                      = 256
  memory                   = 512
  execution_role_arn       = aws_iam_role.execution.arn
  task_role_arn            = aws_iam_role.task.arn

  container_definitions = jsonencode([{
    name      = "market-maker"
    image     = var.image_market_maker
    essential = true

    environment = [
      # Contract addresses are set explicitly so the bot never falls back to
      # resolving them from sibling repo checkouts, which do not exist in the image.
      { name = "MM_CHAIN_ID", value = var.chain_id },
      { name = "MM_MATCHING_ADDRESS", value = var.matching_address },
      { name = "MM_TRADE_MODULE_ADDRESS", value = var.trade_module_address },
      { name = "MM_SUBACCOUNTS_ADDRESS", value = var.subaccounts_address },

      # Cloud Map, not the ALB: this call never needs to leave the app tier.
      { name = "MM_API_BASE_URL", value = "http://markets-service.${var.internal_namespace}:8080" },

      # Arrives paused, exactly as it runs on Railway today. Unpausing is the last
      # step of the cutover and a deliberate one, never a side effect of deploying.
      # Unpaused at the 2026-09-10 cutover, after the wrapped-quote smoke test settled with
      # no cash movement on any account. Subaccount 15 (then the maker's) became two-sided for
      # the first time -- 5000 cNGN and ~3 wrapped USDC -- because the quote leg was the wrapper
      # rather than cash the maker could see but never spend.
      # Unpaused 2026-09-10 after the 25 bps taker schedule went live on markets-service. The
      # pause before it drained six orders signed worstFee 0, which would have reverted
      # TM_FeeTooHigh against the new schedule.
      #
      # This apply is also the restart that makes the bot SEE the schedule: it reads /markets
      # once at construction and caches the MarketSpec, so the container paused before the
      # cutover held TakerFeeBps 0 and would have kept signing a zero bound indefinitely. Until
      # that cache is fixed, any future fee change needs a maker restart, not just a service
      # deploy.
      { name = "MM_OPERATOR_MODE", value = "normal" },
      { name = "MM_DRY_RUN", value = "false" },


      { name = "MM_MARKET_SYMBOL", value = "USDCcNGN-SPOT" },
      { name = "MM_OWNER_ADDRESS", value = var.mm_address },
      { name = "MM_SIGNER_ADDRESS", value = var.mm_address },
      # Subaccount 26: the unified account under the perp SRM since the 2026-10-04 cutover,
      # held in Matching custody and signed by the MM key. It holds the maker's perp cash and
      # wrapped cNGN. History: 10 was DeliverableFXManager-managed and stopped settling when
      # the vault de-whitelisted DFXM on the CashAsset (block 51109818); 15, on the retired
      # spot SRM, replaced it until the cutover and is now empty.
      #
      # RECIPIENT_ID must equal SUBACCOUNT_ID. It was required under the wrapped-quote leg,
      # where a credit needs an allowance and a separate recipient reverted. Cash credits need
      # none, but keeping them equal is still what the venue exercises and tests.
      { name = "MM_SUBACCOUNT_ID", value = var.mm_subaccount_id },
      { name = "MM_RECIPIENT_ID", value = var.mm_subaccount_id },

      # Rungs per side. The binding constraint is inventory, not this: buildLevels walks outward
      # placing ORDER_SIZE * LEVEL_SIZE_MULT^k until the side's budget is spent. At 5 the ladder
      # ran out of levels before it ran out of money -- 148.83 USDC quoted per side against 310
      # USDC and 448k cNGN held, leaving ~340 USDC of the funding idle. 8 deploys all of it
      # (310 ask / 327.7 bid); 9+ changes nothing because the budget binds first.
      { name = "MM_QUOTE_LEVELS", value = "8" },
      # Ladder geometry: QUOTE_LEVELS=5 with LEVEL_SIZE_MULT=1.2 places
      # 1 + 1.2 + 1.44 + 1.728 + 2.0736 = 7.4416 x this per side, so 40 is ~298 USDC of depth
      # each way. One value governs both sides; the ask side is bounded by USDC held and the bid
      # side by cNGN held, so whichever leg is thinner simply quotes fewer rungs (buildLevels
      # truncates, it does not fail). Funded 2026-09-17 with ~300 USDC and ~441k cNGN.
      { name = "MM_ORDER_SIZE", value = "40" },
      { name = "MM_HALF_SPREAD_BPS", value = "10" },
      { name = "MM_LEVEL_SPREAD_STEP_BPS", value = "15" },
      { name = "MM_LEVEL_SIZE_MULT", value = "1.2" },
      # Halts above this (risk.Evaluate: "inventory exceeds max long"), so it covers the worst
      # case rather than the target: every cNGN rung fills and the whole cNGN balance becomes
      # USDC. Inventory counts USDC ONLY, so that worst case is priced in cNGN and moves with the
      # rate -- 300 USDC + 441k cNGN is 639 at 1368 but 685 at 1200. 650 was sized at today's
      # price and would have halted on a ~5% cNGN rally; 800 holds down to ~1150. Raise it in
      # step with any further funding: it is a halt, not a soft cap, and it cancels the ladder.
      { name = "MM_MAX_NET_INVENTORY", value = "800" },
      # In cNGN, and it binds BEFORE order size: at 15000 it capped each side at 15000/1368 ~ 11
      # USDC no matter what ORDER_SIZE said. 450000 cNGN is ~329 USDC of side budget, which covers
      # the ~298 ladder with room to step ORDER_SIZE toward 50 without touching this again. It is
      # also a per-order halt, so it must exceed the largest single rung: 40 * 1.2^4 = 82.9 USDC
      # ~ 113k cNGN.
      { name = "MM_MAX_NOTIONAL_PER_SIDE", value = "450000" },
      { name = "MM_MAX_ANCHOR_DEVIATION_BPS", value = "150" },
      { name = "MM_PROTECTED_ORDER_ID_PREFIXES", value = "validation:,smoke:,manual:,test:" },

      { name = "MM_ANCHOR_SOURCE_TYPE", value = "none" },
      { name = "MM_USDCCNGN_SPOT_EXTERNAL_ANCHOR_ENABLED", value = "true" },
      { name = "MM_USDCCNGN_SPOT_EXTERNAL_ANCHOR_PROVIDER", value = "cngn-rate-picker" },
      { name = "MM_USDCCNGN_SPOT_EXTERNAL_ANCHOR_CHAIN_ID", value = "8453" },
      { name = "MM_USDCCNGN_SPOT_EXTERNAL_ANCHOR_BOOTSTRAP_ONLY", value = "true" },
      { name = "MM_USDCCNGN_SPOT_EXTERNAL_ANCHOR_MAX_AGE_SECONDS", value = "900" },
      { name = "MM_USDCCNGN_SPOT_EXTERNAL_ANCHOR_MAX_DEVIATION_BPS", value = "100" },
      { name = "MM_USDCCNGN_SPOT_EXTERNAL_ANCHOR_TIMEOUT_MS", value = "3000" },
      # The half spread is multiplied by this while the reference is the external rate, which on a book
      # with no other maker is always: 2 (the bot's default) quoted 20 bps a side, 40 bps wide, until
      # 2026-10-31. 1.5 is 15 a side, ~8 bps above the spot index at the ask while the rate sits ~7.5 bps
      # under it.
      { name = "MM_USDCCNGN_SPOT_EXTERNAL_ANCHOR_SPREAD_MULTIPLIER", value = "1.5" },
      { name = "MM_STALE_ANCHOR_TIMEOUT_SECONDS", value = "14400" },

      { name = "MM_METRICS_ADDR", value = ":8080" },
      { name = "MM_READINESS_MISSING_QUOTE_TIMEOUT_SECONDS", value = "120" },
      { name = "MM_SOAK_LOG_INTERVAL_SECONDS", value = "60" },
      { name = "MM_LOG_LEVEL", value = "INFO" },

      # /tmp is writable and ephemeral on Fargate. The bot rebuilds this from the
      # book on startup, so it costs a cycle to lose, not correctness — no volume.
      { name = "MM_STATE_FILE", value = "/tmp/.mm-bot-state.json" },
    ]

    # Owner and signer are the same key today; both names are set so that staying
    # true remains a choice rather than an assumption baked into the definition.
    secrets = [
      { name = "MM_OWNER_PRIVATE_KEY", valueFrom = local.secret_arns.mm_private_key },
      { name = "MM_SIGNER_PRIVATE_KEY", valueFrom = local.secret_arns.mm_private_key },
      { name = "MM_RPC_URL", valueFrom = local.secret_arns.mm_rpc_url },
      { name = "MM_USDCCNGN_SPOT_EXTERNAL_ANCHOR_RPC_URL", valueFrom = local.secret_arns.mm_rpc_url },
      { name = "MM_DATABASE_URL", valueFrom = local.secret_arns.database_url },
    ]

    healthCheck = {
      command     = ["CMD", "/app/mm-bot", "-healthcheck"]
      interval    = 15
      timeout     = 5
      retries     = 3
      startPeriod = 20
    }

    logConfiguration = local.log_options["market-maker"]
  }])
}

# Run once, by hand, before the data load: aws ecs run-task --task-definition <this>
resource "aws_ecs_task_definition" "migrate" {
  family                   = "${var.name}-migrate"
  requires_compatibilities = ["FARGATE"]
  network_mode             = "awsvpc"
  cpu                      = 256
  memory                   = 512
  execution_role_arn       = aws_iam_role.execution.arn
  task_role_arn            = aws_iam_role.task.arn

  container_definitions = jsonencode([{
    name        = "migrate"
    image       = var.image_markets
    essential   = true
    entryPoint  = ["/app/migrate"]
    environment = [{ name = "SERVICE_MODE", value = "migrate" }]
    secrets     = [{ name = "DATABASE_URL", valueFrom = local.secret_arns.database_url }]

    logConfiguration = local.log_options["migrate"]
  }])
}

# ------------------------------------------------------------------- services

resource "aws_ecs_service" "markets" {
  name            = "markets-service"
  cluster         = aws_ecs_cluster.main.id
  task_definition = aws_ecs_task_definition.markets.arn
  desired_count   = var.desired_count_markets
  launch_type     = "FARGATE"

  # The API listens only after its startup work (51s measured 2026-11-03) and the ALB gives up after 45s, so with no
  # grace ECS killed 11 new tasks in a row during that day's rollout. Each retry repeated the startup queries.
  health_check_grace_period_seconds = 180

  network_configuration {
    subnets         = aws_subnet.app[*].id
    security_groups = [aws_security_group.app.id]
  }

  load_balancer {
    target_group_arn = aws_lb_target_group.markets.arn
    container_name   = "markets-service"
    container_port   = 8080
  }

  service_registries {
    registry_arn = aws_service_discovery_service.markets.arn
  }

  depends_on = [aws_lb_listener.https]
}

# Exactly one. The matcher reserves rows with FOR UPDATE SKIP LOCKED, so a second
# replica would not corrupt the book — but it would double the RPC load and make
# "which process stranded this pair" ambiguous during the very window this cutover
# is trying to keep legible.
resource "aws_ecs_service" "matcher" {
  name            = "matcher"
  cluster         = aws_ecs_cluster.main.id
  task_definition = aws_ecs_task_definition.matcher.arn
  desired_count   = var.desired_count_matcher
  launch_type     = "FARGATE"

  deployment_minimum_healthy_percent = 0
  deployment_maximum_percent         = 100

  network_configuration {
    subnets         = aws_subnet.app[*].id
    security_groups = [aws_security_group.app.id]
  }
}

resource "aws_ecs_service" "execution" {
  name            = "execution-service"
  cluster         = aws_ecs_cluster.main.id
  task_definition = aws_ecs_task_definition.execution.arn
  desired_count   = var.desired_count_execution
  launch_type     = "FARGATE"

  # Stop the old task before starting the new one, as the matcher already does. Two tasks sign with
  # the SAME KMS key, and nothing coordinates the executor EOA's nonce across processes --
  # serial-queue.ts serialises within one process and says so: "viem reads the next nonce from the
  # RPC at send time, so two sends in flight at once can take the same nonce and one replaces or
  # rejects the other." With the AWS defaults (100/200) every rolling deploy opened that window:
  # there is no load balancer, so Cloud Map returns an A record for BOTH tasks (MULTIVALUE, TTL 10s)
  # and a settlement lands on either.
  #
  # The cost is a settlement gap of roughly a minute or two per deploy. That is lag, not loss: the
  # matcher treats an unrecognised executor error as transient (internal/matching/revert.go,
  # revertUnknown) and retries on a doubling backoff that never cancels an order.
  deployment_minimum_healthy_percent = 0
  deployment_maximum_percent         = 100

  network_configuration {
    subnets         = aws_subnet.app[*].id
    security_groups = [aws_security_group.app.id]
  }

  service_registries {
    registry_arn = aws_service_discovery_service.execution.arn
  }
}

# No load balancer and no Cloud Map registration: nothing calls into the market
# maker. It only makes outbound calls, to the API, to RDS, and to Base.
resource "aws_ecs_service" "market_maker" {
  name            = "market-maker-spot"
  cluster         = aws_ecs_cluster.main.id
  task_definition = aws_ecs_task_definition.market_maker.arn
  desired_count   = var.desired_count_market_maker
  launch_type     = "FARGATE"

  # Stop before start: two market makers quote the same book at once. This is not hypothetical --
  # a draining task kept placing orders for seconds after its successor had finished its startup
  # reconciliation, leaving quotes resting under the previous configuration that nothing
  # re-examined. Going dark for a minute between tasks is the cheaper failure.
  deployment_minimum_healthy_percent = 0
  deployment_maximum_percent         = 100

  network_configuration {
    subnets          = aws_subnet.app[*].id
    security_groups  = [aws_security_group.app.id]
    assign_public_ip = false
  }
}
