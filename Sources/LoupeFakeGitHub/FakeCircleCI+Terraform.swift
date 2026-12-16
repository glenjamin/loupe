import Foundation

extension FakeCircleCI {
    /// The log of a job that ran `terraform plan` in CI: `terraform init`'s and the refresh's
    /// noise, then the plan of `resources`, each a resource's comment and block as the CLI prints
    /// them, coloured as it colours them, with CircleCI's line endings.
    public static func planLog(_ resources: [String], summary: String, outputs: [String] = []) -> String {
        var lines = [
            "\(esc)[0m\(esc)[1mInitializing the backend...\(esc)[0m",
            "\(esc)[0m\(esc)[32mTerraform has been successfully initialized!\(esc)[0m",
            "\(esc)[0m\(esc)[1mmodule.gazette.aws_iam_role_policy.task: Refreshing state... [id=gazette-task:gazette]\(esc)[0m",
            "",
            "Terraform used the selected providers to generate the following execution plan. Resource actions are indicated with the following symbols:",
            "  \(esc)[32m+\(esc)[0m create",
            "",
            "Terraform will perform the following actions:",
            "",
        ]
        for resource in resources {
            lines += resource.split(separator: "\n", omittingEmptySubsequences: false).map { coloured(String($0)) }
            lines.append("")
        }
        lines.append("\(esc)[1mPlan:\(esc)[0m \(summary)")
        if !outputs.isEmpty {
            lines += ["", "\(esc)[0m\(esc)[1mChanges to Outputs:\(esc)[0m"] + outputs.map(coloured)
        }
        lines += ["\(esc)[90m", "─────────────────────────────────────────────────────────────────────────────\(esc)[0m", "", "Saved the plan to: /root/project/plans/stack/tfplan", ""]
        return lines.joined(separator: "\r\n")
    }
}

private let esc = "\u{1B}"

/// The plan jobs of `tamarinworks/bedrock#2193`, one for each env its statuses link.
let terraformJobs: [FakeCircleCI.Job] = [
    planJob(id: "6f1c2a44-0b9e-4c55-9a51-3e0b7d2a5101", number: 5101, environment: "prod"),
    planJob(id: "6f1c2a44-0b9e-4c55-9a51-3e0b7d2a5102", number: 5102, environment: "stage"),
]

private func planJob(id: String, number: Int, environment: String) -> FakeCircleCI.Job {
    FakeCircleCI.Job(
        id: id, number: number, name: "plan-\(environment)-platform", project: "gh/tamarinworks/bedrock",
        workflow: "1d2c3b4a-5e6f-4a7b-8c9d-0e1f2a3b4c5d", outcome: "succeeded",
        executions: [[
            FakeCircleCI.Step(number: 0, name: "Spin up environment", type: "spinup_environment", stdout: "Starting container hashicorp/terraform\n"),
            FakeCircleCI.Step(number: 101, name: "Checkout code", type: "checkout", stdout: "Cloning into '.'...\n"),
            FakeCircleCI.Step(number: 102, name: "Plan \(environment)-platform", command: "scripts/ci/terraform.sh plan \(environment)-platform", stdout: grpcPlan(environment: environment)),
            FakeCircleCI.Step(number: 103, name: "Persisting to workspace", type: "persist_to_workspace"),
        ]]
    )
}

/// gazette's new gRPC process in one environment: eight resources to add, one of them replacing
/// another, and its task's policy changed.
private func grpcPlan(environment: String) -> String {
    let module = "module.gazette"
    let account = environment == "prod" ? "111111111111" : "222222222222"
    return FakeCircleCI.planLog([
        """
          # \(module).aws_cloudwatch_log_group.grpc will be created
          + resource "aws_cloudwatch_log_group" "grpc" {
              + arn               = (known after apply)
              + id                = (known after apply)
              + name              = "/ecs/\(environment)/gazette-grpc"
              + retention_in_days = 30
              + tags              = {
                  + "Environment" = "\(environment)"
                  + "Service"     = "gazette"
                }
            }
        """,
        """
          # \(module).aws_ecs_service.grpc will be created
          + resource "aws_ecs_service" "grpc" {
              + cluster         = "\(environment)-platform"
              + desired_count   = \(environment == "prod" ? 3 : 1)
              + id              = (known after apply)
              + launch_type     = "FARGATE"
              + name            = "gazette-grpc"
              + tags            = {
                  + "Environment" = "\(environment)"
                  + "Service"     = "gazette"
                }
              + task_definition = (known after apply)
            }
        """,
        """
          # \(module).aws_ecs_task_definition.grpc will be created
          + resource "aws_ecs_task_definition" "grpc" {
              + arn                   = (known after apply)
              + container_definitions = jsonencode(
                    [
                      + {
                          + command      = [
                              + "serve",
                              + "--grpc",
                            ]
                          + image        = "registry.example.com/gazette:2193"
                          + name         = "gazette-grpc"
                          + portMappings = [
                              + {
                                  + containerPort = 9090
                                },
                            ]
                        },
                    ]
                )
              + cpu                   = "256"
              + family                = "gazette-grpc"
              + id                    = (known after apply)
              + memory                = "512"
              + network_mode          = "awsvpc"
              + revision              = (known after apply)
            }
        """,
        """
          # \(module).aws_iam_role_policy.task will be updated in-place
          ~ resource "aws_iam_role_policy" "task" {
                id     = "gazette-task:gazette"
                name   = "gazette"
              ~ policy = jsonencode(
                  ~ {
                      ~ Statement = [
                          ~ {
                              ~ Action   = [
                                    "logs:CreateLogStream",
                                    "logs:PutLogEvents",
                                  + "servicediscovery:DiscoverInstances",
                                ]
                                # (2 unchanged attributes hidden)
                            },
                        ]
                        # (1 unchanged attribute hidden)
                    }
                )
                # (1 unchanged attribute hidden)
            }
        """,
        """
          # \(module).aws_lb_listener_rule.grpc will be created
          + resource "aws_lb_listener_rule" "grpc" {
              + arn          = (known after apply)
              + id           = (known after apply)
              + listener_arn = (known after apply)
              + priority     = 20

              + action {
                  + type = "forward"
                }

              + condition {
                  + host_header {
                      + values = [
                          + "gazette-grpc.\(environment).internal",
                        ]
                    }
                }
            }
        """,
        """
          # \(module).aws_lb_target_group.grpc will be created
          + resource "aws_lb_target_group" "grpc" {
              + arn              = (known after apply)
              + id               = (known after apply)
              + name             = "gazette-grpc-\(environment)"
              + port             = 9090
              + protocol         = "HTTP"
              + protocol_version = "GRPC"
              + target_type      = "ip"
              + vpc_id           = (known after apply)

              + health_check {
                  + matcher = "0-99"
                  + path    = "/grpc.health.v1.Health/Check"
                }
            }
        """,
        """
          # \(module).aws_route53_record.grpc will be created
          + resource "aws_route53_record" "grpc" {
              + fqdn    = (known after apply)
              + id      = (known after apply)
              + name    = "gazette-grpc.\(environment).internal"
              + records = [
                  + "internal-\(environment).elb.example.com",
                ]
              + ttl     = 60
              + type    = "CNAME"
              + zone_id = (known after apply)
            }
        """,
        """
          # \(module).aws_security_group_rule.grpc_ingress will be created
          + resource "aws_security_group_rule" "grpc_ingress" {
              + cidr_blocks       = [
                  + "10.0.0.0/8",
                ]
              + from_port         = 9090
              + id                = (known after apply)
              + protocol          = "tcp"
              + security_group_id = (known after apply)
              + to_port           = 9090
              + type              = "ingress"
            }
        """,
        """
          # \(module).aws_service_discovery_service.gazette must be replaced
        -/+ resource "aws_service_discovery_service" "gazette" {
              ~ arn  = "arn:aws:servicediscovery:eu-west-1:\(account):service/srv-\(environment)0001" -> (known after apply)
              ~ id   = "srv-\(environment)0001" -> (known after apply)
              ~ name = "gazette" -> "gazette-http" # forces replacement
                tags = {
                    "Environment" = "\(environment)"
                    "Service"     = "gazette"
                }
            }
        """,
    ], summary: "8 to add, 1 to change, 1 to destroy.")
}

/// A line as the CLI colours it: a resource's comment in bold, and a change's symbol in its
/// colour.
private func coloured(_ line: String) -> String {
    if line.hasPrefix("  # ") { return "\(esc)[1m\(line)\(esc)[0m" }
    let indent = line.prefix { $0 == " " }
    let rest = line.dropFirst(indent.count)
    let colours = ["-/+": "31", "+": "32", "-": "31", "~": "33"]
    guard let symbol = colours.keys.sorted(by: { $0.count > $1.count }).first(where: { rest.hasPrefix($0 + " ") }), let colour = colours[symbol] else { return line }
    return "\(indent)\(esc)[\(colour)m\(symbol)\(esc)[0m\(esc)[0m\(rest.dropFirst(symbol.count))"
}
