# Secret storage. The account already keeps SecureStrings at /numo/<workload>/<key>
# for the feed publisher and mark keeper, so this stack extends that convention by
# default rather than introducing a second store. Set secret_backend to
# "secretsmanager" if rotation becomes a requirement — the task definitions read
# whichever ARN this file hands them, so nothing downstream changes.

locals {
  use_ssm = var.secret_backend == "ssm"

  # Written by Terraform because the password is generated here. The executor key is
  # NOT: it is placed out of band (see below) and only referenced.
  database_url = "postgresql://${aws_db_instance.main.username}:${random_password.db.result}@postgres.${var.internal_namespace}:5432/${aws_db_instance.main.db_name}"
}

# ------------------------------------------------------------------ SSM backend

resource "aws_ssm_parameter" "database_url" {
  count = local.use_ssm ? 1 : 0

  name  = "/numo/exchange/database_url"
  type  = "SecureString"
  value = local.database_url
  tier  = "Standard"
}

# The executor private key and the RPC URL (which carries an Alchemy API key) are
# placed out of band and referenced by ARN only:
#
#   (the executor no longer has a stored key: it signs through KMS, see aws_kms_key.executor)
#   aws ssm put-parameter --name /numo/exchange/rpc_url \
#     --type SecureString --value 0x... --profile numo
#
# Their ARNs are CONSTRUCTED here rather than resolved through a
# `data "aws_ssm_parameter"` block, and that distinction is the whole point: a data
# source fetches the decrypted value and Terraform persists every attribute it
# fetched into terraform.tfstate. Reading the parameter to obtain its ARN would put
# the key in state just as surely as declaring it in a variable would.
#
# The cost is that a missing parameter is no longer caught at plan time; it surfaces
# when ECS cannot start the task. preflight.sh checks for both before a cutover.
#
# Chainlink Data Streams credentials, placed out of band on 2026-11-14 for the EURC-USDC
# index and fixing (Data Streams subscription on the app.chain.link org):
#
#   /numo/data-streams/hmac_secret   SecureString  HMAC secret for the core Data Streams API
#   /numo/data-streams/username      String        Data Streams username (the API key id)
#
# Deliberately NOT in local.secret_arns yet: nothing in this stack calls Data Streams, and
# adding an entry there grants every task's execution role read access (ecs.tf scopes the
# policy to values(local.secret_arns)). Add them when the first consumer (the fixing and
# mark keeper) lands, as "${local.ssm_arn_prefix}/numo/data-streams/<key>".
data "aws_caller_identity" "current" {}

locals {
  ssm_arn_prefix = "arn:aws:ssm:${var.region}:${data.aws_caller_identity.current.account_id}:parameter"
}

# -------------------------------------------------------- Secrets Manager backend

resource "aws_secretsmanager_secret" "database_url" {
  count                   = local.use_ssm ? 0 : 1
  name                    = "${var.name}/database_url"
  recovery_window_in_days = 7
}

resource "aws_secretsmanager_secret_version" "database_url" {
  count         = local.use_ssm ? 0 : 1
  secret_id     = aws_secretsmanager_secret.database_url[0].id
  secret_string = local.database_url
}


data "aws_secretsmanager_secret" "rpc_url" {
  count = local.use_ssm ? 0 : 1
  name  = "${var.name}/rpc_url"
}

data "aws_secretsmanager_secret" "mm_private_key" {
  count = local.use_ssm ? 0 : 1
  name  = "${var.name}/mm_private_key"
}

data "aws_secretsmanager_secret" "mm_rpc_url" {
  count = local.use_ssm ? 0 : 1
  name  = "${var.name}/mm_rpc_url"
}

# ------------------------------------------------------------------- resolved ARNs

locals {
  secret_arns = {
    database_url = local.use_ssm ? aws_ssm_parameter.database_url[0].arn : aws_secretsmanager_secret.database_url[0].arn
    rpc_url      = local.use_ssm ? "${local.ssm_arn_prefix}/numo/exchange/rpc_url" : data.aws_secretsmanager_secret.rpc_url[0].arn

    # The market maker signs as 0x3448ac0A…CB47B — a different key from the executor,
    # and it reaches a different RPC endpoint. Reusing rpc_url here would silently
    # repoint it at the executor's provider.
    mm_private_key = local.use_ssm ? "${local.ssm_arn_prefix}/numo/exchange/mm_private_key" : data.aws_secretsmanager_secret.mm_private_key[0].arn
    mm_rpc_url     = local.use_ssm ? "${local.ssm_arn_prefix}/numo/exchange/mm_rpc_url" : data.aws_secretsmanager_secret.mm_rpc_url[0].arn
    # A keyed endpoint retried when the free public RPC (rpc_url, mm_rpc_url) refuses a call with 429: every ECS
    # task shares one NAT IP and so one 25/s limit there. Billed per call, so only the bursty readers get it
    # (markets-service, the matcher, the options maker), the OnchainBook maker as its only RPC, and execution-service's
    # transaction sends (SEND_RPC_URL). SSM only.
    rpc_fallback_url = "${local.ssm_arn_prefix}/numo/exchange/rpc_fallback_url"
    # The OnchainBook maker's dead-man check (healthchecks.io "book-maker", 1 min period, 10 min grace): pinged while
    # the book is quoted. SSM only.
    book_maker_heartbeat_url = "${local.ssm_arn_prefix}/numo/exchange/book_maker_heartbeat_url"
    # The index publisher's token for POST /v1/internal/index-status (the index-lag gate). The same
    # value sits at /numo/feeds/index_status_token for the publisher on the ops box. SSM only.
    index_status_token = "${local.ssm_arn_prefix}/numo/markets/index_status_token"

    # Under /numo/feeds rather than /numo/exchange because it is the same Slack webhook the ops-box
    # alert timers already post to — one channel for anything that halts the venue, whether the
    # sender is a systemd timer or a container. Adding it here is what grants the execution role
    # read access: the IAM policy in ecs.tf scopes to values(local.secret_arns).
    alert_webhook_url = "${local.ssm_arn_prefix}/numo/feeds/alert_webhook_url"

    # The settlement canary's healthchecks.io check (canary.ts pings it after every check), beside the
    # ops-box monitors' under /numo/pager/heartbeats. Must exist before the apply that adds it, or
    # the execution task cannot start.
    settlement_canary_heartbeat_url = "${local.ssm_arn_prefix}/numo/pager/heartbeats/settlement-canary-ecs"
  }

  # The v2 book maker's own dead-man check (healthchecks.io "book-maker-v2"), so the two makers alert apart. Only once
  # its image is set, so the execution role's policy does not change before then. Create the parameter first: a task
  # referencing a missing one does not start.
  secret_arns_book_v2 = var.image_market_maker_book_v2 == "" ? {} : {
    book_maker_v2_heartbeat_url = "${local.ssm_arn_prefix}/numo/exchange/book_maker_v2_heartbeat_url"
    # SolidRPC (owner, 2026-11-21): mainnet.base.org answered 212 "25/second request limit" 429s in an hour. Keyed, so
    # a SecureString, put by hand 2026-11-21, never printed.
    mm_book_v2_rpc_url = "${local.ssm_arn_prefix}/numo/exchange/mm_book_v2_rpc_url"
  }

  # The cNGN book maker's own key (its own wallet 0x7b96…bE4d: two book makers on one key collide on nonces). Created
  # 2026-11-18, never printed. Only once the service exists, so the execution role's policy does not change before.
  secret_arns_book_cngn = local.book_cngn_enabled ? {
    mm_book_cngn_private_key = "${local.ssm_arn_prefix}/numo/exchange/mm_book_cngn_private_key"
    # SolidRPC (owner, 2026-11-21): mainnet.base.org's "25/second request limit" failed about half the maker's cycles
    # and let its 60 s quotes lapse. Keyed, so a SecureString, put by hand 2026-11-21, never printed.
    mm_book_cngn_rpc_url = "${local.ssm_arn_prefix}/numo/exchange/mm_book_cngn_rpc_url"
  } : {}

  # The MXNB book maker's own key (0xbd8D…2D1A), created 2026-12-16, never printed; the cNGN maker's SolidRPC URL.
  secret_arns_book_mxnb = local.book_mxnb_enabled ? {
    mm_book_mxnb_private_key = "${local.ssm_arn_prefix}/numo/exchange/mm_book_mxnb_private_key"
    mm_book_cngn_rpc_url     = "${local.ssm_arn_prefix}/numo/exchange/mm_book_cngn_rpc_url"
  } : {}

  # The MXNB-31MAR27 book maker's own key (0xF8a1…b0f6), created 2026-12-16, never printed; the same SolidRPC URL.
  secret_arns_book_mxnb_31mar27 = local.book_mxnb_31mar27_enabled ? {
    mm_book_mxnb_mar_private_key = "${local.ssm_arn_prefix}/numo/exchange/mm_book_mxnb_mar_private_key"
    mm_book_cngn_rpc_url         = "${local.ssm_arn_prefix}/numo/exchange/mm_book_cngn_rpc_url"
  } : {}
}

# ----------------------------------------------------------- executor signing key
#
# The executor settles every trade and every signed withdrawal. Held as a KMS key rather than a
# secret so the private key never exists outside KMS: not in the task definition, not in the
# process, not in a secret anyone with read access can print. It replaced a SecureString holding the
# raw key, which was deleted on 2026-09-16 once this key's address was authorised and the old one
# revoked on chain.
#
# Creating the key does NOT authorise it. Matching gates settlement on tradeExecutors[msg.sender],
# an owner-only mapping, so the new address must be added with setTradeExecutor and the old one
# retired deliberately, after the new key is proven to settle.
resource "aws_kms_key" "executor" {
  count                    = var.executor_kms_enabled ? 1 : 0
  description              = "${var.name} trade executor signing key (secp256k1)"
  key_usage                = "SIGN_VERIFY"
  customer_master_key_spec = "ECC_SECG_P256K1"
  # Signing keys are not recoverable once deleted and this one is an on-chain identity: retiring it
  # means a setTradeExecutor call, not a terraform destroy.
  deletion_window_in_days = 30
  enable_key_rotation     = false
  # Terraform must never be able to delete this: the venue settles every trade and every
  # withdrawal with this key, and Matching gates settlement on its address.
  # Retiring it is a deliberate act (sweep the balance, re-point what signs), which means
  # removing this block first -- not a flag someone forgot on a routine plan.
  lifecycle {
    prevent_destroy = true
  }
}

resource "aws_kms_alias" "executor" {
  count         = var.executor_kms_enabled ? 1 : 0
  name          = "alias/${var.name}-executor"
  target_key_id = aws_kms_key.executor[0].key_id
}

# Scoped to this one key by ARN, and attached to the TASK role (the container's own identity),
# not the execution role that only pulls secrets at startup. Sign and GetPublicKey only: the task
# can use the key and read its address, and can neither export, schedule deletion, nor re-policy it.
data "aws_iam_policy_document" "executor_kms_sign" {
  count = var.executor_kms_enabled ? 1 : 0
  statement {
    actions   = ["kms:Sign", "kms:GetPublicKey"]
    resources = [aws_kms_key.executor[0].arn]
  }
}

resource "aws_iam_role_policy" "executor_kms_sign" {
  count  = var.executor_kms_enabled ? 1 : 0
  name   = "executor-kms-sign"
  role   = aws_iam_role.task.id
  policy = data.aws_iam_policy_document.executor_kms_sign[0].json
}

# Working capital for the cNGN rebalance. The market maker's flow is one-directional -- it sells
# cNGN for USDC -- so without a routine that buys cNGN back the bid side eventually goes dark.
# HyperFX fills that swap same-chain on Base against the identical cNGN the venue settles
# (0x46C85152bFe9f96829aA94755D9f915F9B10EF5F), so the round trip never leaves the chain.
#
# The address this key derives to needs ETH for gas and its own USDC allowance to the gateway
# before it can swap. Neither is terraform's to give it.
resource "aws_kms_key" "rebalance" {
  count                    = var.rebalance_kms_enabled ? 1 : 0
  description              = "${var.name} cNGN rebalance signing key (secp256k1)"
  key_usage                = "SIGN_VERIFY"
  customer_master_key_spec = "ECC_SECG_P256K1"
  # Same reasoning as the executor key: a signing key is an on-chain identity holding value, and
  # deleting it strands whatever it holds. Retiring it means sweeping the balance first.
  deletion_window_in_days = 30
  enable_key_rotation     = false
  # Terraform must never be able to delete this: it holds the rebalance float, and deleting it
  # strands whatever USDC and cNGN sit at its address.
  # Retiring it is a deliberate act (sweep the balance, re-point what signs), which means
  # removing this block first -- not a flag someone forgot on a routine plan.
  lifecycle {
    prevent_destroy = true
  }
}

resource "aws_kms_alias" "rebalance" {
  count         = var.rebalance_kms_enabled ? 1 : 0
  name          = "alias/${var.name}-rebalance"
  target_key_id = aws_kms_key.rebalance[0].key_id
}

# ------------------------------------------------------------ perp guardian key
#
# PERP_GUARDIAN on the USDCcNGN-PERP stack: StandardManager.setAdjustmentsPaused(bool) is
# guardian-only, in both directions, so this key -- and only this key -- can freeze every adjustment
# on the perp's accounts without the vault's signers (contracts/risk-core/docs/cngn-perp-go-live.md,
# "Guardian"). It is for exploits.
#
# Deliberately granted to NO service role: nothing running signs with it. An operator uses it from
# an admin session (`cast send --aws`, AWS_KMS_KEY_ID set to this key), which is the break-glass
# step. The vault grants the address with srm.setGuardian in the stack batch; rotating it is another
# setGuardian, never a terraform destroy.
resource "aws_kms_key" "perp_guardian" {
  count                    = var.perp_guardian_kms_enabled ? 1 : 0
  description              = "${var.name} USDCcNGN-PERP guardian key (secp256k1): pause/unpause only"
  key_usage                = "SIGN_VERIFY"
  customer_master_key_spec = "ECC_SECG_P256K1"
  deletion_window_in_days  = 30
  enable_key_rotation      = false
  # The guardian's address is set on chain; deleting the key leaves the perp with a guardian no one
  # can use. Retiring it is a vault setGuardian first, then removing this block.
  lifecycle {
    prevent_destroy = true
  }
}

resource "aws_kms_alias" "perp_guardian" {
  count         = var.perp_guardian_kms_enabled ? 1 : 0
  name          = "alias/${var.name}-perp-guardian"
  target_key_id = aws_kms_key.perp_guardian[0].key_id
}

