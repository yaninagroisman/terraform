# Argo CD UI/API on the Developer ALB (https://argocd.<domain>, admin_cidrs only).
# Before: an Ingress made the AWS Load Balancer Controller create a separate ALB for Argo CD.
# Now: Terraform owns the target group, rule, certificate and DNS record; the controller only
# registers the argocd-server pod IPs in that target group (TargetGroupBinding in argocd.tf).
#
# Result: two ALBs in total. App ALB (from the weather Ingress, managed by the cluster) for the
# public site, Developer ALB (Terraform) for everything admin: git., jenkins., grafana., argocd.

resource "aws_lb_target_group" "argocd" {
  name        = "${var.project_name}-argocd"
  port        = 8080 # argocd-server container port (server.insecure: plain HTTP behind the ALB)
  protocol    = "HTTP"
  target_type = "ip" # pod IPs (VPC CNI), registered by the controller
  vpc_id      = module.network.vpc_id

  health_check {
    path                = "/healthz"
    matcher             = "200"
    healthy_threshold   = 2
    unhealthy_threshold = 2
    interval            = 15
    timeout             = 5
  }

  deregistration_delay = 30
}

resource "aws_lb_listener_rule" "argocd" {
  listener_arn = module.developer_alb.listeners["https"].arn
  priority     = 40

  action {
    type             = "forward"
    target_group_arn = aws_lb_target_group.argocd.arn
  }

  condition {
    host_header {
      values = ["argocd.${var.domain_name}"]
    }
  }
}

# The existing argocd.<domain> certificate (acm.tf), now served by the Developer ALB via SNI
resource "aws_lb_listener_certificate" "argocd" {
  listener_arn    = module.developer_alb.listeners["https"].arn
  certificate_arn = aws_acm_certificate_validation.argocd.certificate_arn
}

# Developer ALB -> argocd-server pods (pods use the node security group)
resource "aws_vpc_security_group_ingress_rule" "eks_nodes_argocd_from_alb" {
  security_group_id            = module.eks.node_security_group_id
  referenced_security_group_id = aws_security_group.developer_alb.id
  ip_protocol                  = "tcp"
  from_port                    = 8080
  to_port                      = 8080
  description                  = "Developer ALB to argocd-server pods"
}

resource "aws_route53_record" "argocd" {
  zone_id         = data.aws_route53_zone.main.zone_id
  name            = "argocd.${var.domain_name}"
  type            = "A"
  allow_overwrite = true # the record used to be written by ExternalDNS

  alias {
    name                   = module.developer_alb.dns_name
    zone_id                = module.developer_alb.zone_id
    evaluate_target_health = true
  }
}
