# viewer.numofx.com: the cNGN liquidity viewer (numofx/viewer, a Monte fork). Read-only LiveViewer showing the BaiBai
# vault's quotes, Luno USDT/NGN and the Aerodrome cNGN pools on Base. Owner's decision 2026-12-11: public, read-only,
# on this stack's ALB.
#
# One task, eight containers on localhost: NATS, four sources (AEROCL, BAIBAI, LUNO, DAYA), the Bybit P2P sampler
# (var.viewer_p2p_enabled), the markouts service and LiveViewer. An essential one that exits (Monte's recorders exit when a
# connection ends) restarts the task. AEROCL and the P2P sampler are not essential and restart on their own. Nothing in it
# holds a key or writes to the exchange: the sources read public APIs and Base, and the
# viewer runs --read-only. Daya is polled by two containers from one address, at 3 s each: 40 of its 100 a minute.
#
# RPC: publicnode, not the SolidRPC secret. The vault poller alone is ~86k calls a day, past SolidRPC's 10k/day free
# quota that took the app down on 2026-12-08. publicnode rate-limits AEROCL's and markouts' startup
# reads, which compete: see the aerocl container.
#
# TLS: its own ACM cert, attached to the existing listener beside api.numofx.com's. DNS is on Vercel: the validation
# record and the viewer CNAME are added there by hand (outputs below). Done 2026-12-11 with `vercel dns add`:
# _36c29476….viewer CNAME (ACM validation) and viewer CNAME numo-exchange-alb-1250849397.us-east-1.elb.amazonaws.com.
#
# Nothing exists until image_viewer is set.

variable "image_viewer" {
  description = "The viewer image (numofx/viewer viewer/Dockerfile, ARM64), by git SHA. Empty creates nothing here."
  type        = string
  # numofx/viewer at 3709ecea (2026-12-19): adds bybit_p2p_poller. Rollback: 49c25a51786b, which lacks it, so set
  # viewer_p2p_enabled = false with it.
  default = "957261948743.dkr.ecr.us-east-1.amazonaws.com/numo-exchange/viewer:3709eceac79f"
}

variable "viewer_domain" {
  type    = string
  default = "viewer.numofx.com"
}

variable "desired_count_viewer" {
  description = "Replicas for the viewer. One or zero: a second would double the RPC load for the same picture."
  type        = number
  default     = 1
  validation {
    condition     = var.desired_count_viewer <= 1
    error_message = "One viewer."
  }
}

variable "viewer_p2p_enabled" {
  description = <<-EOT
    Run bybit_p2p_poller in the viewer task: Bybit's USDT/NGN P2P ads beside the vault's quotes, once a minute, into its log group.
    Turn on only in the same apply as, or after, an image_viewer that contains /usr/local/bin/bybit_p2p_poller
    (numofx/viewer c023eecb or later). 49c25a51 does not.
  EOT
  type        = bool
  default     = true
}

locals {
  viewer_enabled = var.image_viewer != ""
  viewer_p2p     = local.viewer_enabled && var.viewer_p2p_enabled
  viewer_rpc_url = "https://base-rpc.publicnode.com"
  viewer_logs    = ["viewer-nats", "viewer-aerocl", "viewer-baibai", "viewer-luno", "viewer-daya", "viewer", "viewer-markouts"]
}

resource "aws_acm_certificate" "viewer" {
  domain_name       = var.viewer_domain
  validation_method = "DNS"

  lifecycle {
    create_before_destroy = true
  }
}

resource "aws_acm_certificate_validation" "viewer" {
  count           = local.viewer_enabled ? 1 : 0
  certificate_arn = aws_acm_certificate.viewer.arn
}

resource "aws_lb_listener_certificate" "viewer" {
  count           = local.viewer_enabled ? 1 : 0
  listener_arn    = aws_lb_listener.https.arn
  certificate_arn = aws_acm_certificate_validation.viewer[0].certificate_arn
}

resource "aws_lb_target_group" "viewer" {
  count       = local.viewer_enabled ? 1 : 0
  name        = "${var.name}-viewer"
  port        = 8787
  protocol    = "HTTP"
  target_type = "ip"
  vpc_id      = aws_vpc.main.id

  # /healthz is answered before LiveViewer's host check, which refuses the target IP the ALB addresses.
  health_check {
    path                = "/healthz"
    interval            = 15
    timeout             = 5
    healthy_threshold   = 2
    unhealthy_threshold = 3
    matcher             = "200"
  }

  deregistration_delay = 10
}

resource "aws_lb_listener_rule" "viewer" {
  count        = local.viewer_enabled ? 1 : 0
  listener_arn = aws_lb_listener.https.arn
  priority     = 10

  action {
    type             = "forward"
    target_group_arn = aws_lb_target_group.viewer[0].arn
  }

  condition {
    host_header {
      values = [var.viewer_domain]
    }
  }
}

# /markouts: the vault's fills marked against Luno (baibai_markouts, 2026-12-11), its own port and target group on
# the same host. Priority 9 so the path rule is read before the host-wide one.
resource "aws_lb_target_group" "viewer_markouts" {
  count       = local.viewer_enabled ? 1 : 0
  name        = "${var.name}-viewer-mk"
  port        = 8788
  protocol    = "HTTP"
  target_type = "ip"
  vpc_id      = aws_vpc.main.id

  health_check {
    path                = "/healthz"
    interval            = 15
    timeout             = 5
    healthy_threshold   = 2
    unhealthy_threshold = 3
    matcher             = "200"
  }

  deregistration_delay = 10
}

resource "aws_lb_listener_rule" "viewer_markouts" {
  count        = local.viewer_enabled ? 1 : 0
  listener_arn = aws_lb_listener.https.arn
  priority     = 9

  action {
    type             = "forward"
    target_group_arn = aws_lb_target_group.viewer_markouts[0].arn
  }

  condition {
    host_header {
      values = [var.viewer_domain]
    }
  }

  condition {
    path_pattern {
      values = ["/markouts", "/markouts/*", "/markouts.json"]
    }
  }
}

resource "aws_security_group_rule" "app_from_alb_viewer_markouts" {
  count                    = local.viewer_enabled ? 1 : 0
  type                     = "ingress"
  from_port                = 8788
  to_port                  = 8788
  protocol                 = "tcp"
  security_group_id        = aws_security_group.app.id
  source_security_group_id = aws_security_group.alb.id
  description              = "viewer.numofx.com/markouts from the ALB"
}

resource "aws_security_group_rule" "app_from_alb_viewer" {
  count                    = local.viewer_enabled ? 1 : 0
  type                     = "ingress"
  from_port                = 8787
  to_port                  = 8787
  protocol                 = "tcp"
  security_group_id        = aws_security_group.app.id
  source_security_group_id = aws_security_group.alb.id
  description              = "viewer.numofx.com LiveViewer from the ALB"
}

resource "aws_cloudwatch_log_group" "viewer" {
  for_each          = toset(local.viewer_enabled ? local.viewer_logs : [])
  name              = "/ecs/${var.name}/${each.key}"
  retention_in_days = 14
}

# The P2P samples: the sampler prints each as one JSON line, and this log group is the only copy that lasts. Bybit keeps no
# history of its ads, so a lost sample cannot be fetched again, and the files it also writes go with the task's disk.
# About 2 KB a minute, 3 MB a day. Samples expire after 400 days: export them before then to keep them longer.
# Not behind viewer_p2p_enabled: turning the sampler off must not propose deleting what it recorded.
resource "aws_cloudwatch_log_group" "viewer_p2p" {
  name              = "/ecs/${var.name}/viewer-bybit-p2p"
  retention_in_days = 400

  lifecycle {
    prevent_destroy = true
  }
}

locals {
  # Not essential, so Bybit or the sampler failing never restarts the viewer; restartPolicy brings it back instead.
  viewer_p2p_containers = [for g in [aws_cloudwatch_log_group.viewer_p2p] : {
    name          = "bybit-p2p"
    image         = var.image_viewer
    essential     = false
    restartPolicy = { enabled = true, restartAttemptPeriod = 60 }
    entryPoint    = ["/usr/local/bin/bybit_p2p_poller"]
    environment   = [{ name = "BASE_RPC_URL", value = local.viewer_rpc_url }]
    logConfiguration = {
      logDriver = "awslogs"
      options = {
        "awslogs-group"         = g.name
        "awslogs-region"        = var.region
        "awslogs-stream-prefix" = "ecs"
      }
    }
  } if local.viewer_p2p]
}

locals {
  viewer_log = { for k, g in aws_cloudwatch_log_group.viewer : k => {
    logDriver = "awslogs"
    options = {
      "awslogs-group"         = g.name
      "awslogs-region"        = var.region
      "awslogs-stream-prefix" = "ecs"
    }
  } }
  viewer_nats_env   = [{ name = "NATS_URL", value = "nats://127.0.0.1:4222" }]
  viewer_after_nats = [{ containerName = "nats", condition = "START" }]
}

resource "aws_ecs_task_definition" "viewer" {
  count                    = local.viewer_enabled ? 1 : 0
  family                   = "${var.name}-viewer"
  requires_compatibilities = ["FARGATE"]
  network_mode             = "awsvpc"
  cpu                      = 512
  memory                   = 1024
  execution_role_arn       = aws_iam_role.execution.arn
  task_role_arn            = aws_iam_role.task.arn

  runtime_platform {
    operating_system_family = "LINUX"
    cpu_architecture        = "ARM64"
  }

  container_definitions = jsonencode(concat([
    {
      name             = "nats"
      image            = "public.ecr.aws/docker/library/nats:2.10-alpine"
      essential        = true
      command          = ["-a", "127.0.0.1", "-p", "4222"]
      logConfiguration = local.viewer_log["viewer-nats"]
    },
    {
      name  = "aerocl"
      image = var.image_viewer
      # Not essential since 2026-12-19: markouts re-reads the vault's history from the same public RPC at every start, aerocl
      # was refused (HTTP 429) until it gave up after about 65s, and the task restart began it all again, every 3 minutes.
      # restartPolicy only restarts a container that ran for its whole period (60s is the minimum).
      essential     = false
      restartPolicy = { enabled = true, restartAttemptPeriod = 60 }
      entryPoint    = ["/usr/local/bin/aerocl_recorder"]
      dependsOn     = local.viewer_after_nats
      environment = concat(local.viewer_nats_env, [
        { name = "BASE_RPC_URL", value = local.viewer_rpc_url },
        { name = "MARKET_DATA_ROOT", value = "/data/market_data" },
        { name = "MARKET_DATA_RECORDED_INSTRUMENTS", value = "/config/aerocl-base.json" },
        # The archive lives on the task's ephemeral disk: the viewer shows the live book, nothing reads it back.
        { name = "MARKET_DATA_SEGMENT_SPOOL", value = "none" },
      ])
      logConfiguration = local.viewer_log["viewer-aerocl"]
    },
    {
      name             = "baibai"
      image            = var.image_viewer
      essential        = true
      entryPoint       = ["/usr/local/bin/baibai_poller"]
      dependsOn        = local.viewer_after_nats
      environment      = concat(local.viewer_nats_env, [{ name = "BASE_RPC_URL", value = local.viewer_rpc_url }])
      logConfiguration = local.viewer_log["viewer-baibai"]
    },
    {
      name             = "luno"
      image            = var.image_viewer
      essential        = true
      entryPoint       = ["/usr/local/bin/luno_poller"]
      dependsOn        = local.viewer_after_nats
      environment      = local.viewer_nats_env
      logConfiguration = local.viewer_log["viewer-luno"]
    },
    {
      name             = "daya"
      image            = var.image_viewer
      essential        = true
      entryPoint       = ["/usr/local/bin/daya_poller"]
      dependsOn        = local.viewer_after_nats
      environment      = local.viewer_nats_env
      logConfiguration = local.viewer_log["viewer-daya"]
    },
    {
      name             = "markouts"
      image            = var.image_viewer
      essential        = true
      entryPoint       = ["/usr/local/bin/baibai_markouts"]
      environment      = [{ name = "BASE_RPC_URL", value = local.viewer_rpc_url }, { name = "MARKOUTS_BIND", value = "0.0.0.0:8788" }]
      portMappings     = [{ containerPort = 8788, protocol = "tcp" }]
      logConfiguration = local.viewer_log["viewer-markouts"]
    },
    {
      name       = "viewer"
      image      = var.image_viewer
      essential  = true
      entryPoint = ["/usr/local/bin/live_viewer"]
      command = [
        "--nats-url", "nats://127.0.0.1:4222",
        "--subject", "md.*.*.*",
        "--bind", "0.0.0.0:8787",
        "--read-only",
        "--allowed-origin", "https://${var.viewer_domain}",
        "--default-query", "markets=BAIBAI.8453.USDCCNGN,LUNO.USDTNGN,DAYA.USDNGN,AEROCL.8453.CNGNZARP_500,AEROCL.8453.CNGNUSDC_500&chart=1&strategies=collapsed",
      ]
      dependsOn        = local.viewer_after_nats
      portMappings     = [{ containerPort = 8787, protocol = "tcp" }]
      logConfiguration = local.viewer_log["viewer"]
    },
  ], local.viewer_p2p_containers))
}

resource "aws_ecs_service" "viewer" {
  count           = local.viewer_enabled ? 1 : 0
  name            = "viewer"
  cluster         = aws_ecs_cluster.main.id
  task_definition = aws_ecs_task_definition.viewer[0].arn
  desired_count   = var.desired_count_viewer
  launch_type     = "FARGATE"

  health_check_grace_period_seconds  = 60
  deployment_minimum_healthy_percent = 0
  deployment_maximum_percent         = 100

  network_configuration {
    subnets          = aws_subnet.app[*].id
    security_groups  = [aws_security_group.app.id]
    assign_public_ip = false
  }

  load_balancer {
    target_group_arn = aws_lb_target_group.viewer[0].arn
    container_name   = "viewer"
    container_port   = 8787
  }

  load_balancer {
    target_group_arn = aws_lb_target_group.viewer_markouts[0].arn
    container_name   = "markouts"
    container_port   = 8788
  }

  depends_on = [aws_lb_listener_rule.viewer, aws_lb_listener_rule.viewer_markouts]
}

output "viewer_certificate_validation" {
  description = "Add in Vercel DNS for numofx.com before the second apply."
  value = [for o in aws_acm_certificate.viewer.domain_validation_options : {
    name  = o.resource_record_name
    type  = o.resource_record_type
    value = o.resource_record_value
  }]
}

output "viewer_cname_target" {
  description = "CNAME viewer.numofx.com to this."
  value       = aws_lb.main.dns_name
}
